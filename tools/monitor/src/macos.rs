//! Native Apple Silicon macOS telemetry, keep-awake, and Efficiency-core QoS scheduling.
//!
//! Confines all `unsafe` FFI to audited macOS kernel/framework boundaries (`policies/security.md` §8):
//! - IOKit `IOPMAssertionCreateWithDescription` (unprivileged `PreventUserIdleSystemSleep`)
//! - `pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0)` (Apple Silicon E-core scheduling)
//! - Mach `host_statistics64` & `proc_pidinfo` (native VM and process task info)
//! - `libIOReport` (`Energy Model`, `CPU Stats`, `GPU Stats` residency and watts)
//! - `NetworkStatistics.framework` (`dlopen`, per-PID TCP/UDP byte counters replacing `nettop`)

use std::collections::HashMap;
use std::ffi::{CStr, c_char, c_int, c_void};
use std::ptr;
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::SiliconMetrics;

/// `QOS_CLASS_UTILITY` from `<sys/qos.h>` (schedules background telemetry on Apple Silicon E-cores).
const QOS_CLASS_UTILITY: u32 = 0x11;

/// `kIOReturnSuccess` from `<IOKit/IOReturn.h>`.
const K_IO_RETURN_SUCCESS: i32 = 0;

/// `kCFStringEncodingUTF8` from `<CoreFoundation/CFString.h>`.
const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;

/// `kCFNumberSInt64Type` from `<CoreFoundation/CFNumber.h>`.
const K_CF_NUMBER_SINT64_TYPE: isize = 4;

/// `HOST_VM_INFO64` flavor from `<mach/host_info.h>`.
const HOST_VM_INFO64: i32 = 4;

/// `KERN_SUCCESS` from `<mach/kern_return.h>`.
const KERN_SUCCESS: i32 = 0;

/// `PROC_PIDTASKINFO` flavor from `<sys/proc_info.h>`.
const PROC_PIDTASKINFO: c_int = 4;

/// `RTLD_LAZY | RTLD_LOCAL` from `<dlfcn.h>`.
const RTLD_LAZY_LOCAL: c_int = 0x1 | 0x4;

/// Timeout for waiting on `NetworkStatistics.framework` query completion.
const NSTAT_TIMEOUT: Duration = Duration::from_secs(2);

/// Apple C-Block flag indicating the descriptor contains `copy` and `dispose` helpers.
const BLOCK_HAS_COPY_DISPOSE: c_int = 1 << 25;

type CFTypeRef = *const c_void;
type CFTypeID = usize;
type CFAllocatorRef = *const c_void;
type CFStringRef = *const c_void;
type CFDictionaryRef = *const c_void;
type CFMutableDictionaryRef = *mut c_void;
type CFArrayRef = *const c_void;
type CFNumberRef = *const c_void;
type IOReportSubscriptionRef = *mut c_void;
type DispatchQueue = *mut c_void;
type NStatManagerRef = *mut c_void;
type NStatSourceRef = *mut c_void;

// SAFETY: Standard macOS CoreFoundation.framework C ABI signatures from Apple SDK headers.
#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFGetTypeID(cf: CFTypeRef) -> CFTypeID;
    fn CFArrayGetTypeID() -> CFTypeID;
    fn CFNumberGetTypeID() -> CFTypeID;
    fn CFStringCreateWithCString(
        alloc: CFAllocatorRef,
        c_str: *const c_char,
        encoding: u32,
    ) -> CFStringRef;
    fn CFStringGetCString(
        the_string: CFStringRef,
        buffer: *mut c_char,
        buffer_size: isize,
        encoding: u32,
    ) -> u8;
    fn CFDictionaryCreateMutableCopy(
        allocator: CFAllocatorRef,
        capacity: isize,
        the_dict: CFDictionaryRef,
    ) -> CFMutableDictionaryRef;
    fn CFDictionaryGetValue(the_dict: CFDictionaryRef, key: *const c_void) -> *const c_void;
    fn CFArrayGetCount(the_array: CFArrayRef) -> isize;
    fn CFArrayGetValueAtIndex(the_array: CFArrayRef, idx: isize) -> *const c_void;
    fn CFNumberGetValue(
        number: CFNumberRef,
        the_type: isize,
        value_ptr: *mut c_void,
    ) -> u8;
    fn CFRelease(cf: CFTypeRef);
}

// SAFETY: Standard macOS IOKit.framework C ABI signatures from `<IOKit/pwr_mgt/IOPMLib.h>`.
#[link(name = "IOKit", kind = "framework")]
unsafe extern "C" {
    fn IOPMAssertionCreateWithDescription(
        assertion_type: CFStringRef,
        name: CFStringRef,
        details: CFStringRef,
        human_readable_reason: CFStringRef,
        localization_bundle_path: CFStringRef,
        timeout: f64,
        timeout_action: CFStringRef,
        assertion_id: *mut u32,
    ) -> i32;
    fn IOPMAssertionRelease(assertion_id: u32) -> i32;
}

// SAFETY: macOS system `libIOReport` C ABI signatures (stable across Apple Silicon macOS).
#[link(name = "IOReport")]
unsafe extern "C" {
    fn IOReportCopyChannelsInGroup(
        group: CFStringRef,
        subgroup: CFStringRef,
        a: u64,
        b: u64,
        c: u64,
    ) -> CFDictionaryRef;
    fn IOReportMergeChannels(
        a: CFMutableDictionaryRef,
        b: CFDictionaryRef,
        unused: CFTypeRef,
    );
    fn IOReportCreateSubscription(
        a: *mut c_void,
        channels: CFMutableDictionaryRef,
        subbed: *mut CFMutableDictionaryRef,
        b: u64,
        c: CFTypeRef,
    ) -> IOReportSubscriptionRef;
    fn IOReportCreateSamples(
        sub: IOReportSubscriptionRef,
        subbed: CFMutableDictionaryRef,
        unused: CFTypeRef,
    ) -> CFDictionaryRef;
    fn IOReportCreateSamplesDelta(
        a: CFDictionaryRef,
        b: CFDictionaryRef,
        unused: CFTypeRef,
    ) -> CFDictionaryRef;
    fn IOReportChannelGetGroup(sample: CFDictionaryRef) -> CFStringRef;
    fn IOReportChannelGetChannelName(sample: CFDictionaryRef) -> CFStringRef;
    fn IOReportChannelGetUnitLabel(sample: CFDictionaryRef) -> CFStringRef;
    fn IOReportSimpleGetIntegerValue(sample: CFDictionaryRef, idx: i32) -> i64;
    fn IOReportStateGetCount(sample: CFDictionaryRef) -> i32;
    fn IOReportStateGetNameForIndex(sample: CFDictionaryRef, idx: i32) -> CFStringRef;
    fn IOReportStateGetResidency(sample: CFDictionaryRef, idx: i32) -> i64;
}

// SAFETY: Standard macOS libSystem (pthread/Mach/libproc/dlfcn/libdispatch/libBlocksRuntime) C ABI.
unsafe extern "C" {
    fn pthread_set_qos_class_self_np(qos_class: u32, relative_priority: c_int) -> c_int;
    fn mach_host_self() -> u32;
    fn host_page_size(host: u32, out_page_size: *mut usize) -> i32;
    fn host_statistics64(
        host_priv: u32,
        flavor: i32,
        host_info64_out: *mut i32,
        host_info64_out_cnt: *mut u32,
    ) -> i32;
    fn proc_pidinfo(
        pid: c_int,
        flavor: c_int,
        arg: u64,
        buffer: *mut c_void,
        buffersize: c_int,
    ) -> c_int;
    fn dlopen(filename: *const c_char, flag: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    fn dispatch_queue_create(label: *const c_char, attr: *const c_void) -> DispatchQueue;
    fn dispatch_release(object: *mut c_void);
    static _NSConcreteStackBlock: *const c_void;
}

/// Rev 1 layout of `<mach/vm_statistics.h>` `struct vm_statistics64` (38 `natural_t` words).
#[repr(C)]
#[derive(Default)]
struct VmStatistics64 {
    free_count: u32,
    active_count: u32,
    inactive_count: u32,
    wire_count: u32,
    zero_fill_count: u64,
    reactivations: u64,
    pageins: u64,
    pageouts: u64,
    faults: u64,
    cow_faults: u64,
    lookups: u64,
    hits: u64,
    purges: u64,
    purgeable_count: u32,
    speculative_count: u32,
    decompressions: u64,
    compressions: u64,
    swapins: u64,
    swapouts: u64,
    compressor_page_count: u32,
    throttled_count: u32,
    external_page_count: u32,
    internal_page_count: u32,
    total_uncompressed_pages_in_compressor: u64,
}

/// Layout of `<sys/proc_info.h>` `struct proc_taskinfo`.
#[repr(C)]
#[derive(Default)]
struct ProcTaskInfoRaw {
    pti_virtual_size: u64,
    pti_resident_size: u64,
    pti_total_user: u64,
    pti_total_system: u64,
    pti_threads_user: u64,
    pti_threads_system: u64,
    pti_policy: i32,
    pti_faults: i32,
    pti_pageins: i32,
    pti_cow_faults: i32,
    pti_messages_sent: i32,
    pti_messages_received: i32,
    pti_syscalls_mach: i32,
    pti_syscalls_unix: i32,
    pti_csw: i32,
    pti_threadnum: i32,
    pti_numrunning: i32,
    pti_priority: i32,
}

/// Native Mach VM memory breakdown from `host_statistics64`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct MachVmStats {
    pub(crate) compressed_bytes: u64,
}

/// Native Mach process task info from `proc_pidinfo(PROC_PIDTASKINFO)`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct MachProcTaskInfo {
    pub(crate) resident_bytes: u64,
}

/// RAII guard holding an unprivileged IOKit `PreventUserIdleSystemSleep` assertion.
pub(crate) struct KeepAwakeGuard {
    assertion_id: u32,
}

impl KeepAwakeGuard {
    /// Acquires an unprivileged IOKit `PreventUserIdleSystemSleep` assertion.
    pub(crate) fn acquire() -> Option<Self> {
        let assertion_type = cf_string(c"PreventUserIdleSystemSleep")?;
        let name = cf_string(c"owo-monitor")?;
        let details = cf_string(c"Active terminal system monitor")?;
        let reason = cf_string(c"Keeping Mac awake while owo-monitor is running")?;
        let mut assertion_id: u32 = 0;

        // SAFETY: All four `CFStringRef` handles are valid non-null owned CFStrings created above;
        // null is permitted for `localization_bundle_path` and `timeout_action`; `assertion_id`
        // points to valid initialized stack storage for the duration of the call.
        let rc = unsafe {
            IOPMAssertionCreateWithDescription(
                assertion_type.0,
                name.0,
                details.0,
                reason.0,
                ptr::null(),
                0.0,
                ptr::null(),
                &mut assertion_id,
            )
        };
        if rc == K_IO_RETURN_SUCCESS {
            Some(Self { assertion_id })
        } else {
            None
        }
    }
}

impl Drop for KeepAwakeGuard {
    fn drop(&mut self) {
        // SAFETY: `self.assertion_id` was returned by a successful `IOPMAssertionCreateWithDescription`
        // and is released exactly once on drop.
        unsafe {
            let _ = IOPMAssertionRelease(self.assertion_id);
        }
    }
}

/// Owned wrapper for a non-null `CFTypeRef` that calls `CFRelease` on drop.
struct OwnedCf(CFTypeRef);

impl Drop for OwnedCf {
    fn drop(&mut self) {
        // SAFETY: `OwnedCf` is only constructed from a non-null owned CoreFoundation object
        // following the Create/Copy rule, and released once on drop.
        unsafe {
            CFRelease(self.0);
        }
    }
}

/// Creates an owned `CFStringRef` from a NUL-terminated static C string.
fn cf_string(s: &CStr) -> Option<OwnedCf> {
    // SAFETY: `s.as_ptr()` is a valid NUL-terminated UTF-8 C string; null allocator selects
    // `kCFAllocatorDefault`. Return value is checked for null before wrapping in `OwnedCf`.
    let ptr = unsafe { CFStringCreateWithCString(ptr::null(), s.as_ptr(), K_CF_STRING_ENCODING_UTF8) };
    (!ptr.is_null()).then_some(OwnedCf(ptr))
}

/// Copies a `CFStringRef` into a Rust `String`, returning `None` if null or non-UTF-8.
fn cf_string_to_rust(cf: CFStringRef) -> Option<String> {
    if cf.is_null() {
        return None;
    }
    let mut buf = [0_u8; 128];
    // SAFETY: `cf` is non-null, `buf` is a writable stack buffer of length `buf.len()`,
    // and `CFStringGetCString` NUL-terminates on success (return value != 0).
    let ok = unsafe {
        CFStringGetCString(
            cf,
            buf.as_mut_ptr().cast::<c_char>(),
            buf.len() as isize,
            K_CF_STRING_ENCODING_UTF8,
        )
    };
    if ok == 0 {
        return None;
    }
    let nul = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    std::str::from_utf8(&buf[..nul]).ok().map(str::to_string)
}

/// Sets the calling thread's QoS class to `QOS_CLASS_UTILITY` (Apple Silicon Efficiency cores).
pub(crate) fn set_thread_qos_utility() -> bool {
    // SAFETY: `pthread_set_qos_class_self_np` operates only on the current thread with
    // `QOS_CLASS_UTILITY` (0x11) and relative priority 0; no pointers are passed.
    unsafe { pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0) == 0 }
}

/// Queries native Mach VM statistics via `host_statistics64(HOST_VM_INFO64)`.
pub(crate) fn mach_vm_stats() -> Option<MachVmStats> {
    // Cache the Mach host port and page size once to avoid leaking send-right references on every poll.
    static HOST_INFO: OnceLock<Option<(u32, u64)>> = OnceLock::new();
    let (host, ps) = *HOST_INFO
        .get_or_init(|| {
            // SAFETY: `mach_host_self` takes no arguments and returns a valid host name port.
            let host = unsafe { mach_host_self() };
            let mut page_size: usize = 0;
            // SAFETY: `page_size` is valid writable stack storage; `host` is the Mach host port.
            if unsafe { host_page_size(host, &mut page_size) } != KERN_SUCCESS || page_size == 0 {
                return None;
            }
            Some((host, page_size as u64))
        })
        .as_ref()?;
    let mut stats = VmStatistics64::default();
    let mut count = (std::mem::size_of::<VmStatistics64>() / std::mem::size_of::<u32>()) as u32;
    // SAFETY: `stats` is `#[repr(C)]` matching `vm_statistics64` rev1; `count` is set to the
    // exact number of `natural_t` (u32) words in `stats`, bounding kernel writes to `stats`.
    let rc = unsafe {
        host_statistics64(
            host,
            HOST_VM_INFO64,
            ptr::addr_of_mut!(stats).cast::<i32>(),
            &mut count,
        )
    };
    if rc != KERN_SUCCESS {
        return None;
    }
    Some(MachVmStats {
        compressed_bytes: u64::from(stats.compressor_page_count).saturating_mul(ps),
    })
}

/// Queries native Mach task info for `pid` via `proc_pidinfo(PROC_PIDTASKINFO)`.
pub(crate) fn mach_proc_task_info(pid: u32) -> Option<MachProcTaskInfo> {
    let pid_i32 = c_int::try_from(pid).ok()?;
    let mut info = ProcTaskInfoRaw::default();
    let expected = std::mem::size_of::<ProcTaskInfoRaw>() as c_int;
    // SAFETY: `info` is `#[repr(C)]` matching `struct proc_taskinfo`; `expected` equals its exact
    // byte size so `proc_pidinfo` cannot write past `info`.
    let written = unsafe {
        proc_pidinfo(
            pid_i32,
            PROC_PIDTASKINFO,
            0,
            ptr::addr_of_mut!(info).cast::<c_void>(),
            expected,
        )
    };
    if written != expected {
        return None;
    }
    Some(MachProcTaskInfo {
        resident_bytes: info.pti_resident_size,
    })
}

/// Stateful `IOReport` sampler for Apple Silicon P/E-cluster residency, GPU residency, and watts.
pub(crate) struct IoReportSampler {
    // Field drop order matters: `prev_sample` is dropped before `sub` and `subbed`.
    prev_sample: Option<(OwnedCf, Instant)>,
    channels_key: OwnedCf,
    sub: OwnedCf,
    subbed: OwnedCf,
}

// SAFETY: `IoReportSampler` is moved once into the dedicated background sampling thread and never
// shared concurrently across threads.
unsafe impl Send for IoReportSampler {}

impl IoReportSampler {
    /// Subscribes to `Energy Model`, `CPU Stats`, and `GPU Stats` `IOReport` channel groups.
    /// Returns `None` cleanly on environments without `IOReport` channels (e.g. virtualized CI).
    pub(crate) fn new() -> Option<Self> {
        let g_energy = cf_string(c"Energy Model")?;
        let g_cpu = cf_string(c"CPU Stats")?;
        let sg_cpu = cf_string(c"CPU Complex Performance States")?;
        let g_gpu = cf_string(c"GPU Stats")?;
        let sg_gpu = cf_string(c"GPU Performance States")?;
        let channels_key = cf_string(c"IOReportChannels")?;

        // SAFETY: All group/subgroup CFStrings are valid non-null owned handles; null subgroup
        // requests all subgroups in the group. Returned dictionaries follow the Copy rule.
        let copy_group = |group: CFStringRef, subgroup: CFStringRef| -> Option<OwnedCf> {
            // SAFETY: `group` is a valid non-null CFStringRef; `subgroup` is either null or valid.
            let raw = unsafe { IOReportCopyChannelsInGroup(group, subgroup, 0, 0, 0) };
            let owned = (!raw.is_null()).then_some(OwnedCf(raw))?;
            cf_dict_has_channels(owned.0, channels_key.0).then_some(owned)
        };
        let energy = copy_group(g_energy.0, ptr::null());
        let cpu = copy_group(g_cpu.0, sg_cpu.0);
        let gpu = copy_group(g_gpu.0, sg_gpu.0);

        let base = energy.as_ref().or(cpu.as_ref()).or(gpu.as_ref())?;
        // SAFETY: `base.0` is a valid non-null `CFDictionaryRef`; null allocator selects default.
        let merged_raw = unsafe { CFDictionaryCreateMutableCopy(ptr::null(), 0, base.0) };
        if merged_raw.is_null() {
            return None;
        }
        let _merged = OwnedCf(merged_raw.cast_const());

        for extra in [&energy, &cpu, &gpu].into_iter().flatten() {
            if !ptr::eq(extra.0, base.0) {
                // SAFETY: `merged_raw` is a valid mutable CFDictionary and `extra.0` is a valid
                // `IOReport` channel dictionary.
                unsafe {
                    IOReportMergeChannels(merged_raw, extra.0, ptr::null());
                }
            }
        }

        let mut subbed_raw: CFMutableDictionaryRef = ptr::null_mut();
        // SAFETY: `merged_raw` is a valid mutable channel dictionary; `subbed_raw` receives an owned
        // mutable dictionary on success when both `sub_raw` and `subbed_raw` are non-null.
        let sub_raw = unsafe {
            IOReportCreateSubscription(ptr::null_mut(), merged_raw, &mut subbed_raw, 0, ptr::null())
        };
        let sub = (!sub_raw.is_null()).then_some(OwnedCf(sub_raw.cast_const()));
        let subbed = (!subbed_raw.is_null()).then_some(OwnedCf(subbed_raw.cast_const()));
        let (Some(sub), Some(subbed)) = (sub, subbed) else {
            return None;
        };

        Some(Self {
            prev_sample: None,
            channels_key,
            sub,
            subbed,
        })
    }

    /// Takes a new `IOReport` sample and returns delta residency/power metrics since the last call.
    pub(crate) fn sample(&mut self) -> Option<SiliconMetrics> {
        // SAFETY: `self.sub` and `self.subbed` are valid non-null subscription handles kept alive
        // for the lifetime of `self`. Returned `CFDictionaryRef` follows the Create rule.
        let curr_raw = unsafe {
            IOReportCreateSamples(
                self.sub.0.cast_mut(),
                self.subbed.0.cast_mut(),
                ptr::null(),
            )
        };
        if curr_raw.is_null() {
            return None;
        }
        let curr = OwnedCf(curr_raw);
        let now = Instant::now();

        let (prev, prev_time) = self.prev_sample.replace((curr, now))?;
        let dt_secs = now.duration_since(prev_time).as_secs_f64();
        if dt_secs <= 0.001 {
            return None;
        }

        let curr_ptr = self.prev_sample.as_ref().map(|(c, _)| c.0)?;
        // SAFETY: Both `prev.0` and `curr_ptr` are valid non-null sample dictionaries from `self.sub`.
        let delta_raw = unsafe { IOReportCreateSamplesDelta(prev.0, curr_ptr, ptr::null()) };
        if delta_raw.is_null() {
            return None;
        }
        let delta = OwnedCf(delta_raw);

        // SAFETY: `delta.0` is a valid `CFDictionaryRef` and `self.channels_key.0` is a valid `CFStringRef`.
        let arr = unsafe { CFDictionaryGetValue(delta.0, self.channels_key.0) };
        if arr.is_null() {
            return None;
        }
        // SAFETY: `arr` is non-null; verify its CFTypeID is `CFArray` before calling `CFArrayGetCount`.
        if unsafe { CFGetTypeID(arr) != CFArrayGetTypeID() } {
            return None;
        }
        // SAFETY: `arr` was just verified to be a `CFArrayRef`.
        let count = unsafe { CFArrayGetCount(arr) };
        if count <= 0 {
            return None;
        }

        let mut acc = IoReportAccumulator::default();
        for idx in 0..count {
            // SAFETY: `0 <= idx < count`, so `CFArrayGetValueAtIndex` returns a valid borrowed element.
            let ch = unsafe { CFArrayGetValueAtIndex(arr, idx) };
            if ch.is_null() {
                continue;
            }
            // SAFETY: `ch` is a non-null borrowed `IOReport` channel dictionary from `arr`.
            let group = cf_string_to_rust(unsafe { IOReportChannelGetGroup(ch) }).unwrap_or_default();
            // SAFETY: Same valid `ch`.
            let name = cf_string_to_rust(unsafe { IOReportChannelGetChannelName(ch) }).unwrap_or_default();
            // SAFETY: Same valid `ch`.
            let nstates = unsafe { IOReportStateGetCount(ch) };

            if nstates > 0 {
                let mut idle: i64 = 0;
                let mut total: i64 = 0;
                for state_idx in 0..nstates {
                    // SAFETY: `0 <= state_idx < nstates` for channel `ch`.
                    let st_name = cf_string_to_rust(unsafe { IOReportStateGetNameForIndex(ch, state_idx) })
                        .unwrap_or_default();
                    // SAFETY: `0 <= state_idx < nstates` for channel `ch`.
                    let res = unsafe { IOReportStateGetResidency(ch, state_idx) };
                    if res > 0 {
                        total = total.saturating_add(res);
                        if is_idle_state(&st_name) {
                            idle = idle.saturating_add(res);
                        }
                    }
                }
                if let Some(pct) = active_residency_pct(total, idle) {
                    acc.record_residency(&group, &name, pct);
                }
            } else if group == "Energy Model" {
                // SAFETY: `ch` is a valid non-state channel dictionary; index 0 reads its scalar counter.
                let raw_val = unsafe { IOReportSimpleGetIntegerValue(ch, 0) };
                // SAFETY: Same valid `ch`.
                let unit = cf_string_to_rust(unsafe { IOReportChannelGetUnitLabel(ch) }).unwrap_or_default();
                if let Some(watts) = energy_delta_to_watts(raw_val, &unit, dt_secs) {
                    acc.record_watts(&name, watts);
                }
            }
        }

        Some(acc.finish(mach_vm_stats().map(|vm| vm.compressed_bytes)))
    }
}

/// Returns `true` when `dict` contains a non-empty `CFArray` under `channels_key`.
fn cf_dict_has_channels(dict: CFDictionaryRef, channels_key: CFStringRef) -> bool {
    if dict.is_null() || channels_key.is_null() {
        return false;
    }
    // SAFETY: Both `dict` and `channels_key` are valid non-null CF references.
    let arr = unsafe { CFDictionaryGetValue(dict, channels_key) };
    if arr.is_null() {
        return false;
    }
    // SAFETY: `arr` is non-null; verify `CFArray` type before calling `CFArrayGetCount`.
    unsafe { CFGetTypeID(arr) == CFArrayGetTypeID() && CFArrayGetCount(arr) > 0 }
}

/// Returns `true` for `IOReport` P-state names representing idle/powered-down residency.
fn is_idle_state(state_name: &str) -> bool {
    matches!(state_name, "IDLE" | "OFF" | "DOWN")
}

/// Computes active residency percentage from `total` and `idle` residency ticks.
fn active_residency_pct(total: i64, idle: i64) -> Option<f32> {
    if total <= 0 {
        return None;
    }
    let active = total.saturating_sub(idle.max(0)).max(0);
    Some(((active as f64 / total as f64) * 100.0).clamp(0.0, 100.0) as f32)
}

/// Converts an `IOReport` energy delta (`mJ`, `uJ`, `nJ`, or `J`) over `dt_secs` into Watts.
fn energy_delta_to_watts(raw_energy: i64, unit: &str, dt_secs: f64) -> Option<f32> {
    if raw_energy < 0 || !dt_secs.is_finite() || dt_secs <= 0.0 {
        return None;
    }
    let scale = match unit.trim() {
        "J" => 1.0,
        "mJ" => 1e-3,
        "uJ" => 1e-6,
        "nJ" => 1e-9,
        _ => return None,
    };
    let watts = (raw_energy as f64 * scale) / dt_secs;
    watts.is_finite().then_some(watts as f32)
}

/// Accumulates cluster residency averages and energy-model watts across an `IOReport` delta.
#[derive(Default)]
struct IoReportAccumulator {
    e_sum: f32,
    e_count: u32,
    p_sum: f32,
    p_count: u32,
    gpu_sum: f32,
    gpu_count: u32,
    cpu_watts: Option<f32>,
    gpu_watts: Option<f32>,
    ane_watts: Option<f32>,
}

impl IoReportAccumulator {
    fn record_residency(&mut self, group: &str, name: &str, pct: f32) {
        if group == "CPU Stats" {
            if name.starts_with("ECPU") {
                self.e_sum += pct;
                self.e_count += 1;
            } else if name.starts_with("PCPU") {
                self.p_sum += pct;
                self.p_count += 1;
            }
        } else if group == "GPU Stats" && name.starts_with("GPU") {
            self.gpu_sum += pct;
            self.gpu_count += 1;
        }
    }

    fn record_watts(&mut self, name: &str, watts: f32) {
        match name {
            "CPU Energy" => self.cpu_watts = Some(watts),
            "GPU Energy" => self.gpu_watts = Some(watts),
            "GPU" if self.gpu_watts.is_none() => self.gpu_watts = Some(watts),
            "ANE" | "ANE Energy" => self.ane_watts = Some(watts),
            _ if name.starts_with("ANE") && self.ane_watts.is_none() => {
                self.ane_watts = Some(watts);
            }
            _ => {}
        }
    }

    fn finish(self, compressed_mem_bytes: Option<u64>) -> SiliconMetrics {
        SiliconMetrics {
            e_cluster_pct: if self.e_count > 0 {
                Some(self.e_sum / self.e_count as f32)
            } else {
                None
            },
            p_cluster_pct: if self.p_count > 0 {
                Some(self.p_sum / self.p_count as f32)
            } else {
                None
            },
            gpu_pct: if self.gpu_count > 0 {
                Some(self.gpu_sum / self.gpu_count as f32)
            } else {
                None
            },
            cpu_watts: self.cpu_watts,
            gpu_watts: self.gpu_watts,
            ane_watts: self.ane_watts,
            compressed_mem_bytes,
        }
    }
}

/// Apple C-Block descriptor with `BLOCK_HAS_COPY_DISPOSE` (`Block_descriptor_2` ABI).
#[repr(C)]
struct BlockDescriptorArc {
    reserved: usize,
    size: usize,
    copy: extern "C" fn(*mut c_void, *const c_void),
    dispose: extern "C" fn(*mut c_void),
}

/// Apple C-Block literal retaining an `Arc<NStatCollectCtx>` across `Block_copy` / `Block_release`.
#[repr(C)]
struct BlockLiteralArc {
    isa: *const c_void,
    flags: c_int,
    reserved: c_int,
    invoke: *const c_void,
    descriptor: *const BlockDescriptorArc,
    ctx: *const NStatCollectCtx,
}

extern "C" fn block_copy_arc(dst: *mut c_void, src: *const c_void) {
    // SAFETY: `dst` and `src` are valid `BlockLiteralArc` pointers passed by libBlocksRuntime
    // during `Block_copy`; `src.ctx` is a live `Arc<NStatCollectCtx>` pointer.
    unsafe {
        let ptr = (*src.cast::<BlockLiteralArc>()).ctx;
        if !ptr.is_null() {
            Arc::increment_strong_count(ptr);
            (*dst.cast::<BlockLiteralArc>()).ctx = ptr;
        }
    }
}

extern "C" fn block_dispose_arc(src: *mut c_void) {
    // SAFETY: `src` is a heap-copied `BlockLiteralArc` being destroyed by libBlocksRuntime;
    // `block_copy_arc` incremented the strong count once when this heap copy was created.
    unsafe {
        let ptr = (*src.cast::<BlockLiteralArc>()).ctx;
        if !ptr.is_null() {
            Arc::decrement_strong_count(ptr);
        }
    }
}

static BLOCK_DESCRIPTOR_ARC: BlockDescriptorArc = BlockDescriptorArc {
    reserved: 0,
    size: std::mem::size_of::<BlockLiteralArc>(),
    copy: block_copy_arc,
    dispose: block_dispose_arc,
};

type NStatCreateFn = unsafe extern "C" fn(CFAllocatorRef, DispatchQueue, *const c_void) -> NStatManagerRef;
type NStatAddAllFn = unsafe extern "C" fn(NStatManagerRef, u64, u64) -> c_int;
type NStatQueryAllFn = unsafe extern "C" fn(NStatManagerRef, *const c_void);
type NStatDestroyFn = unsafe extern "C" fn(NStatManagerRef);
type NStatSetDescBlockFn = unsafe extern "C" fn(NStatSourceRef, *const c_void);

struct NStatApi {
    create: NStatCreateFn,
    add_tcp: NStatAddAllFn,
    add_udp: NStatAddAllFn,
    query_all: NStatQueryAllFn,
    destroy: NStatDestroyFn,
    set_desc_block: NStatSetDescBlockFn,
    key_pid: CFStringRef,
    key_rx: CFStringRef,
    key_tx: CFStringRef,
}

// SAFETY: `NStatApi` stores only immutable function pointers and static `CFStringRef` constants
// loaded from `NetworkStatistics.framework` (never unloaded for the process lifetime).
unsafe impl Send for NStatApi {}
// SAFETY: Same immutability guarantee as `Send`.
unsafe impl Sync for NStatApi {}

impl NStatApi {
    fn load() -> Option<&'static Self> {
        static API: OnceLock<Option<NStatApi>> = OnceLock::new();
        API.get_or_init(|| {
            let path = c"/System/Library/PrivateFrameworks/NetworkStatistics.framework/NetworkStatistics";
            // SAFETY: `path` is a valid NUL-terminated C string; `RTLD_LAZY_LOCAL` loads symbols
            // into a private handle that lives for the process lifetime.
            let handle = unsafe { dlopen(path.as_ptr(), RTLD_LAZY_LOCAL) };
            if handle.is_null() {
                return None;
            }
            let sym = |name: &CStr| -> Option<*mut c_void> {
                // SAFETY: `handle` is non-null and `name` is a valid NUL-terminated C string.
                let p = unsafe { dlsym(handle, name.as_ptr()) };
                (!p.is_null()).then_some(p)
            };

            let create_p = sym(c"NStatManagerCreate")?;
            let add_tcp_p = sym(c"NStatManagerAddAllTCPWithFilter")?;
            let add_udp_p = sym(c"NStatManagerAddAllUDPWithFilter")?;
            let query_all_p = sym(c"NStatManagerQueryAllSourcesDescriptions")?;
            let destroy_p = sym(c"NStatManagerDestroy")?;
            let set_desc_block_p = sym(c"NStatSourceSetDescriptionBlock")?;
            let key_pid_p = sym(c"kNStatSrcKeyPID")?;
            let key_rx_p = sym(c"kNStatSrcKeyRxBytes")?;
            let key_tx_p = sym(c"kNStatSrcKeyTxBytes")?;

            // SAFETY: Each symbol was looked up by its exact exported name in
            // `NetworkStatistics.framework` and matches its C ABI signature / `CFStringRef*` global.
            unsafe {
                let key_pid = *key_pid_p.cast::<CFStringRef>();
                let key_rx = *key_rx_p.cast::<CFStringRef>();
                let key_tx = *key_tx_p.cast::<CFStringRef>();
                if key_pid.is_null() || key_rx.is_null() || key_tx.is_null() {
                    return None;
                }
                Some(NStatApi {
                    create: std::mem::transmute::<*mut c_void, NStatCreateFn>(create_p),
                    add_tcp: std::mem::transmute::<*mut c_void, NStatAddAllFn>(add_tcp_p),
                    add_udp: std::mem::transmute::<*mut c_void, NStatAddAllFn>(add_udp_p),
                    query_all: std::mem::transmute::<*mut c_void, NStatQueryAllFn>(query_all_p),
                    destroy: std::mem::transmute::<*mut c_void, NStatDestroyFn>(destroy_p),
                    set_desc_block: std::mem::transmute::<*mut c_void, NStatSetDescBlockFn>(
                        set_desc_block_p,
                    ),
                    key_pid,
                    key_rx,
                    key_tx,
                })
            }
        })
        .as_ref()
    }
}

struct NStatCollectCtx {
    api: &'static NStatApi,
    totals: Mutex<HashMap<u32, (u64, u64)>>,
    done: (Mutex<bool>, Condvar),
}

fn make_arc_block(invoke: *const c_void, ctx: *const NStatCollectCtx) -> BlockLiteralArc {
    BlockLiteralArc {
        isa: ptr::addr_of!(_NSConcreteStackBlock).cast::<c_void>(),
        flags: BLOCK_HAS_COPY_DISPOSE,
        reserved: 0,
        invoke,
        descriptor: ptr::addr_of!(BLOCK_DESCRIPTOR_ARC),
        ctx,
    }
}

extern "C" fn nstat_source_desc_invoke(block: *const BlockLiteralArc, desc: CFDictionaryRef) {
    if block.is_null() || desc.is_null() {
        return;
    }
    // SAFETY: `block` is a heap-copied `BlockLiteralArc` holding a strong `Arc<NStatCollectCtx>`
    // count via `block_copy_arc` until `block_dispose_arc` runs.
    let ctx = unsafe {
        let ptr = (*block).ctx;
        if ptr.is_null() {
            return;
        }
        &*ptr
    };
    let api = ctx.api;
    let Some(pid_i64) = cf_dict_i64(desc, api.key_pid) else {
        return;
    };
    let Ok(pid) = u32::try_from(pid_i64) else {
        return;
    };
    if pid == 0 {
        return;
    }
    let rx = cf_dict_i64(desc, api.key_rx)
        .and_then(|v| u64::try_from(v).ok())
        .unwrap_or(0);
    let tx = cf_dict_i64(desc, api.key_tx)
        .and_then(|v| u64::try_from(v).ok())
        .unwrap_or(0);

    let mut guard = ctx
        .totals
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let entry = guard.entry(pid).or_insert((0, 0));
    entry.0 = entry.0.saturating_add(rx);
    entry.1 = entry.1.saturating_add(tx);
}

extern "C" fn nstat_source_added_invoke(
    block: *const BlockLiteralArc,
    src: NStatSourceRef,
    _arg: *mut c_void,
) {
    if block.is_null() || src.is_null() {
        return;
    }
    // SAFETY: `block` is a heap-copied `BlockLiteralArc` holding a strong `Arc<NStatCollectCtx>`
    // count; `ctx_ptr` remains valid for the duration of this callback so `NStatSourceSetDescriptionBlock`
    // can `Block_copy` `desc_block` and retain its own strong count.
    let (ctx_ptr, api) = unsafe {
        let ptr = (*block).ctx;
        if ptr.is_null() {
            return;
        }
        (ptr, (*ptr).api)
    };
    let desc_block = make_arc_block(nstat_source_desc_invoke as *const c_void, ctx_ptr);
    // SAFETY: `src` is a valid `NStatSourceRef` and `desc_block` conforms to `Block_descriptor_2`.
    unsafe {
        (api.set_desc_block)(src, ptr::addr_of!(desc_block).cast::<c_void>());
    }
}

extern "C" fn nstat_query_done_invoke(block: *const BlockLiteralArc) {
    if block.is_null() {
        return;
    }
    // SAFETY: `block` is a heap-copied `BlockLiteralArc` holding a strong `Arc<NStatCollectCtx>`.
    let ctx = unsafe {
        let ptr = (*block).ctx;
        if ptr.is_null() {
            return;
        }
        &*ptr
    };
    let mut done = ctx
        .done
        .0
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    *done = true;
    ctx.done.1.notify_all();
}

/// Extracts a signed 64-bit integer from a `CFDictionaryRef` by `CFStringRef` key.
fn cf_dict_i64(dict: CFDictionaryRef, key: CFStringRef) -> Option<i64> {
    if dict.is_null() || key.is_null() {
        return None;
    }
    // SAFETY: Both `dict` and `key` are valid non-null CF references; returned value is borrowed.
    let val = unsafe { CFDictionaryGetValue(dict, key) };
    if val.is_null() {
        return None;
    }
    // SAFETY: `val` is non-null; verify its CFTypeID is `CFNumber` before calling `CFNumberGetValue`.
    if unsafe { CFGetTypeID(val) != CFNumberGetTypeID() } {
        return None;
    }
    let mut out: i64 = 0;
    // SAFETY: `val` was verified to be a `CFNumberRef` and `out` is valid stack storage.
    let ok = unsafe {
        CFNumberGetValue(
            val,
            K_CF_NUMBER_SINT64_TYPE,
            ptr::addr_of_mut!(out).cast::<c_void>(),
        )
    };
    (ok != 0).then_some(out)
}

/// Samples cumulative per-PID `(bytes_in, bytes_out)` directly via `NetworkStatistics.framework`.
/// Returns an empty map cleanly if the framework is unavailable.
pub(crate) fn native_net_sample() -> HashMap<u32, (u64, u64)> {
    let Some(api) = NStatApi::load() else {
        return HashMap::new();
    };
    // SAFETY: Label is a valid NUL-terminated C string; null attr creates a serial queue.
    let queue = unsafe { dispatch_queue_create(c"owo.monitor.nstat".as_ptr(), ptr::null()) };
    if queue.is_null() {
        return HashMap::new();
    }

    let collect_ctx = Arc::new(NStatCollectCtx {
        api,
        totals: Mutex::new(HashMap::new()),
        done: (Mutex::new(false), Condvar::new()),
    });
    let ctx_ptr = Arc::as_ptr(&collect_ctx);
    let source_block = make_arc_block(nstat_source_added_invoke as *const c_void, ctx_ptr);

    // SAFETY: `queue` is a valid serial dispatch queue and `source_block` conforms to the Apple
    // `Block_descriptor_2` ABI; `Block_copy` retains `Arc<NStatCollectCtx>` via `block_copy_arc`.
    let mgr = unsafe {
        (api.create)(
            ptr::null(),
            queue,
            ptr::addr_of!(source_block).cast::<c_void>(),
        )
    };
    if !mgr.is_null() {
        // SAFETY: `mgr` is a valid non-null `NStatManagerRef`.
        unsafe {
            let _ = (api.add_tcp)(mgr, 0, 0);
            let _ = (api.add_udp)(mgr, 0, 0);
        }
        let done_block = make_arc_block(nstat_query_done_invoke as *const c_void, ctx_ptr);
        // SAFETY: `mgr` is valid and `done_block` retains `Arc<NStatCollectCtx>` on `Block_copy`.
        unsafe {
            (api.query_all)(mgr, ptr::addr_of!(done_block).cast::<c_void>());
        }
        let guard = collect_ctx
            .done
            .0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let _ = collect_ctx
            .done
            .1
            .wait_timeout_while(guard, NSTAT_TIMEOUT, |done| !*done);
        // SAFETY: `mgr` is a valid `NStatManagerRef`; any late callbacks safely hold their own `Arc`.
        unsafe {
            (api.destroy)(mgr);
        }
    }

    // SAFETY: `queue` is a valid owned dispatch queue created above.
    unsafe {
        dispatch_release(queue);
    }

    let mut guard = collect_ctx
        .totals
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    std::mem::take(&mut *guard)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn qos_utility_succeeds_on_macos() {
        assert!(set_thread_qos_utility());
    }

    #[test]
    fn iokit_keep_awake_acquires_and_releases() {
        let guard = KeepAwakeGuard::acquire();
        assert!(guard.is_some());
        drop(guard);
    }

    #[test]
    fn mach_vm_and_proc_task_info_return_nonzero_metrics() {
        let vm = mach_vm_stats();
        assert!(vm.is_some());

        let self_info = mach_proc_task_info(std::process::id());
        assert!(self_info.is_some());
        if let Some(info) = self_info {
            assert!(info.resident_bytes > 0);
        }
    }

    #[test]
    fn ioreport_energy_and_residency_math() {
        assert_eq!(active_residency_pct(0, 0), None);
        assert_eq!(active_residency_pct(100, 25), Some(75.0));
        assert_eq!(active_residency_pct(100, 120), Some(0.0));
        assert!(is_idle_state("IDLE"));
        assert!(is_idle_state("OFF"));
        assert!(is_idle_state("DOWN"));
        assert!(!is_idle_state("P0"));

        let w_mj = energy_delta_to_watts(2000, "mJ", 2.0);
        assert!(w_mj.is_some_and(|w| (w - 1.0).abs() < 1e-4));
        let w_uj = energy_delta_to_watts(500_000, "uJ", 0.5);
        assert!(w_uj.is_some_and(|w| (w - 1.0).abs() < 1e-4));
        let w_nj = energy_delta_to_watts(1_000_000_000, "nJ", 1.0);
        assert!(w_nj.is_some_and(|w| (w - 1.0).abs() < 1e-4));
        assert_eq!(energy_delta_to_watts(-5, "mJ", 1.0), None);
        assert_eq!(energy_delta_to_watts(100, "unknown", 1.0), None);

        let mut acc = IoReportAccumulator::default();
        acc.record_residency("CPU Stats", "ECPU0", 20.0);
        acc.record_residency("CPU Stats", "ECPU1", 40.0);
        acc.record_residency("CPU Stats", "PCPU", 80.0);
        acc.record_residency("GPU Stats", "GPUPH", 12.5);
        acc.record_watts("CPU Energy", 4.5);
        acc.record_watts("GPU Energy", 1.2);
        acc.record_watts("ANE", 0.3);
        let metrics = acc.finish(Some(1024));
        assert_eq!(metrics.e_cluster_pct, Some(30.0));
        assert_eq!(metrics.p_cluster_pct, Some(80.0));
        assert_eq!(metrics.gpu_pct, Some(12.5));
        assert_eq!(metrics.cpu_watts, Some(4.5));
        assert_eq!(metrics.gpu_watts, Some(1.2));
        assert_eq!(metrics.ane_watts, Some(0.3));
        assert_eq!(metrics.compressed_mem_bytes, Some(1024));
    }

    #[test]
    fn ioreport_accumulator_zero_and_partial_counts() {
        let empty = IoReportAccumulator::default().finish(None);
        assert_eq!(empty.e_cluster_pct, None);
        assert_eq!(empty.p_cluster_pct, None);
        assert_eq!(empty.gpu_pct, None);
        assert_eq!(empty.cpu_watts, None);
        assert_eq!(empty.gpu_watts, None);
        assert_eq!(empty.ane_watts, None);
        assert_eq!(empty.compressed_mem_bytes, None);

        let mut partial = IoReportAccumulator::default();
        partial.record_residency("CPU Stats", "PCPU0", 50.0);
        partial.record_residency("CPU Stats", "PCPU1", 70.0);
        let metrics = partial.finish(Some(512));
        assert_eq!(metrics.e_cluster_pct, None);
        assert_eq!(metrics.p_cluster_pct, Some(60.0));
        assert_eq!(metrics.gpu_pct, None);
        assert_eq!(metrics.compressed_mem_bytes, Some(512));
    }

    #[test]
    fn ioreport_smoke_does_not_panic() {
        if let Some(mut sampler) = IoReportSampler::new() {
            // First sample establishes baseline; second produces a delta (may be empty in VMs).
            assert!(sampler.sample().is_none());
            std::thread::sleep(std::time::Duration::from_millis(50));
            let _ = sampler.sample();
        }
    }

    #[test]
    fn native_net_smoke_does_not_panic() {
        let net = native_net_sample();
        // Verify all returned PIDs are non-zero; on live macOS with active sockets, `net` is populated.
        assert!(net.keys().all(|&pid| pid > 0));
    }
}

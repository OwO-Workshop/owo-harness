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
use std::sync::Mutex;
use std::time::Instant;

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

/// `DISPATCH_TIME_FOREVER` / timeout helper (2 seconds in nanoseconds).
const NSTAT_TIMEOUT_NS: i64 = 2_000_000_000;

type CFTypeRef = *const c_void;
type CFAllocatorRef = *const c_void;
type CFStringRef = *const c_void;
type CFDictionaryRef = *const c_void;
type CFMutableDictionaryRef = *mut c_void;
type CFArrayRef = *const c_void;
type CFNumberRef = *const c_void;
type IOReportSubscriptionRef = *mut c_void;
type DispatchQueue = *mut c_void;
type DispatchSemaphore = *mut c_void;
type NStatManagerRef = *mut c_void;
type NStatSourceRef = *mut c_void;

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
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
    fn dispatch_sync_f(
        queue: DispatchQueue,
        context: *mut c_void,
        work: extern "C" fn(*mut c_void),
    );
    fn dispatch_semaphore_create(value: isize) -> DispatchSemaphore;
    fn dispatch_semaphore_signal(dsema: DispatchSemaphore) -> isize;
    fn dispatch_semaphore_wait(dsema: DispatchSemaphore, timeout: u64) -> isize;
    fn dispatch_time(when: u64, delta: i64) -> u64;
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

/// Apple Silicon telemetry snapshot sampled from `IOReport` and Mach `host_statistics64`.
#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct SiliconMetrics {
    /// Efficiency cluster active residency percentage (`0.0..=100.0`).
    pub(crate) e_cluster_pct: Option<f32>,
    /// Performance cluster active residency percentage (`0.0..=100.0`).
    pub(crate) p_cluster_pct: Option<f32>,
    /// GPU active residency percentage (`0.0..=100.0`).
    pub(crate) gpu_pct: Option<f32>,
    /// CPU package power draw in Watts.
    pub(crate) cpu_watts: Option<f32>,
    /// GPU power draw in Watts.
    pub(crate) gpu_watts: Option<f32>,
    /// Apple Neural Engine power draw in Watts.
    pub(crate) ane_watts: Option<f32>,
    /// Compressed memory footprint in bytes from Mach `host_statistics64`.
    pub(crate) compressed_mem_bytes: Option<u64>,
}

/// Native Mach VM memory breakdown from `host_statistics64`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct MachVmStats {
    pub(crate) page_size: u64,
    pub(crate) active_bytes: u64,
    pub(crate) wired_bytes: u64,
    pub(crate) compressed_bytes: u64,
    pub(crate) free_bytes: u64,
}

/// Native Mach process task info from `proc_pidinfo(PROC_PIDTASKINFO)`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct MachProcTaskInfo {
    pub(crate) resident_bytes: u64,
    pub(crate) virtual_bytes: u64,
    pub(crate) total_user_ns: u64,
    pub(crate) total_system_ns: u64,
    pub(crate) thread_count: i32,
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
    // SAFETY: `mach_host_self` takes no arguments and returns the host name port.
    let host = unsafe { mach_host_self() };
    let mut page_size: usize = 0;
    // SAFETY: `page_size` is valid writable stack storage; `host` is the Mach host port.
    if unsafe { host_page_size(host, &mut page_size) } != KERN_SUCCESS || page_size == 0 {
        return None;
    }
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
    let ps = page_size as u64;
    Some(MachVmStats {
        page_size: ps,
        active_bytes: u64::from(stats.active_count).saturating_mul(ps),
        wired_bytes: u64::from(stats.wire_count).saturating_mul(ps),
        compressed_bytes: u64::from(stats.compressor_page_count).saturating_mul(ps),
        free_bytes: u64::from(stats.free_count).saturating_mul(ps),
    })
}

/// Queries native Mach task info for `pid` via `proc_pidinfo(PROC_PIDTASKINFO)`.
#[cfg_attr(not(test), allow(dead_code))]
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
        virtual_bytes: info.pti_virtual_size,
        total_user_ns: info.pti_total_user,
        total_system_ns: info.pti_total_system,
        thread_count: info.pti_threadnum,
    })
}

/// Stateful `IOReport` sampler for Apple Silicon P/E-cluster residency, GPU residency, and watts.
pub(crate) struct IoReportSampler {
    sub: IOReportSubscriptionRef,
    subbed: CFMutableDictionaryRef,
    channels_key: OwnedCf,
    prev_sample: Option<(OwnedCf, Instant)>,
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
        let energy_raw = unsafe { IOReportCopyChannelsInGroup(g_energy.0, ptr::null(), 0, 0, 0) };
        let energy = (!energy_raw.is_null()).then_some(OwnedCf(energy_raw));
        // SAFETY: Same contract as `energy_raw`.
        let cpu_raw = unsafe { IOReportCopyChannelsInGroup(g_cpu.0, sg_cpu.0, 0, 0, 0) };
        let cpu = (!cpu_raw.is_null()).then_some(OwnedCf(cpu_raw));
        // SAFETY: Same contract as `energy_raw`.
        let gpu_raw = unsafe { IOReportCopyChannelsInGroup(g_gpu.0, sg_gpu.0, 0, 0, 0) };
        let gpu = (!gpu_raw.is_null()).then_some(OwnedCf(gpu_raw));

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

        let mut subbed: CFMutableDictionaryRef = ptr::null_mut();
        // SAFETY: `merged_raw` is a valid mutable channel dictionary; `subbed` receives an owned
        // mutable dictionary on success when both `sub` and `subbed` are non-null.
        let sub = unsafe { IOReportCreateSubscription(ptr::null_mut(), merged_raw, &mut subbed, 0, ptr::null()) };
        if sub.is_null() || subbed.is_null() {
            if !subbed.is_null() {
                // SAFETY: `subbed` is non-null and owned.
                unsafe { CFRelease(subbed.cast_const()) };
            }
            return None;
        }

        Some(Self {
            sub,
            subbed,
            channels_key,
            prev_sample: None,
        })
    }

    /// Takes a new `IOReport` sample and returns delta residency/power metrics since the last call.
    pub(crate) fn sample(&mut self) -> Option<SiliconMetrics> {
        // SAFETY: `self.sub` and `self.subbed` are valid non-null subscription handles kept alive
        // for the lifetime of `self`. Returned `CFDictionaryRef` follows the Create rule.
        let curr_raw = unsafe { IOReportCreateSamples(self.sub, self.subbed, ptr::null()) };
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
        // SAFETY: `IOReportChannels` in a delta sample dictionary is a `CFArrayRef` of channel dicts.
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

impl Drop for IoReportSampler {
    fn drop(&mut self) {
        self.prev_sample = None;
        if !self.subbed.is_null() {
            // SAFETY: `self.subbed` was created by `IOReportCreateSubscription` and is released once.
            unsafe {
                CFRelease(self.subbed.cast_const());
            }
        }
    }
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
            e_cluster_pct: (self.e_count > 0).then(|| self.e_sum / self.e_count as f32),
            p_cluster_pct: (self.p_count > 0).then(|| self.p_sum / self.p_count as f32),
            gpu_pct: (self.gpu_count > 0).then(|| self.gpu_sum / self.gpu_count as f32),
            cpu_watts: self.cpu_watts,
            gpu_watts: self.gpu_watts,
            ane_watts: self.ane_watts,
            compressed_mem_bytes,
        }
    }
}

/// Standard Apple C-Block descriptor (`Block_descriptor_1` ABI).
#[repr(C)]
struct BlockDescriptor {
    reserved: usize,
    size: usize,
}

/// Standard Apple C-Block literal capturing one opaque context pointer.
#[repr(C)]
struct BlockLiteral1 {
    isa: *const c_void,
    flags: c_int,
    reserved: c_int,
    invoke: *const c_void,
    descriptor: *const BlockDescriptor,
    ctx: *const c_void,
}

static BLOCK_DESCRIPTOR_1: BlockDescriptor = BlockDescriptor {
    reserved: 0,
    size: std::mem::size_of::<BlockLiteral1>(),
};

type NStatCreateFn = unsafe extern "C" fn(CFAllocatorRef, DispatchQueue, *const c_void) -> NStatManagerRef;
type NStatAddAllFn = unsafe extern "C" fn(NStatManagerRef, u64, u64) -> c_int;
type NStatQueryAllFn = unsafe extern "C" fn(NStatManagerRef, *const c_void);
type NStatDestroyFn = unsafe extern "C" fn(NStatManagerRef);
type NStatCopyDictFn = unsafe extern "C" fn(NStatSourceRef) -> CFDictionaryRef;

struct NStatApi {
    create: NStatCreateFn,
    add_tcp: NStatAddAllFn,
    add_udp: NStatAddAllFn,
    query_all: NStatQueryAllFn,
    destroy: NStatDestroyFn,
    copy_counts: NStatCopyDictFn,
    copy_props: NStatCopyDictFn,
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
        static API: std::sync::OnceLock<Option<NStatApi>> = std::sync::OnceLock::new();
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
            let query_all_p = sym(c"NStatManagerQueryAllSources")?;
            let destroy_p = sym(c"NStatManagerDestroy")?;
            let copy_counts_p = sym(c"NStatSourceCopyCounts")?;
            let copy_props_p = sym(c"NStatSourceCopyProperties")?;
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
                    copy_counts: std::mem::transmute::<*mut c_void, NStatCopyDictFn>(copy_counts_p),
                    copy_props: std::mem::transmute::<*mut c_void, NStatCopyDictFn>(copy_props_p),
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
}

extern "C" fn nstat_source_added_invoke(block: *const BlockLiteral1, src: NStatSourceRef, _arg: *mut c_void) {
    if block.is_null() || src.is_null() {
        return;
    }
    // SAFETY: `block` is a valid `BlockLiteral1` whose `ctx` points to a live `NStatCollectCtx`
    // pinned on the stack of `native_net_sample` until the serial dispatch queue is drained.
    let ctx = unsafe {
        let b = &*block;
        if b.ctx.is_null() {
            return;
        }
        &*b.ctx.cast::<NStatCollectCtx>()
    };
    let api = ctx.api;

    // SAFETY: `src` is a valid `NStatSourceRef` passed by `NetworkStatistics`; both copy calls
    // return owned `CFDictionaryRef`s (or null) following the Copy rule.
    let props_raw = unsafe { (api.copy_props)(src) };
    let props = (!props_raw.is_null()).then_some(OwnedCf(props_raw));
    // SAFETY: Same contract as `props_raw`.
    let counts_raw = unsafe { (api.copy_counts)(src) };
    let counts = (!counts_raw.is_null()).then_some(OwnedCf(counts_raw));

    let pid_i64 = props
        .as_ref()
        .and_then(|d| cf_dict_i64(d.0, api.key_pid))
        .unwrap_or(0);
    let Ok(pid) = u32::try_from(pid_i64) else {
        return;
    };
    if pid == 0 {
        return;
    }
    let rx = counts
        .as_ref()
        .and_then(|d| cf_dict_i64(d.0, api.key_rx))
        .and_then(|v| u64::try_from(v).ok())
        .unwrap_or(0);
    let tx = counts
        .as_ref()
        .and_then(|d| cf_dict_i64(d.0, api.key_tx))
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

extern "C" fn nstat_query_done_invoke(block: *const BlockLiteral1) {
    if block.is_null() {
        return;
    }
    // SAFETY: `block` is a valid `BlockLiteral1` whose `ctx` is a valid `DispatchSemaphore` kept
    // alive until after `dispatch_sync_f` drains the serial queue.
    unsafe {
        let sem = (*block).ctx as DispatchSemaphore;
        if !sem.is_null() {
            dispatch_semaphore_signal(sem);
        }
    }
}

extern "C" fn dispatch_noop(_ctx: *mut c_void) {}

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
    let mut out: i64 = 0;
    // SAFETY: `val` is a `CFNumberRef` from `NetworkStatistics` and `out` is valid stack storage.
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
    // SAFETY: Initial semaphore count 0 is valid.
    let sem = unsafe { dispatch_semaphore_create(0) };
    if sem.is_null() {
        // SAFETY: `queue` is a valid owned dispatch queue.
        unsafe { dispatch_release(queue) };
        return HashMap::new();
    }

    let collect_ctx = NStatCollectCtx {
        api,
        totals: Mutex::new(HashMap::new()),
    };

    let stack_block_isa = ptr::addr_of!(_NSConcreteStackBlock).cast::<c_void>();
    let source_block = BlockLiteral1 {
        isa: stack_block_isa,
        flags: 0,
        reserved: 0,
        invoke: nstat_source_added_invoke as *const c_void,
        descriptor: ptr::addr_of!(BLOCK_DESCRIPTOR_1),
        ctx: ptr::addr_of!(collect_ctx).cast::<c_void>(),
    };

    // SAFETY: `queue` is a valid serial dispatch queue and `source_block` conforms to the Apple
    // Block ABI; `NStatManagerCreate` copies the block if retained and is destroyed before
    // `collect_ctx` leaves scope.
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
        let done_block = BlockLiteral1 {
            isa: stack_block_isa,
            flags: 0,
            reserved: 0,
            invoke: nstat_query_done_invoke as *const c_void,
            descriptor: ptr::addr_of!(BLOCK_DESCRIPTOR_1),
            ctx: sem.cast_const(),
        };
        // SAFETY: `mgr` is valid and `done_block` conforms to the Apple Block ABI; `sem` stays
        // alive until after `NStatManagerDestroy` and `dispatch_sync_f` drain `queue`.
        unsafe {
            (api.query_all)(mgr, ptr::addr_of!(done_block).cast::<c_void>());
            let deadline = dispatch_time(0, NSTAT_TIMEOUT_NS);
            let _ = dispatch_semaphore_wait(sem, deadline);
            (api.destroy)(mgr);
            // Drain the serial queue so no in-flight callback can touch `collect_ctx` or `sem`.
            dispatch_sync_f(queue, ptr::null_mut(), dispatch_noop);
        }
    }

    // SAFETY: Both `sem` and `queue` are owned dispatch objects with no pending callbacks.
    unsafe {
        dispatch_release(sem);
        dispatch_release(queue);
    }

    collect_ctx
        .totals
        .into_inner()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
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
        if let Some(stats) = vm {
            assert!(stats.page_size >= 4096);
            assert!(stats.active_bytes + stats.wired_bytes + stats.free_bytes > 0);
        }

        let self_info = mach_proc_task_info(std::process::id());
        assert!(self_info.is_some());
        if let Some(info) = self_info {
            assert!(info.resident_bytes > 0);
            assert!(info.thread_count >= 1);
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
    fn ioreport_and_native_net_smoke_do_not_panic() {
        if let Some(mut sampler) = IoReportSampler::new() {
            // First sample establishes baseline; second produces a delta (may be empty in VMs).
            assert!(sampler.sample().is_none());
            std::thread::sleep(std::time::Duration::from_millis(50));
            let _ = sampler.sample();
        }
        let _ = native_net_sample();
    }
}

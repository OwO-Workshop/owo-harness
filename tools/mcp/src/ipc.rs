//! `0600` `AF_UNIX` Service RPC v1 transport, bounded NDJSON framing, and peer authentication
//! (`getpeereid()` + `LOCAL_PEERPID` + `LOCAL_PEERTOKEN` on macOS; `SO_PEERCRED` on Linux).

use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::sync::Mutex;
use std::time::Duration;

use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// OwO Service RPC protocol version (matches `owo-ipc::SERVICE_RPC_VERSION`).
pub const SERVICE_RPC_VERSION: u32 = 1;

/// Strict maximum NDJSON frame size (1 MiB, matches `owo-ipc::MAX_FRAME_BYTES`).
pub const MAX_FRAME_BYTES: usize = 1024 * 1024;

/// Default read/write timeout applied to accepted Service RPC v1 server connections.
const SERVER_IO_TIMEOUT: Duration = Duration::from_secs(30);

/// Serializes temporary `umask(0o177)` around `UnixListener::bind` so concurrent binds
/// cannot race on the process-wide umask.
static UMASK_LOCK: Mutex<()> = Mutex::new(());

/// Error category returned while reading a bounded NDJSON frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FrameReadError {
    /// Underlying stream I/O failure (caller should terminate the loop).
    Io(String),
    /// Single frame exceeded `MAX_FRAME_BYTES` (remaining bytes through `\n` have been drained).
    TooLarge(String),
}

impl std::fmt::Display for FrameReadError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Io(msg) | Self::TooLarge(msg) => f.write_str(msg),
        }
    }
}

/// Verified peer credentials extracted from a connected `AF_UNIX` stream socket.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PeerCredentials {
    pub uid: u32,
    pub gid: u32,
    pub pid: Option<i32>,
    /// macOS `audit_token_t` (`[u32; 8]`, 32 bytes) from `LOCAL_PEERTOKEN`.
    pub audit_token: Option<[u32; 8]>,
}

/// JSON-RPC 2.0 request envelope used over `AF_UNIX` Service RPC v1 sockets.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RpcRequest {
    pub jsonrpc: String,
    pub id: Value,
    pub method: String,
    #[serde(default)]
    pub params: Value,
}

/// JSON-RPC 2.0 error payload.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RpcErrorObj {
    pub code: i32,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<Value>,
}

/// JSON-RPC 2.0 response envelope.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RpcResponse {
    pub jsonrpc: String,
    pub id: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<RpcErrorObj>,
}

impl RpcResponse {
    /// Builds a JSON-RPC 2.0 success response.
    #[must_use]
    pub fn ok(id: Value, result: Value) -> Self {
        Self {
            jsonrpc: "2.0".to_string(),
            id,
            result: Some(result),
            error: None,
        }
    }

    /// Builds a JSON-RPC 2.0 error response.
    #[must_use]
    pub fn err(id: Value, code: i32, message: impl Into<String>) -> Self {
        Self {
            jsonrpc: "2.0".to_string(),
            id,
            result: None,
            error: Some(RpcErrorObj {
                code,
                message: message.into(),
                data: None,
            }),
        }
    }
}

/// Result for Service RPC v1 `ping`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PingResult {
    pub ok: bool,
    pub service: String,
    pub version: String,
    pub pid: u32,
}

/// Service health state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum HealthStatus {
    Ok,
    Degraded,
    Error,
}

/// Result for Service RPC v1 `health`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct HealthResult {
    pub status: HealthStatus,
    pub service: String,
    pub version: String,
    pub uptime_secs: u64,
    #[serde(default)]
    pub details: Value,
}

/// Tool definition advertised over `service/describe` (matches `owo-ipc::ServiceToolDef`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ServiceToolDef {
    pub name: String,
    pub description: String,
    #[serde(rename = "inputSchema")]
    pub input_schema: Value,
    #[serde(default)]
    pub read_only: bool,
    #[serde(default)]
    pub destructive: bool,
}

/// Result for Service RPC v1 `service/describe`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ServiceDescribeResult {
    pub service: String,
    pub version: String,
    pub protocol_version: u32,
    pub tools: Vec<ServiceToolDef>,
}

/// Parameters for Service RPC v1 `tools/call`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ToolCallParams {
    pub name: String,
    #[serde(default)]
    pub arguments: Value,
}

/// Text content item returned by `tools/call`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ToolContent {
    #[serde(rename = "type")]
    pub kind: String,
    pub text: String,
}

impl ToolContent {
    /// Constructs a plain text MCP content item.
    #[must_use]
    pub fn text(text: impl Into<String>) -> Self {
        Self {
            kind: "text".to_string(),
            text: text.into(),
        }
    }
}

/// Result for Service RPC v1 `tools/call`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ToolCallResult {
    pub content: Vec<ToolContent>,
    #[serde(default, rename = "isError")]
    pub is_error: bool,
}

/// Reads a single newline-delimited frame strictly bounded to `MAX_FRAME_BYTES`.
/// If a frame exceeds `MAX_FRAME_BYTES`, drains the remainder of the line up to `\n`/EOF
/// so subsequent frames stay synchronized.
pub fn read_frame_bytes<R: BufRead>(reader: &mut R) -> Result<Option<Vec<u8>>, FrameReadError> {
    let mut buf = Vec::new();
    let n = {
        let mut limited = reader.take((MAX_FRAME_BYTES + 1) as u64);
        limited
            .read_until(b'\n', &mut buf)
            .map_err(|e| FrameReadError::Io(format!("failed to read frame: {e}")))?
    };
    if n == 0 {
        return Ok(None);
    }
    if buf.len() > MAX_FRAME_BYTES {
        if buf.last() != Some(&b'\n') {
            let mut discard = Vec::new();
            let _ = reader.read_until(b'\n', &mut discard);
        }
        return Err(FrameReadError::TooLarge(format!(
            "frame exceeds {MAX_FRAME_BYTES}-byte limit"
        )));
    }
    if buf.last() == Some(&b'\n') {
        buf.pop();
    }
    if buf.last() == Some(&b'\r') {
        buf.pop();
    }
    Ok(Some(buf))
}

/// Reads and deserializes one bounded NDJSON frame.
pub fn read_frame<R: BufRead, T: DeserializeOwned>(reader: &mut R) -> Result<Option<T>, String> {
    let Some(bytes) = read_frame_bytes(reader).map_err(|e| e.to_string())? else {
        return Ok(None);
    };
    if bytes.is_empty() {
        return Err("empty NDJSON frame".to_string());
    }
    let val = serde_json::from_slice(&bytes).map_err(|e| format!("invalid JSON frame: {e}"))?;
    Ok(Some(val))
}

/// Serializes `value` as a bounded NDJSON frame (`<= MAX_FRAME_BYTES` including `\n`) and flushes.
pub fn write_frame<W: Write, T: Serialize>(writer: &mut W, value: &T) -> Result<(), String> {
    let mut encoded =
        serde_json::to_vec(value).map_err(|e| format!("failed to encode JSON frame: {e}"))?;
    if encoded.len() + 1 > MAX_FRAME_BYTES {
        return Err(format!(
            "encoded frame exceeds {MAX_FRAME_BYTES}-byte limit"
        ));
    }
    encoded.push(b'\n');
    writer
        .write_all(&encoded)
        .map_err(|e| format!("failed to write frame: {e}"))?;
    writer
        .flush()
        .map_err(|e| format!("failed to flush frame: {e}"))?;
    Ok(())
}

/// Verifies peer credentials on a connected `AF_UNIX` stream socket (fail-closed).
#[cfg(target_os = "macos")]
pub fn verify_peer(fd: RawFd) -> Result<PeerCredentials, String> {
    // macOS <sys/un.h> SOL_LOCAL socket option constants.
    const LOCAL_PEERPID: libc::c_int = 0x002;
    const LOCAL_PEERTOKEN: libc::c_int = 0x006;

    let mut peer_uid: libc::uid_t = 0;
    let mut peer_gid: libc::gid_t = 0;

    // SAFETY: `peer_uid` and `peer_gid` are valid stack pointers; `fd` is a connected socket fd.
    let rc = unsafe { libc::getpeereid(fd, &mut peer_uid, &mut peer_gid) };
    if rc != 0 {
        return Err(format!(
            "getpeereid() failed: {}",
            std::io::Error::last_os_error()
        ));
    }

    // SAFETY: `geteuid()` is infallible and thread-safe.
    let expected_uid = unsafe { libc::geteuid() };
    if peer_uid != expected_uid {
        return Err(format!(
            "peer UID mismatch: got {peer_uid}, expected {expected_uid}"
        ));
    }

    let mut pid_val: libc::pid_t = 0;
    let mut pid_len = std::mem::size_of::<libc::pid_t>() as libc::socklen_t;
    // SAFETY: `pid_val` and `pid_len` are valid stack pointers matching `sizeof(pid_t)`.
    let pid_rc = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_LOCAL,
            LOCAL_PEERPID,
            (&mut pid_val as *mut libc::pid_t).cast::<libc::c_void>(),
            &mut pid_len,
        )
    };
    let pid = if pid_rc == 0
        && pid_len as usize == std::mem::size_of::<libc::pid_t>()
        && pid_val > 0
    {
        Some(pid_val)
    } else {
        None
    };

    let mut token_val: [u32; 8] = [0u32; 8];
    let mut token_len = std::mem::size_of::<[u32; 8]>() as libc::socklen_t;
    // SAFETY: `token_val` matches Darwin `audit_token_t` (`unsigned int val[8]`, 32 bytes).
    let token_rc = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_LOCAL,
            LOCAL_PEERTOKEN,
            token_val.as_mut_ptr().cast::<libc::c_void>(),
            &mut token_len,
        )
    };
    let audit_token =
        if token_rc == 0 && token_len as usize == std::mem::size_of::<[u32; 8]>() {
            Some(token_val)
        } else {
            None
        };

    Ok(PeerCredentials {
        uid: peer_uid,
        gid: peer_gid,
        pid,
        audit_token,
    })
}

/// Verifies peer credentials on a connected Linux `AF_UNIX` stream socket using `SO_PEERCRED`.
#[cfg(target_os = "linux")]
pub fn verify_peer(fd: RawFd) -> Result<PeerCredentials, String> {
    let mut cred = libc::ucred {
        pid: 0,
        uid: 0,
        gid: 0,
    };
    let mut cred_len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;

    // SAFETY: `cred` and `cred_len` are valid stack pointers matching `sizeof(libc::ucred)`.
    let rc = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            (&mut cred as *mut libc::ucred).cast::<libc::c_void>(),
            &mut cred_len,
        )
    };
    if rc != 0 || cred_len as usize != std::mem::size_of::<libc::ucred>() {
        return Err(format!(
            "SO_PEERCRED failed: {}",
            std::io::Error::last_os_error()
        ));
    }

    // SAFETY: `geteuid()` is infallible and thread-safe.
    let expected_uid = unsafe { libc::geteuid() };
    if cred.uid != expected_uid {
        return Err(format!(
            "peer UID mismatch: got {}, expected {expected_uid}",
            cred.uid
        ));
    }

    Ok(PeerCredentials {
        uid: cred.uid,
        gid: cred.gid,
        pid: if cred.pid > 0 { Some(cred.pid) } else { None },
        audit_token: None,
    })
}

/// Fail-closed fallback on unsupported Unix targets.
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub fn verify_peer(_fd: RawFd) -> Result<PeerCredentials, String> {
    Err("peer credential verification is unsupported on this platform".to_string())
}

/// Ensures `dir` exists as a non-symlink directory owned by `geteuid()` with mode `0700`.
pub fn ensure_secure_socket_dir(dir: &Path) -> Result<(), String> {
    if let Ok(meta) = fs::symlink_metadata(dir) {
        if meta.file_type().is_symlink() || !meta.is_dir() {
            return Err(format!(
                "socket directory {} must be a real directory, not a symlink",
                dir.display()
            ));
        }
        // SAFETY: `geteuid()` is infallible and thread-safe.
        let expected_uid = unsafe { libc::geteuid() };
        if meta.uid() != expected_uid {
            return Err(format!(
                "socket directory {} owned by UID {}, expected {expected_uid}",
                dir.display(),
                meta.uid()
            ));
        }
    } else {
        fs::create_dir_all(dir)
            .map_err(|e| format!("failed to create socket dir {}: {e}", dir.display()))?;
    }
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))
        .map_err(|e| format!("failed to chmod 0700 {}: {e}", dir.display()))?;
    Ok(())
}

/// Binds a `0600` `AF_UNIX` listener at `socket_path` inside a `0700` non-symlink directory.
/// Sets `umask(0o177)` around `bind` so the socket is never momentarily group/world-accessible.
pub fn bind_secure_unix_socket(socket_path: &Path) -> Result<UnixListener, String> {
    let parent = socket_path
        .parent()
        .ok_or_else(|| "socket path must have a parent directory".to_string())?;
    ensure_secure_socket_dir(parent)?;

    if let Ok(meta) = fs::symlink_metadata(socket_path) {
        if meta.file_type().is_symlink() || !meta.file_type().is_socket() {
            return Err(format!(
                "refusing to unlink non-socket path {}",
                socket_path.display()
            ));
        }
        fs::remove_file(socket_path)
            .map_err(|e| format!("failed to remove stale socket {}: {e}", socket_path.display()))?;
    }

    let listener = {
        let _guard = UMASK_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // SAFETY: `umask` is a POSIX process call serialized by `UMASK_LOCK` and restored immediately.
        let prev = unsafe { libc::umask(0o177) };
        let res = UnixListener::bind(socket_path);
        // SAFETY: Restores the exact previous umask value.
        unsafe {
            libc::umask(prev);
        }
        res.map_err(|e| format!("failed to bind unix socket {}: {e}", socket_path.display()))?
    };

    fs::set_permissions(socket_path, fs::Permissions::from_mode(0o600)).map_err(|e| {
        let _ = fs::remove_file(socket_path);
        format!("failed to chmod 0600 {}: {e}", socket_path.display())
    })?;
    verify_socket_file(socket_path)?;
    Ok(listener)
}

/// Verifies that `socket_path` is a non-symlink `AF_UNIX` socket owned by `geteuid()` with mode `0600`.
pub fn verify_socket_file(socket_path: &Path) -> Result<(), String> {
    let meta = fs::symlink_metadata(socket_path)
        .map_err(|e| format!("socket {} not accessible: {e}", socket_path.display()))?;
    if meta.file_type().is_symlink() || !meta.file_type().is_socket() {
        return Err(format!(
            "{} is not a non-symlink Unix socket",
            socket_path.display()
        ));
    }
    // SAFETY: `geteuid()` is infallible and thread-safe.
    let expected_uid = unsafe { libc::geteuid() };
    if meta.uid() != expected_uid {
        return Err(format!(
            "socket {} owned by UID {}, expected {expected_uid}",
            socket_path.display(),
            meta.uid()
        ));
    }
    let mode = meta.permissions().mode() & 0o777;
    if mode != 0o600 {
        return Err(format!(
            "socket {} has mode {mode:04o}; expected 0600",
            socket_path.display()
        ));
    }
    Ok(())
}

/// Connects to a verified `0600` `AF_UNIX` socket and verifies the server's peer credentials.
pub fn connect_verified(
    socket_path: &Path,
    timeout: Duration,
) -> Result<(UnixStream, PeerCredentials), String> {
    verify_socket_file(socket_path)?;
    let stream = UnixStream::connect(socket_path)
        .map_err(|e| format!("failed to connect to {}: {e}", socket_path.display()))?;
    stream
        .set_read_timeout(Some(timeout))
        .map_err(|e| format!("failed to set read timeout: {e}"))?;
    stream
        .set_write_timeout(Some(timeout))
        .map_err(|e| format!("failed to set write timeout: {e}"))?;
    let peer = verify_peer(stream.as_raw_fd())?;
    Ok((stream, peer))
}

/// Server-side handler trait for Service RPC v1.
pub trait ServiceHandler {
    fn ping(&self, peer: &PeerCredentials) -> Result<PingResult, String>;
    fn health(&self, peer: &PeerCredentials) -> Result<HealthResult, String>;
    fn describe(&self, peer: &PeerCredentials) -> Result<ServiceDescribeResult, String>;
    fn call_tool(
        &self,
        peer: &PeerCredentials,
        params: ToolCallParams,
    ) -> Result<ToolCallResult, String>;
}

/// Serves bounded Service RPC v1 frames on an accepted `UnixStream` after verifying peer credentials.
pub fn serve_rpc_connection<H: ServiceHandler>(
    stream: UnixStream,
    handler: &H,
) -> Result<(), String> {
    let peer = verify_peer(stream.as_raw_fd())?;
    stream
        .set_read_timeout(Some(SERVER_IO_TIMEOUT))
        .map_err(|e| format!("failed to set server read timeout: {e}"))?;
    stream
        .set_write_timeout(Some(SERVER_IO_TIMEOUT))
        .map_err(|e| format!("failed to set server write timeout: {e}"))?;
    let mut writer = stream
        .try_clone()
        .map_err(|e| format!("failed to clone stream: {e}"))?;
    let mut reader = BufReader::new(stream);

    while let Some(req) = read_frame::<_, RpcRequest>(&mut reader)? {
        let resp = match req.method.as_str() {
            "ping" => match handler.ping(&peer) {
                Ok(res) => serialize_ok(req.id, &res),
                Err(e) => RpcResponse::err(req.id, -32000, e),
            },
            "health" => match handler.health(&peer) {
                Ok(res) => serialize_ok(req.id, &res),
                Err(e) => RpcResponse::err(req.id, -32000, e),
            },
            "service/describe" => match handler.describe(&peer) {
                Ok(res) => serialize_ok(req.id, &res),
                Err(e) => RpcResponse::err(req.id, -32000, e),
            },
            "tools/call" => match serde_json::from_value::<ToolCallParams>(req.params) {
                Ok(params) => match handler.call_tool(&peer, params) {
                    Ok(res) => serialize_ok(req.id, &res),
                    Err(e) => RpcResponse::err(req.id, -32000, e),
                },
                Err(e) => RpcResponse::err(req.id, -32602, format!("invalid params: {e}")),
            },
            other => RpcResponse::err(req.id, -32601, format!("method not found: {other}")),
        };
        write_frame(&mut writer, &resp)?;
    }
    Ok(())
}

fn serialize_ok<T: Serialize>(id: Value, payload: &T) -> RpcResponse {
    match serde_json::to_value(payload) {
        Ok(v) => RpcResponse::ok(id, v),
        Err(e) => RpcResponse::err(id, -32603, format!("serialization error: {e}")),
    }
}

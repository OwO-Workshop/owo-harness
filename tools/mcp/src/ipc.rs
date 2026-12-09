//! `0600` `AF_UNIX` Service RPC v1 framing and thin transport/peer-auth wrappers
//! backed by the shared `.owo-spec/crates/owo-ctl` crate (`getpeereid` + `LOCAL_PEERPID`
//! + `LOCAL_PEERTOKEN` on macOS; `SO_PEERCRED` on Linux).

use std::io::{BufRead, BufReader, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::Duration;

use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;

pub use owo_ctl::{CtlUnixListener, PeerAuthPolicy, VerifiedPeer};

/// OwO Service RPC protocol version (matches `owo-ipc::SERVICE_RPC_VERSION`).
pub const SERVICE_RPC_VERSION: u32 = 1;

/// Strict maximum NDJSON frame size (1 MiB, matches `owo-ipc::MAX_FRAME_BYTES`).
pub const MAX_FRAME_BYTES: usize = 1024 * 1024;

/// Default read/write timeout applied to accepted Service RPC v1 server connections.
const SERVER_IO_TIMEOUT: Duration = Duration::from_secs(30);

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

/// Verified peer credentials extracted from a connected `AF_UNIX` stream socket via `owo-ctl`.
pub type PeerCredentials = VerifiedPeer;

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

/// Verifies peer credentials on a connected `AF_UNIX` stream socket via `owo-ctl` (fail-closed).
pub fn verify_peer(fd: RawFd) -> Result<PeerCredentials, String> {
    owo_ctl::verify_peer(fd).map_err(|e| e.to_string())
}

/// Ensures `dir` exists as a non-symlink directory owned by `geteuid()` with mode `0700`.
pub fn ensure_secure_socket_dir(dir: &Path) -> Result<(), String> {
    owo_ctl::ensure_socket_dir(dir).map_err(|e| e.to_string())
}

/// Binds a hardened `0600` `AF_UNIX` listener at `socket_path` via `owo-ctl::CtlUnixListener`.
pub fn bind_secure_unix_socket(socket_path: &Path) -> Result<CtlUnixListener, String> {
    CtlUnixListener::bind(socket_path).map_err(|e| e.to_string())
}

/// Verifies that `socket_path` is a non-symlink `AF_UNIX` socket owned by `geteuid()` with mode `0600`.
pub fn verify_socket_file(socket_path: &Path) -> Result<(), String> {
    owo_ctl::verify_socket_file(socket_path).map_err(|e| e.to_string())
}

/// Connects to a verified `0600` `AF_UNIX` socket and verifies the server's peer credentials.
pub fn connect_verified(
    socket_path: &Path,
    timeout: Duration,
) -> Result<(UnixStream, PeerCredentials), String> {
    owo_ctl::connect_verified(socket_path, timeout).map_err(|e| e.to_string())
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
    serve_verified_rpc_connection(stream, peer, handler)
}

/// Serves bounded Service RPC v1 frames on an already peer-verified `UnixStream`.
pub fn serve_verified_rpc_connection<H: ServiceHandler>(
    stream: UnixStream,
    peer: PeerCredentials,
    handler: &H,
) -> Result<(), String> {
    owo_ctl::set_nosigpipe(stream.as_raw_fd()).map_err(|e| e.to_string())?;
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

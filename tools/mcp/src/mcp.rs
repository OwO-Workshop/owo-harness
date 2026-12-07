//! Standalone MCP JSON-RPC 2.0 NDJSON stdio server for `owo_harness_*`.

use std::io::{BufRead, Write};

use serde::Deserialize;
use serde_json::{Value, json};

use crate::ipc::{
    FrameReadError, ToolCallParams, ToolCallResult, ToolContent, read_frame_bytes, write_frame,
};
use crate::tools::HarnessContext;

/// MCP protocol version advertised during `initialize`.
pub const MCP_PROTOCOL_VERSION: &str = "2025-03-26";

#[derive(Debug, Deserialize)]
struct IncomingJsonRpc {
    #[allow(dead_code)]
    jsonrpc: Option<String>,
    id: Option<Value>,
    method: String,
    #[serde(default)]
    params: Value,
}

/// Runs the standalone MCP JSON-RPC 2.0 NDJSON loop over `reader` and `writer` until EOF.
pub fn serve_stdio<R: BufRead, W: Write>(
    ctx: &HarnessContext,
    mut reader: R,
    mut writer: W,
) -> Result<(), String> {
    loop {
        let raw = match read_frame_bytes(&mut reader) {
            Ok(Some(bytes)) => bytes,
            Ok(None) => break,
            Err(FrameReadError::TooLarge(err)) => {
                let resp = jsonrpc_error(Value::Null, -32700, &err);
                write_frame(&mut writer, &resp)?;
                continue;
            }
            Err(FrameReadError::Io(err)) => return Err(err),
        };

        if raw.iter().all(|b| b.is_ascii_whitespace()) {
            continue;
        }

        let req: IncomingJsonRpc = match serde_json::from_slice(&raw) {
            Ok(r) => r,
            Err(err) => {
                let resp = jsonrpc_error(Value::Null, -32700, &format!("parse error: {err}"));
                write_frame(&mut writer, &resp)?;
                continue;
            }
        };

        if let Some(reply) = handle_mcp_request(ctx, req) {
            write_frame(&mut writer, &reply)?;
        }
    }
    Ok(())
}

fn handle_mcp_request(ctx: &HarnessContext, req: IncomingJsonRpc) -> Option<Value> {
    if req.method.starts_with("notifications/") {
        return None;
    }
    let id = req.id?;

    match req.method.as_str() {
        "initialize" => Some(jsonrpc_ok(
            id,
            json!({
                "protocolVersion": MCP_PROTOCOL_VERSION,
                "capabilities": {
                    "tools": {
                        "listChanged": false
                    }
                },
                "serverInfo": {
                    "name": "owo-harness-mcp",
                    "version": env!("CARGO_PKG_VERSION")
                }
            }),
        )),
        "ping" => Some(jsonrpc_ok(id, json!({}))),
        "tools/list" => {
            let tools: Vec<Value> = HarnessContext::tool_definitions()
                .into_iter()
                .map(|t| {
                    json!({
                        "name": t.name,
                        "description": t.description,
                        "inputSchema": t.input_schema,
                    })
                })
                .collect();
            Some(jsonrpc_ok(id, json!({ "tools": tools })))
        }
        "tools/call" => match serde_json::from_value::<ToolCallParams>(req.params) {
            Ok(params) => match ctx.execute_tool(&params.name, &params.arguments) {
                Ok(res) => match serde_json::to_value(res) {
                    Ok(v) => Some(jsonrpc_ok(id, v)),
                    Err(e) => Some(jsonrpc_error(id, -32603, &e.to_string())),
                },
                Err(msg) => {
                    let err_res = ToolCallResult {
                        content: vec![ToolContent::text(msg)],
                        is_error: true,
                    };
                    match serde_json::to_value(err_res) {
                        Ok(v) => Some(jsonrpc_ok(id, v)),
                        Err(e) => Some(jsonrpc_error(id, -32603, &e.to_string())),
                    }
                }
            },
            Err(e) => Some(jsonrpc_error(id, -32602, &format!("invalid params: {e}"))),
        },
        other => Some(jsonrpc_error(id, -32601, &format!("method not found: {other}"))),
    }
}

fn jsonrpc_ok(id: Value, result: Value) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": result,
    })
}

fn jsonrpc_error(id: Value, code: i32, message: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {
            "code": code,
            "message": message,
        }
    })
}

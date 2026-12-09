//! `owo-harness-mcp`: Pillar 5 standalone MCP server, `0600` `AF_UNIX` Service RPC v1
//! endpoint, and `owo-ctl/v1` (`owod.sock`) client for OwO Harness (`owo_harness_*`)
//! and OwO Monitor telemetry.

pub mod ctl;
pub mod ipc;
pub mod mcp;
pub mod security;
pub mod tools;

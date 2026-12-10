//! `owo-harness-mcp`: Pillar 5 `0600` `AF_UNIX` Service RPC v1 endpoint and
//! `owo-ctl/v1` (`owod.sock`) client for OwO Harness (`owo_harness_*`)
//! and OwO Monitor telemetry.

pub mod ctl;
pub mod ipc;
pub mod logging;
pub mod security;
pub mod state;
pub mod tools;

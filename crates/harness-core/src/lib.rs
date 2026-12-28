//! Shared fail-closed configuration, path, usage TSV, structured logging, and
//! concurrency-safe `harness.toml` editing library for `owo-monitor` and `owo-harness-mcp`.

pub mod config;
pub mod config_edit;
pub mod fs_guard;
pub mod logging;
pub mod paths;
pub mod usage;

//! Outbound OwO Control service for Harness and Monitor.

use std::env;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use owo_ctl::logging::LogLevel;
use owo_harness_mcp::ctl::{HubClientConfig, HubClientStatus, run_hub_client_loop};
use owo_harness_mcp::logging::{emit_log, init_global_logger};
use owo_harness_mcp::security::{default_approvals_dir, resolve_config_dir, resolve_owo_home};
use owo_harness_mcp::tools::HarnessContext;
use serde_json::{Map, Value};

enum Mode {
    Serve,
    PrintTools,
    Help,
    Version,
}

fn parse_args() -> Result<Mode, String> {
    let mut mode = Mode::Serve;
    for arg in env::args().skip(1) {
        match arg.as_str() {
            "--print-tools" => mode = Mode::PrintTools,
            "-h" | "--help" => return Ok(Mode::Help),
            "-V" | "--version" => return Ok(Mode::Version),
            other => return Err(format!("unknown argument '{other}' (try --help)")),
        }
    }
    Ok(mode)
}

fn main() {
    let mode = match parse_args() {
        Ok(m) => m,
        Err(e) => {
            eprintln!("owo-harness-mcp: {e}");
            std::process::exit(2);
        }
    };

    match mode {
        Mode::Help => {
            println!(
                "owo-harness-mcp {}\n\
                 Register OwO Harness with owod over OwO Control.\n\n\
                 Usage:\n\
                   owo-harness-mcp\n\
                   owo-harness-mcp --print-tools\n\
                   owo-harness-mcp --help | --version",
                env!("CARGO_PKG_VERSION")
            );
            return;
        }
        Mode::Version => {
            println!("owo-harness-mcp {}", env!("CARGO_PKG_VERSION"));
            return;
        }
        Mode::PrintTools => {
            let defs = HarnessContext::tool_definitions();
            match serde_json::to_string_pretty(&defs) {
                Ok(text) => println!("{text}"),
                Err(e) => {
                    eprintln!("owo-harness-mcp: failed to serialize tools: {e}");
                    std::process::exit(1);
                }
            }
            return;
        }
        Mode::Serve => {}
    };

    let Some(owo_home) = resolve_owo_home() else {
        eprintln!("owo-harness-mcp: cannot resolve $OWO_HOME (both OWO_HOME and HOME are unset)");
        std::process::exit(1);
    };
    let Some(config_dir) = resolve_config_dir() else {
        eprintln!("owo-harness-mcp: cannot resolve ~/.config/owo (HOME is unset)");
        std::process::exit(1);
    };

    let _ = init_global_logger(&config_dir);
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, None));

    if env::var_os("OWO_DISABLE_HUB").as_deref() == Some(std::ffi::OsStr::new("1")) {
        eprintln!("owo-harness-mcp: OWO_DISABLE_HUB=1 disables the required Control connection");
        std::process::exit(2);
    }
    {
        let mut fields = Map::new();
        fields.insert(
            "version".into(),
            Value::String(env!("CARGO_PKG_VERSION").into()),
        );
        emit_log(
            None,
            LogLevel::Info,
            "harness::mcp",
            "daemon.started",
            fields,
        );
    }

    let shutdown = Arc::new(AtomicBool::new(false));
    let config = HubClientConfig {
        approvals_dir: default_approvals_dir(),
        ..HubClientConfig::default()
    };
    let status = run_hub_client_loop(ctx, config, Arc::clone(&shutdown));
    match status {
        HubClientStatus::Draining | HubClientStatus::Disconnected
            if shutdown.load(std::sync::atomic::Ordering::Acquire) =>
        {
            emit_log(
                None,
                LogLevel::Info,
                "harness::mcp",
                "daemon.stopped",
                Map::new(),
            );
        }
        _ => {
            eprintln!("owo-harness-mcp: Control client stopped ({status:?})");
            emit_log(
                None,
                LogLevel::Error,
                "harness::ctl",
                "hub.halted",
                Map::new(),
            );
            std::process::exit(1);
        }
    }
}

//! `owo-harness-mcp` CLI entry point:
//! - `--stdio` (default): standalone MCP JSON-RPC 2.0 server over stdin/stdout.
//! - `--serve-socket [path]`: peer-authenticated `0600` `AF_UNIX` Service RPC v1 server.
//! - `--print-tools`: prints canonical `owo_harness_*` tool descriptors as JSON.

use std::env;
use std::io::{self, BufReader};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;

use owo_harness_mcp::ctl::{HubClientConfig, HubClientStatus, run_hub_client_loop};
use owo_harness_mcp::ipc::{bind_secure_unix_socket, serve_verified_rpc_connection};
use owo_harness_mcp::mcp::serve_stdio;
use owo_harness_mcp::security::{
    default_approvals_dir, default_socket_path, resolve_config_dir, resolve_owo_home,
};
use owo_harness_mcp::tools::HarnessContext;

enum Mode {
    Stdio,
    ServeSocket(Option<PathBuf>),
    PrintTools,
    Help,
    Version,
}

fn parse_args() -> Result<Mode, String> {
    let mut args = env::args().skip(1).peekable();
    let mut mode = Mode::Stdio;
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--stdio" => mode = Mode::Stdio,
            "--serve-socket" => {
                let maybe_path = if args.peek().is_some_and(|next| !next.starts_with('-')) {
                    args.next().map(PathBuf::from)
                } else {
                    None
                };
                mode = Mode::ServeSocket(maybe_path);
            }
            "--socket" => {
                let path = args
                    .next()
                    .ok_or_else(|| "--socket requires a path argument".to_string())?;
                mode = Mode::ServeSocket(Some(PathBuf::from(path)));
            }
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
                 Pillar 5 standalone MCP server and 0600 AF_UNIX Service RPC v1 endpoint for OwO Harness.\n\n\
                 Usage:\n\
                   owo-harness-mcp [--stdio]\n\
                   owo-harness-mcp --serve-socket [PATH]\n\
                   owo-harness-mcp --socket PATH\n\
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
        Mode::Stdio | Mode::ServeSocket(_) => {}
    }

    let Some(owo_home) = resolve_owo_home() else {
        eprintln!("owo-harness-mcp: cannot resolve $OWO_HOME (both OWO_HOME and HOME are unset)");
        std::process::exit(1);
    };
    let Some(config_dir) = resolve_config_dir() else {
        eprintln!("owo-harness-mcp: cannot resolve ~/.config/owo (HOME is unset)");
        std::process::exit(1);
    };

    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, None));

    match mode {
        Mode::Stdio => {
            let stdin = io::stdin();
            let stdout = io::stdout();
            if let Err(e) = serve_stdio(&ctx, BufReader::new(stdin.lock()), stdout.lock()) {
                eprintln!("owo-harness-mcp: stdio error: {e}");
                std::process::exit(1);
            }
        }
        Mode::ServeSocket(explicit_path) => {
            let Some(socket_path) = explicit_path.or_else(default_socket_path) else {
                eprintln!("owo-harness-mcp: cannot resolve default socket path");
                std::process::exit(1);
            };
            let listener = match bind_secure_unix_socket(&socket_path) {
                Ok(l) => l,
                Err(e) => {
                    eprintln!("owo-harness-mcp: {e}");
                    std::process::exit(1);
                }
            };

            let hub_shutdown = Arc::new(AtomicBool::new(false));
            if env::var_os("OWO_DISABLE_HUB").as_deref() != Some(std::ffi::OsStr::new("1")) {
                let hub_ctx = Arc::clone(&ctx);
                let hub_flag = Arc::clone(&hub_shutdown);
                let hub_cfg = HubClientConfig {
                    direct_socket_path: Some(socket_path.clone()),
                    approvals_dir: default_approvals_dir(),
                    ..HubClientConfig::default()
                };
                if let Err(e) = thread::Builder::new()
                    .name("owo-harness-ctl".to_string())
                    .spawn(move || {
                        let status = run_hub_client_loop(hub_ctx, hub_cfg, hub_flag);
                        if status == HubClientStatus::SecurityHalted {
                            eprintln!(
                                "owo-harness-mcp: owod.sock client halted on security violation (fail-closed)"
                            );
                        }
                    })
                {
                    eprintln!("owo-harness-mcp: failed to spawn owod.sock client: {e}");
                }
            }

            loop {
                match listener.accept_verified() {
                    Ok((stream, peer)) => {
                        let handler = Arc::clone(&ctx);
                        if let Err(e) = thread::Builder::new()
                            .name("owo-harness-rpc".to_string())
                            .spawn(move || {
                                if let Err(err) =
                                    serve_verified_rpc_connection(stream, peer, handler.as_ref())
                                {
                                    eprintln!("owo-harness-mcp: rpc connection error: {err}");
                                }
                            })
                        {
                            eprintln!("owo-harness-mcp: failed to spawn rpc worker: {e}");
                        }
                    }
                    Err(e) => {
                        eprintln!("owo-harness-mcp: accept error: {e}");
                    }
                }
            }
            #[allow(unreachable_code)]
            {
                hub_shutdown.store(true, Ordering::Relaxed);
            }
        }
        Mode::PrintTools | Mode::Help | Mode::Version => {}
    }
}

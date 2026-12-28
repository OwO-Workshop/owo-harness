//! Ratatui terminal dashboard rendering and formatting helpers for `owo-monitor`.

use std::collections::HashMap;
use std::path::Path;
use std::process::Command;
use std::sync::OnceLock;

use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Cell, Gauge, Paragraph, Row, Table};
use sysinfo::{Disks, System};

use crate::config::AppConfig;
#[cfg(target_os = "macos")]
use crate::macos;
use crate::sessions::Sessions;
use crate::{
    AWAKE, DirUsage, FRAME_MS, KeepAwakeState, MIN_NET_RATE_BPS, NetRates, SiliconMetrics,
    USAGE_STALE_SECS, agent_usage, epoch, format_awake_footer, is_ai, name_of, rate_of,
};

/// Width of the bouncing-ball track in the footer, in terminal cells.
pub(crate) const TRACK: usize = 8;

/// Renders the full 8-panel dashboard and footer bar into `frame`.
// Why: passes independently owned per-frame telemetry references directly into Ratatui layout rendering.
#[allow(clippy::too_many_arguments)]
pub(crate) fn draw(
    frame: &mut Frame,
    config: &AppConfig,
    sys: &System,
    disks: &Disks,
    rates: &NetRates,
    dirs: &DirUsage,
    sessions: &Sessions,
    silicon: &SiliconMetrics,
    tick: usize,
) {
    let [body, bottom, footer] = Layout::vertical([
        Constraint::Min(0),
        Constraint::Length(10),
        Constraint::Length(1),
    ])
    .areas(frame.area());
    let [left, right] = Layout::horizontal([Constraint::Percentage(50); 2]).areas(body);
    let cores = sys.cpus().len() as u16;
    let silicon_summary = format_silicon_summary(silicon);
    let extra_cpu_rows = u16::from(silicon_summary.is_some());
    let [cpu, mem, memtop] = Layout::vertical([
        Constraint::Length(cores + 4 + extra_cpu_rows),
        Constraint::Length(5),
        Constraint::Min(4),
    ])
    .areas(left);
    let [sess, net] = Layout::vertical([Constraint::Percentage(50); 2]).areas(right);
    let [storage, hogs, usage_area] =
        Layout::horizontal([Constraint::Ratio(1, 3); 3]).areas(bottom);
    let [hint, clock] =
        Layout::horizontal([Constraint::Min(0), Constraint::Length(21)]).areas(footer);

    draw_cpu(frame, cpu, sys, silicon_summary.as_deref(), config.no_color);
    draw_mem(frame, mem, sys, silicon.compressed_mem_bytes, config.no_color);
    draw_memtop(frame, memtop, sys, config.no_color);
    draw_storage(frame, storage, disks, config.no_color);
    draw_hogs(frame, hogs, dirs, &config.projects_display, config.no_color);
    draw_sessions(frame, sess, sessions, config.sessions_configured, config.no_color);
    draw_net(frame, net, sys, rates, &config.ai_keywords, config.no_color);
    draw_agent_usage(
        frame,
        usage_area,
        config.usage_tsv_path.as_deref(),
        config.no_color,
    );

    let awake = format_awake_footer(
        AWAKE.get().copied().unwrap_or(KeepAwakeState::Inactive),
        tick as u64 * FRAME_MS as u64 / 1000,
    );
    let refresh_label = if config.refresh_interval_ms.is_multiple_of(1000) {
        format!("{}s", config.refresh_interval_ms / 1000)
    } else {
        format!("{}ms", config.refresh_interval_ms)
    };
    let net_label = if cfg!(target_os = "macos") {
        "network 2s (native)"
    } else {
        "network 2s"
    };
    frame.render_widget(
        Line::from(format!(
            " q/esc quit · cpu+mem {refresh_label} · {net_label} · du {}m{awake} ",
            config.disk_scan_interval_mins
        ))
        .style(fg_style(Color::DarkGray, config.no_color)),
        hint,
    );
    frame.render_widget(
        Line::from(format!("{} {} ", bounce(tick), now_local()))
            .style(fg_style(Color::Cyan, config.no_color))
            .right_aligned(),
        clock,
    );
}

/// Renders the `AGENT USAGE` panel from the configured usage TSV path, supporting partial rows.
pub(crate) fn draw_agent_usage(frame: &mut Frame, area: Rect, usage_file: Option<&Path>, no_color: bool) {
    let usage = agent_usage(usage_file);
    // saturating_sub + max(0) - future or extreme timestamps clamp age to zero instead of overflowing
    let age = usage
        .as_ref()
        .and_then(|row| row.epoch)
        .map_or(0, |ts| epoch().saturating_sub(ts).max(0));
    let title = if age > USAGE_STALE_SECS {
        format!(" AGENT USAGE  (stale {}m) ", age / 60)
    } else {
        " AGENT USAGE ".to_string()
    };
    let block = Block::default().borders(Borders::ALL).title(title);
    let inner = block.inner(area);
    frame.render_widget(block, area);

    let Some(usage) = usage else {
        let cached = usage_file.is_some_and(Path::exists);
        let why = if cached {
            "usage row unreadable - statusline format changed?"
        } else {
            "no usage cached - needs the statusline in a live session"
        };
        frame.render_widget(
            Paragraph::new(Span::styled(why, fg_style(Color::DarkGray, no_color))),
            inner,
        );
        return;
    };

    let [five, seven, _, pace] = Layout::vertical([Constraint::Length(1); 4]).areas(inner);
    frame.render_widget(
        usage_gauge(
            "5h",
            usage.five_hour_pct,
            usage.five_hour_reset.as_deref(),
            no_color,
        ),
        five,
    );
    frame.render_widget(
        usage_gauge(
            "7d",
            usage.seven_day_pct,
            usage.seven_day_reset.as_deref(),
            no_color,
        ),
        seven,
    );

    let pace_line = match usage.pace {
        Some(delta) => {
            // Ahead of the even-burn line is slack; behind it burns the weekly budget early.
            let (mood, color) = match delta {
                p if p >= 5 => ("\u{1f634} coasting", Color::Green),
                p if p > -5 => ("\u{1f44c} on pace", Color::Green),
                p if p > -15 => ("\u{1f525} burning fast", Color::Yellow),
                _ => ("\u{1f525}\u{1f525} torching it", Color::Red),
            };
            Line::from(vec![
                Span::raw("pace "),
                Span::styled(format!("{delta:+}%"), fg_style(color, no_color)),
                Span::raw(format!("  {mood}")),
            ])
        }
        None => Line::from(Span::styled(
            "pace --",
            fg_style(Color::DarkGray, no_color),
        )),
    };
    frame.render_widget(Paragraph::new(pace_line), pace);
}

/// Builds a quota-window gauge (`5h` or `7d`), rendering `--` when the metric is missing.
pub(crate) fn usage_gauge<'a>(
    prefix: &str,
    pct_value: Option<f32>,
    reset: Option<&str>,
    no_color: bool,
) -> Gauge<'a> {
    match pct_value {
        Some(value) => {
            let label = match reset {
                Some(countdown) => format!("{prefix}  {value:.0}%   \u{21ba}{countdown}"),
                None => format!("{prefix}  {value:.0}%"),
            };
            gauge(value, &label, no_color)
        }
        None => Gauge::default()
            .gauge_style(fg_style(Color::DarkGray, no_color))
            .ratio(0.0)
            .label(format!("{prefix}  --")),
    }
}

/// Formats a compact one-line Apple Silicon P/E-cluster + GPU/ANE residency/watts summary.
pub(crate) fn format_silicon_summary(metrics: &SiliconMetrics) -> Option<String> {
    let mut parts = Vec::new();
    if let Some(e) = metrics.e_cluster_pct {
        parts.push(format!("E {e:.0}%"));
    }
    if let Some(p) = metrics.p_cluster_pct {
        parts.push(format!("P {p:.0}%"));
    }
    if let Some(g) = metrics.gpu_pct {
        parts.push(format!("GPU {g:.0}%"));
    }
    let mut watts = Vec::new();
    if let Some(cw) = metrics.cpu_watts {
        watts.push(format!("CPU {cw:.1}W"));
    }
    if let Some(gw) = metrics.gpu_watts {
        watts.push(format!("GPU {gw:.1}W"));
    }
    if let Some(aw) = metrics.ane_watts {
        watts.push(format!("ANE {aw:.1}W"));
    }
    if !watts.is_empty() {
        parts.push(watts.join(" "));
    }
    (!parts.is_empty()).then(|| parts.join(" · "))
}

/// Renders global CPU usage gauge, optional Apple Silicon cluster/power summary, and per-core bars.
pub(crate) fn draw_cpu(
    frame: &mut Frame,
    area: Rect,
    sys: &System,
    silicon_summary: Option<&str>,
    no_color: bool,
) {
    let block = Block::default().borders(Borders::ALL).title(" CPU ");
    let inner = block.inner(area);
    frame.render_widget(block, area);

    let global = sys.global_cpu_usage();
    let per_core = if let Some(summary) = silicon_summary {
        let [total, silicon_row, cores_area] = Layout::vertical([
            Constraint::Length(1),
            Constraint::Length(1),
            Constraint::Min(0),
        ])
        .areas(inner);
        frame.render_widget(gauge(global, &format!("{global:5.1}% total"), no_color), total);
        frame.render_widget(
            Paragraph::new(Span::styled(summary, fg_style(Color::Cyan, no_color))),
            silicon_row,
        );
        cores_area
    } else {
        let [total, cores_area] =
            Layout::vertical([Constraint::Length(1), Constraint::Min(0)]).areas(inner);
        frame.render_widget(gauge(global, &format!("{global:5.1}% total"), no_color), total);
        cores_area
    };

    let lines: Vec<Line> = sys
        .cpus()
        .iter()
        .enumerate()
        .map(|(i, cpu)| {
            let usage = cpu.cpu_usage();
            Line::from(vec![
                Span::raw(format!("{i:>3} ")),
                Span::styled(bar(usage, 20), fg_style(load_color(usage), no_color)),
                Span::raw(format!(" {usage:5.1}%")),
            ])
        })
        .collect();
    frame.render_widget(Paragraph::new(lines), per_core);
}

/// Renders RAM and swap gauges, showing Mach compressed memory in the title when available.
pub(crate) fn draw_mem(
    frame: &mut Frame,
    area: Rect,
    sys: &System,
    compressed_mem_bytes: Option<u64>,
    no_color: bool,
) {
    let title = match compressed_mem_bytes.filter(|&b| b > 0) {
        Some(comp) => format!(" MEMORY  (comp {}) ", bytes(comp)),
        None => " MEMORY ".to_string(),
    };
    let block = Block::default().borders(Borders::ALL).title(title);
    let inner = block.inner(area);
    frame.render_widget(block, area);
    let [ram, swap] = Layout::vertical([Constraint::Length(1), Constraint::Length(1)]).areas(inner);

    let used = pct(sys.used_memory(), sys.total_memory());
    frame.render_widget(
        gauge(
            used,
            &format!(
                "RAM  {} / {}",
                bytes(sys.used_memory()),
                bytes(sys.total_memory())
            ),
            no_color,
        ),
        ram,
    );
    let swap_pct = pct(sys.used_swap(), sys.total_swap());
    frame.render_widget(
        gauge(
            swap_pct,
            &format!(
                "SWAP {} / {}",
                bytes(sys.used_swap()),
                bytes(sys.total_swap())
            ),
            no_color,
        ),
        swap,
    );
}

// ponytail: per-process RSS summed by name, so shared pages are double counted. Good
// enough to answer "who is eating the RAM"; use `footprint`/vmmap for exact numbers.
/// Renders top processes by summed resident memory.
pub(crate) fn draw_memtop(frame: &mut Frame, area: Rect, sys: &System, no_color: bool) {
    let total = sys.total_memory();
    let block = Block::default()
        .borders(Borders::ALL)
        .title(format!(" MEMORY BY PROCESS  (of {}) ", bytes(total)));
    let inner = block.inner(area);
    frame.render_widget(block, area);

    let mut by_name: HashMap<String, u64> = HashMap::new();
    #[cfg(target_os = "macos")]
    for (pid, proc_info) in sys.processes() {
        let rss = macos::mach_proc_task_info(pid.as_u32())
            .map_or_else(|| proc_info.memory(), |ti| ti.resident_bytes);
        *by_name.entry(name_of(proc_info)).or_default() += rss;
    }
    #[cfg(not(target_os = "macos"))]
    for proc_info in sys.processes().values() {
        *by_name.entry(name_of(proc_info)).or_default() += proc_info.memory();
    }
    let mut top: Vec<_> = by_name.into_iter().collect();
    top.sort_by_key(|(_, mem_bytes)| std::cmp::Reverse(*mem_bytes));

    let lines: Vec<Line> = top
        .iter()
        .take(inner.height as usize)
        .map(|(name, mem_bytes)| {
            let share = pct(*mem_bytes, total);
            Line::from(vec![
                Span::raw(format!("{name:<20.20} ")),
                Span::styled(
                    bar(share * 3.0, 12),
                    fg_style(load_color(share * 3.0), no_color),
                ),
                Span::raw(format!(" {:>8} {share:4.1}%", bytes(*mem_bytes))),
            ])
        })
        .collect();
    frame.render_widget(Paragraph::new(lines), inner);
}

/// Renders project disk usage bars under the configured projects directory.
pub(crate) fn draw_hogs(
    frame: &mut Frame,
    area: Rect,
    dirs: &DirUsage,
    projects_display: &str,
    no_color: bool,
) {
    let block = Block::default()
        .borders(Borders::ALL)
        .title(format!(" DISK BY PROJECT  ({projects_display}) "));
    let inner = block.inner(area);
    frame.render_widget(block, area);
    let Some((_, biggest)) = dirs.first() else {
        frame.render_widget(
            Paragraph::new(Span::styled(
                "scanning\u{2026}",
                fg_style(Color::DarkGray, no_color),
            )),
            inner,
        );
        return;
    };
    let lines: Vec<Line> = dirs
        .iter()
        .take(inner.height as usize)
        .map(|(name, size_bytes)| {
            Line::from(vec![
                Span::raw(format!("{name:<20.20} ")),
                Span::styled(
                    bar(pct(*size_bytes, *biggest), 12),
                    fg_style(Color::Blue, no_color),
                ),
                Span::raw(format!(" {:>8}", bytes(*size_bytes))),
            ])
        })
        .collect();
    frame.render_widget(Paragraph::new(lines), inner);
}

/// Renders one storage gauge per distinct non-zero mount point.
pub(crate) fn draw_storage(frame: &mut Frame, area: Rect, disks: &Disks, no_color: bool) {
    let block = Block::default().borders(Borders::ALL).title(" STORAGE ");
    let inner = block.inner(area);
    frame.render_widget(block, area);

    let mut seen = Vec::new();
    let mut y = inner.y;
    for disk in disks.list() {
        if disk.total_space() == 0
            || seen.contains(&disk.mount_point().to_owned())
            || y >= inner.bottom()
        {
            continue;
        }
        seen.push(disk.mount_point().to_owned());
        // saturating_sub - available space can briefly exceed total on APFS snapshots
        let used = disk.total_space().saturating_sub(disk.available_space());
        let label = format!(
            "{:<22} {} / {}",
            disk.mount_point()
                .display()
                .to_string()
                .chars()
                .take(22)
                .collect::<String>(),
            bytes(used),
            bytes(disk.total_space())
        );
        frame.render_widget(
            gauge(pct(used, disk.total_space()), &label, no_color),
            Rect::new(inner.x, y, inner.width, 1),
        );
        y += 1;
    }
}

/// Renders the `AGENT SESSIONS` table, or a muted placeholder when `SESSION_LOGS_GLOB` is unset.
pub(crate) fn draw_sessions(
    frame: &mut Frame,
    area: Rect,
    sessions: &Sessions,
    sessions_configured: bool,
    no_color: bool,
) {
    if !sessions_configured {
        let block = Block::default()
            .borders(Borders::ALL)
            .title(" AGENT SESSIONS ");
        let inner = block.inner(area);
        frame.render_widget(block, area);
        frame.render_widget(
            Paragraph::new(Span::styled(
                "no session logs configured",
                fg_style(Color::DarkGray, no_color),
            )),
            inner,
        );
        return;
    }

    let where_style = fg_style(Color::Magenta, no_color);
    let rows = sessions.iter().map(|session| {
        let folder = session
            .cwd
            .rsplit('/')
            .find(|segment| !segment.is_empty())
            .unwrap_or("?");
        Row::new(vec![
            Cell::from(folder.to_string()).style(where_style),
            Cell::from(ktok(session.tokens)),
            Cell::from(dur(session.age.max(0) as u64)),
            Cell::from(session.label.clone()),
        ])
    });
    let title = format!(" AGENT SESSIONS  {} active (30m) ", sessions.len());
    frame.render_widget(
        Table::new(
            rows,
            [
                Constraint::Length(16),
                Constraint::Length(6),
                Constraint::Length(5),
                Constraint::Min(10),
            ],
        )
        .header(
            Row::new(["WHERE", "CTX", "AGE", "WORKING ON"])
                .style(header_style(no_color)),
        )
        .block(Block::default().borders(Borders::ALL).title(title)),
        area,
    );
}

/// Renders the per-process `NETWORK` table with AI processes highlighted in magenta.
pub(crate) fn draw_net(
    frame: &mut Frame,
    area: Rect,
    sys: &System,
    rates: &NetRates,
    ai_keywords: &[String],
    no_color: bool,
) {
    let mut procs: Vec<_> = sys
        .processes()
        .values()
        .map(|proc_info| (proc_info, rate_of(rates, proc_info.pid())))
        .filter(|(_, (rx, tx))| rx + tx > MIN_NET_RATE_BPS)
        .collect();
    procs.sort_by(|a, b| (b.1.0 + b.1.1).total_cmp(&(a.1.0 + a.1.1)));

    let (total_in, total_out) = rates
        .values()
        .fold((0.0, 0.0), |acc, r| (acc.0 + r.0, acc.1 + r.1));
    let title = format!(" NETWORK  ↓{}  ↑{} ", rate(total_in), rate(total_out));

    let ai_style = fg_style(Color::Magenta, no_color);
    let rows = procs.iter().map(|(proc_info, (rx, tx))| {
        let name = Cell::from(name_of(proc_info));
        Row::new(vec![
            if is_ai(proc_info, ai_keywords) {
                name.style(ai_style)
            } else {
                name
            },
            Cell::from(proc_info.pid().to_string()),
            Cell::from(format!("{:.1}", proc_info.cpu_usage())),
            Cell::from(bytes(proc_info.memory())),
            Cell::from(rate(*rx)),
            Cell::from(rate(*tx)),
        ])
    });
    frame.render_widget(proc_table(rows, &title, no_color), area);
}

/// Builds the bordered network process table with bold cyan headers.
pub(crate) fn proc_table<'a>(
    rows: impl IntoIterator<Item = Row<'a>>,
    title: &'a str,
    no_color: bool,
) -> Table<'a> {
    Table::new(
        rows,
        [
            Constraint::Min(10),
            Constraint::Length(7),
            Constraint::Length(6),
            Constraint::Length(9),
            Constraint::Length(11),
            Constraint::Length(11),
        ],
    )
    .header(
        Row::new(["PROCESS", "PID", "CPU%", "MEM", "NET IN", "NET OUT"])
            .style(header_style(no_color)),
    )
    .block(Block::default().borders(Borders::ALL).title(title.to_string()))
}

/// Returns foreground style for `color`, omitting ANSI colour when `no_color` is set.
pub(crate) fn fg_style(color: Color, no_color: bool) -> Style {
    if no_color {
        Style::default()
    } else {
        Style::default().fg(color)
    }
}

/// Returns bold cyan table-header style, or plain bold when `no_color` is set.
pub(crate) fn header_style(no_color: bool) -> Style {
    if no_color {
        Style::default().add_modifier(Modifier::BOLD)
    } else {
        Style::default()
            .add_modifier(Modifier::BOLD)
            .fg(Color::Cyan)
    }
}

/// Builds a ratatui gauge coloured by [`load_color`], honouring `no_color`.
pub(crate) fn gauge<'a>(percent: f32, label: &str, no_color: bool) -> Gauge<'a> {
    let finite_pct = if percent.is_finite() { percent } else { 0.0 };
    Gauge::default()
        .gauge_style(fg_style(load_color(finite_pct), no_color))
        .ratio((finite_pct as f64 / 100.0).clamp(0.0, 1.0))
        .label(label.to_string())
}

/// Maps a 0..100 utilization percentage to the OwO token ANSI palette (green <60, yellow <85, red >=85).
pub(crate) fn load_color(percent: f32) -> Color {
    match percent {
        p if p < 60.0 => Color::Green,
        p if p < 85.0 => Color::Yellow,
        _ => Color::Red,
    }
}

/// Renders a fixed-width Unicode bar (`█` filled, `·` empty) clamped to `0..=width`.
pub(crate) fn bar(percent: f32, width: usize) -> String {
    let clamped = if percent.is_finite() {
        percent.clamp(0.0, 100.0)
    } else {
        0.0
    };
    let filled = ((clamped / 100.0 * width as f32).round() as usize).min(width);
    format!("{}{}", "█".repeat(filled), "·".repeat(width - filled))
}

/// Computes `used / total * 100.0`, returning `0.0` when `total == 0`.
pub(crate) fn pct(used: u64, total: u64) -> f32 {
    if total == 0 {
        0.0
    } else {
        used as f32 / total as f32 * 100.0
    }
}

/// Renders a bouncing-ball heartbeat across a `TRACK`-wide cell track, period `TRACK * 2 - 2`.
pub(crate) fn bounce(tick: usize) -> String {
    let span = TRACK * 2 - 2;
    let index = tick % span;
    let pos = if index < TRACK { index } else { span - index };
    format!("[{}●{}]", " ".repeat(pos), " ".repeat(TRACK - 1 - pos))
}

/// Formats the current local wall-clock time as `HH:MM:SS`.
pub(crate) fn now_local() -> String {
    clock_str(epoch() + tz_offset())
}

/// Formats signed seconds-since-epoch as `HH:MM:SS`, wrapping cleanly across midnight.
pub(crate) fn clock_str(secs: i64) -> String {
    let day_secs = secs.rem_euclid(86_400);
    format!(
        "{:02}:{:02}:{:02}",
        day_secs / 3600,
        day_secs / 60 % 60,
        day_secs % 60
    )
}

/// Reads the local UTC offset once at startup via `date +%z` (a DST flip mid-run is not tracked).
pub(crate) fn tz_offset() -> i64 {
    static OFFSET: OnceLock<i64> = OnceLock::new();
    *OFFSET.get_or_init(|| {
        Command::new("date")
            .arg("+%z")
            .output()
            .ok()
            .and_then(|output| parse_tz(String::from_utf8_lossy(&output.stdout).trim()))
            .unwrap_or(0)
    })
}

/// Parses an RFC-style UTC offset (`+HHMM` or `-HHMM`, e.g. `-0530` -> `-19800`).
pub(crate) fn parse_tz(s: &str) -> Option<i64> {
    if !s.is_ascii() || s.len() != 5 {
        return None;
    }
    let bytes = s.as_bytes();
    let sign = match bytes[0] {
        b'+' => 1_i64,
        b'-' => -1_i64,
        _ => return None,
    };
    if !bytes[1..].iter().all(u8::is_ascii_digit) {
        return None;
    }
    let hours = s[1..3].parse::<i64>().ok()?;
    let mins = s[3..5].parse::<i64>().ok()?;
    if hours >= 24 || mins >= 60 {
        return None;
    }
    let secs = hours.checked_mul(3600)?.checked_add(mins.checked_mul(60)?)?;
    secs.checked_mul(sign)
}

/// Formats token counts as raw under 1000 or floored thousands (`149032 -> 149k`).
pub(crate) fn ktok(n: u64) -> String {
    if n >= 1000 {
        format!("{}k", n / 1000)
    } else {
        n.to_string()
    }
}

/// Formats a duration in seconds as `9s`, `10m`, `1h23m`, or `2d4h`.
pub(crate) fn dur(secs: u64) -> String {
    match (secs / 86_400, secs / 3600 % 24, secs / 60 % 60) {
        (0, 0, 0) => format!("{secs}s"),
        (0, 0, minutes) => format!("{minutes}m"),
        (0, hours, minutes) => format!("{hours}h{minutes:02}m"),
        (days, hours, _) => format!("{days}d{hours}h"),
    }
}

/// Formats byte counts in 1024-step units (`B`, `K`, `M`, `G`, `T`) with one decimal above bytes.
pub(crate) fn bytes(b: u64) -> String {
    const UNITS: [&str; 5] = ["B", "K", "M", "G", "T"];
    let mut val = b as f64;
    let mut idx = 0;
    while val >= 1024.0 && idx < UNITS.len() - 1 {
        val /= 1024.0;
        idx += 1;
    }
    if idx == 0 {
        format!("{b}B")
    } else {
        format!("{val:.1}{}", UNITS[idx])
    }
}

/// Formats bytes/sec throughput, rendering `-` below 1 B/s or on non-finite values.
pub(crate) fn rate(bps: f64) -> String {
    if !bps.is_finite() || bps < 1.0 {
        "-".into()
    } else {
        format!("{}/s", bytes(bps as u64))
    }
}

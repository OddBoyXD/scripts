// All-in-one INVMC Minecraft Status Guard (Java TCP + Bedrock UDP), Watchdog & Ratatui TUI Control Panel.

use crossterm::{
    event::{self, DisableMouseCapture, EnableMouseCapture, Event, KeyCode, KeyEventKind, MouseEventKind},
    execute,
    terminal::{disable_raw_mode, enable_raw_mode, EnterAlternateScreen, LeaveAlternateScreen},
};
use ratatui::{
    backend::CrosstermBackend,
    layout::{Alignment, Constraint, Direction, Layout, Rect},
    style::{Color, Modifier, Style},
    text::{Line, Span},
    widgets::{Block, BorderType, Borders, Gauge, List, ListItem, ListState, Paragraph, Sparkline, Tabs, Wrap},
    Frame, Terminal,
};
use std::fs;
use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream, UdpSocket};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};

const LISTEN_HOST: &str = "127.0.0.1";
const JAVA_PORT: u16 = 25565;
const BEDROCK_PORT_ALT: u16 = 19132;
const PUBLIC_BEDROCK_PORT: u16 = 20385;
const ICON_PATH: &str = "/etc/mc-status-guard/host-icon.png";
const MC_FLAG: &str = "/etc/mc-status-guard/mc.disabled";
const TUNNEL_FLAG: &str = "/etc/mc-status-guard/tunnel.disabled";
const PLAYIT_SECRET: &str = "/root/.config/playit_gg/playit.toml";
const WEBSITE: &str = "https://invmc.in";
const DISCORD: &str = "https://invmc.in/discord";

const RAKNET_MAGIC: [u8; 16] = [
    0x00, 0xff, 0xff, 0x00, 0xfe, 0xfe, 0xfe, 0xfe,
    0xfd, 0xfd, 0xfd, 0xfd, 0x12, 0x34, 0x56, 0x78,
];
const BEDROCK_GUID: u64 = 0x494E_564D_4332_3032;
const BEDROCK_PROTO: u32 = 766;

const ANSI_GREEN: &str = "\x1b[0;32m";
const ANSI_RED: &str = "\x1b[0;31m";
const ANSI_YELLOW: &str = "\x1b[1;33m";
const ANSI_CYAN: &str = "\x1b[0;36m";
const ANSI_DIM: &str = "\x1b[2m";
const ANSI_BOLD: &str = "\x1b[1m";
const ANSI_RESET: &str = "\x1b[0m";

// ─────────────────────────── Protocol Responder ───────────────────────────

struct PingState {
    idx: u8,
    last: Instant,
}

static PING_STATE: Mutex<Option<PingState>> = Mutex::new(None);

fn next_ping_index() -> u8 {
    let mut guard = PING_STATE.lock().unwrap_or_else(|e| e.into_inner());
    let now = Instant::now();
    match guard.as_mut() {
        Some(st) => {
            if now.duration_since(st.last) > Duration::from_millis(800) {
                st.idx ^= 1;
                st.last = now;
            }
            st.idx
        }
        None => {
            *guard = Some(PingState { idx: 0, last: now });
            0
        }
    }
}

fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity((input.len() + 2) / 3 * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 63) as usize] as char);
        out.push(TABLE[((n >> 12) & 63) as usize] as char);
        out.push(if chunk.len() > 1 { TABLE[((n >> 6) & 63) as usize] as char } else { '=' });
        out.push(if chunk.len() > 2 { TABLE[(n & 63) as usize] as char } else { '=' });
    }
    out
}

fn load_favicon() -> String {
    match fs::read(ICON_PATH) {
        Ok(bytes) if !bytes.is_empty() => format!("data:image/png;base64,{}", base64_encode(&bytes)),
        _ => String::new(),
    }
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out
}

fn mc_text_px(line: &str) -> usize {
    let mut px = 0usize;
    let mut bold = false;
    let mut chars = line.chars();
    while let Some(ch) = chars.next() {
        if ch == '§' {
            if let Some(code) = chars.next() {
                let lc = code.to_ascii_lowercase();
                if lc == 'l' {
                    bold = true;
                } else if lc == 'r' || "0123456789abcdef".contains(lc) {
                    bold = false;
                }
            }
            continue;
        }
        let w = match ch {
            'i' | '.' | ',' | ':' | ';' | '!' | '|' => 2,
            'l' | '\'' | '•' => 3,
            't' | 'I' | ' ' => 4,
            'f' | 'k' | '(' | ')' | '[' | ']' | '{' | '}' | '<' | '>' | '"' | '*' => 5,
            _ => 6,
        };
        px += w;
        if bold && ch != ' ' {
            px += 1;
        }
    }
    px
}

fn center_motd_line(line: &str, target_px: usize) -> String {
    let w = mc_text_px(line);
    if w >= target_px {
        return line.to_string();
    }
    let spaces = ((target_px - w) as f64 / 2.0 / 4.0).round() as usize;
    format!("{}{}", " ".repeat(spaces), line)
}

fn get_motd_pair() -> (&'static str, &'static str) {
    if next_ping_index() % 2 == 0 {
        (
            "§b§l✦ INVMC NETWORK ✦ §8» §e§lUNDER MAINTENANCE",
            "§7Check our server status at §b§lhttps://invmc.in",
        )
    } else {
        (
            "§e§l⚡ INVMC NETWORK ⚡ §8» §6§lUNDER MAINTENANCE",
            "§7Join our Discord: §9§lhttps://invmc.in/discord",
        )
    }
}

fn build_status_json(protocol: i32, favicon: &str) -> String {
    let (raw1, raw2) = get_motd_pair();
    let motd = format!("{}\n{}", center_motd_line(raw1, 260), center_motd_line(raw2, 260));
    let fav_part = if favicon.is_empty() {
        String::new()
    } else {
        format!(",\"favicon\":\"{}\"", json_escape(favicon))
    };
    format!(
        "{{\"version\":{{\"name\":\"Under Maintenance\",\"protocol\":{}}},\"players\":{{\"max\":69,\"online\":67,\"sample\":[{{\"name\":\"§b§l━━━━━ INVMC NETWORK ━━━━━\",\"id\":\"00000000-0000-0000-0000-000000000001\"}},{{\"name\":\"§7• Status: §e§lUnder Maintenance\",\"id\":\"00000000-0000-0000-0000-000000000002\"}},{{\"name\":\"§7• Website: §b{}\",\"id\":\"00000000-0000-0000-0000-000000000003\"}},{{\"name\":\"§7• Discord: §9{}\",\"id\":\"00000000-0000-0000-0000-000000000004\"}},{{\"name\":\"§b§l━━━━━━━━━━━━━━━━━━━━━━━━━\",\"id\":\"00000000-0000-0000-0000-000000000005\"}}]}},\"description\":{{\"text\":\"{}\"}}{}}}",
        protocol, WEBSITE, DISCORD, json_escape(&motd), fav_part
    )
}

fn build_kick_json() -> String {
    format!(
        "{{\"text\":\"\",\"extra\":[{{\"text\":\"✦ INVMC NETWORK ✦\\n\",\"color\":\"aqua\",\"bold\":true}},{{\"text\":\"━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\\n\\n\",\"color\":\"dark_gray\",\"strikethrough\":true}},{{\"text\":\"SERVER CURRENTLY UNDER MAINTENANCE MODE\\n\\n\",\"color\":\"yellow\",\"bold\":true}},{{\"text\":\"We are currently updating the server.\\n\",\"color\":\"gray\"}},{{\"text\":\"Check live status & announcements below:\\n\\n\",\"color\":\"gray\"}},{{\"text\":\"Website: \",\"color\":\"gray\"}},{{\"text\":\"{}\",\"color\":\"aqua\",\"bold\":true,\"underlined\":true,\"clickEvent\":{{\"action\":\"open_url\",\"value\":\"{}\"}},\"hoverEvent\":{{\"action\":\"show_text\",\"contents\":\"Click to open status page\"}}}},{{\"text\":\"\\nDiscord: \",\"color\":\"gray\"}},{{\"text\":\"{}\",\"color\":\"blue\",\"bold\":true,\"underlined\":true,\"clickEvent\":{{\"action\":\"open_url\",\"value\":\"{}\"}},\"hoverEvent\":{{\"action\":\"show_text\",\"contents\":\"Click to join our Discord\"}}}},{{\"text\":\"\\n\\n\"}},{{\"text\":\"━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\",\"color\":\"dark_gray\",\"strikethrough\":true}}]}}",
        WEBSITE, WEBSITE, DISCORD, DISCORD
    )
}

fn build_bedrock_pong(ping_time: &[u8]) -> Vec<u8> {
    let (l1, l2) = get_motd_pair();
    let payload = format!(
        "MCPE;{};{};Under Maintenance;67;69;{};{};Survival;1;{};{};",
        l1.replace(';', ","), BEDROCK_PROTO, BEDROCK_GUID, l2.replace(';', ","), PUBLIC_BEDROCK_PORT, PUBLIC_BEDROCK_PORT
    );
    let pb = payload.as_bytes();
    let mut out = Vec::with_capacity(35 + pb.len());
    out.push(0x1c);
    out.extend_from_slice(ping_time);
    out.extend_from_slice(&BEDROCK_GUID.to_be_bytes());
    out.extend_from_slice(&RAKNET_MAGIC);
    out.extend_from_slice(&(pb.len() as u16).to_be_bytes());
    out.extend_from_slice(pb);
    out
}

fn pack_varint(val: i32, out: &mut Vec<u8>) {
    let mut u = val as u32;
    loop {
        let b = (u & 0x7f) as u8;
        u >>= 7;
        if u == 0 {
            out.push(b);
            break;
        }
        out.push(b | 0x80);
    }
}

fn pack_packet(pid: i32, payload: &[u8]) -> Vec<u8> {
    let mut inner = Vec::with_capacity(payload.len() + 5);
    pack_varint(pid, &mut inner);
    inner.extend_from_slice(payload);
    let mut pkt = Vec::with_capacity(inner.len() + 5);
    pack_varint(inner.len() as i32, &mut pkt);
    pkt.extend_from_slice(&inner);
    pkt
}

fn pack_string_packet(pid: i32, s: &str) -> Vec<u8> {
    let b = s.as_bytes();
    let mut payload = Vec::with_capacity(b.len() + 5);
    pack_varint(b.len() as i32, &mut payload);
    payload.extend_from_slice(b);
    pack_packet(pid, &payload)
}

fn read_varint_stream(stream: &mut TcpStream) -> io::Result<i32> {
    let mut num = 0i32;
    let mut buf = [0u8; 1];
    for i in 0..5 {
        stream.read_exact(&mut buf)?;
        let b = buf[0];
        num |= ((b & 0x7f) as i32) << (7 * i);
        if b & 0x80 == 0 {
            return Ok(num);
        }
    }
    Err(io::Error::new(io::ErrorKind::InvalidData, "varint too big"))
}

fn read_varint_buf(buf: &[u8], mut pos: usize) -> Option<(i32, usize)> {
    let mut num = 0i32;
    for i in 0..5 {
        let b = *buf.get(pos)?;
        pos += 1;
        num |= ((b & 0x7f) as i32) << (7 * i);
        if b & 0x80 == 0 {
            return Some((num, pos));
        }
    }
    None
}

fn read_packet(stream: &mut TcpStream) -> io::Result<(i32, Vec<u8>)> {
    let len = read_varint_stream(stream)?;
    if len <= 0 || len > 65536 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "bad length"));
    }
    let mut raw = vec![0u8; len as usize];
    stream.read_exact(&mut raw)?;
    let (pid, pos) = read_varint_buf(&raw, 0)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "bad pid"))?;
    Ok((pid, raw[pos..].to_vec()))
}

fn handle_tcp(mut conn: TcpStream, favicon: &str, kick_json: &str) {
    let _ = conn.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = conn.set_write_timeout(Some(Duration::from_secs(5)));
    let Ok((pid, data)) = read_packet(&mut conn) else { return };
    if pid != 0x00 {
        return;
    }
    let Some((proto, pos)) = read_varint_buf(&data, 0) else { return };
    let Some((slen, pos)) = read_varint_buf(&data, pos) else { return };
    let after_host = pos.saturating_add(slen.max(0) as usize).saturating_add(2);
    let Some((next_state, _)) = read_varint_buf(&data, after_host) else { return };

    if next_state == 1 {
        if let Ok((0x00, _)) = read_packet(&mut conn) {
            let resp = build_status_json(proto, favicon);
            let _ = conn.write_all(&pack_string_packet(0x00, &resp));
        }
        if let Ok((0x01, d3)) = read_packet(&mut conn) {
            if d3.len() == 8 {
                let _ = conn.write_all(&pack_packet(0x01, &d3));
            }
        }
    } else if next_state == 2 {
        let _ = read_packet(&mut conn);
        let _ = conn.write_all(&pack_string_packet(0x00, kick_json));
    }
}

fn udp_bedrock_loop(port: u16) {
    let addr = format!("{}:{}", LISTEN_HOST, port);
    let Ok(sock) = UdpSocket::bind(&addr) else {
        eprintln!("[STATUS-GUARD] UDP bind {} failed", addr);
        return;
    };
    println!("[STATUS-GUARD] Bedrock UDP listening on {}", addr);
    let mut buf = [0u8; 2048];
    loop {
        if let Ok((n, peer)) = sock.recv_from(&mut buf) {
            if n >= 25 && (buf[0] == 0x01 || buf[0] == 0x02) && buf[9..25] == RAKNET_MAGIC {
                let pong = build_bedrock_pong(&buf[1..9]);
                let _ = sock.send_to(&pong, peer);
            }
        }
    }
}

fn run_guard() {
    let favicon: &'static str = Box::leak(load_favicon().into_boxed_str());
    let kick_json: &'static str = Box::leak(build_kick_json().into_boxed_str());

    thread::spawn(|| udp_bedrock_loop(JAVA_PORT));
    thread::spawn(|| udp_bedrock_loop(BEDROCK_PORT_ALT));

    let addr = format!("{}:{}", LISTEN_HOST, JAVA_PORT);
    let listener = TcpListener::bind(&addr).expect("Failed to bind TCP 25565");
    println!("[STATUS-GUARD] Java TCP listening on {} (INVMC Rust TUI v2 · 67/69)", addr);

    for stream in listener.incoming().flatten() {
        thread::spawn(move || handle_tcp(stream, favicon, kick_json));
    }
}

// ─────────────────────────── System Helpers ───────────────────────────

fn port_listening(port: u16) -> bool {
    let Ok(addr) = format!("{}:{}", LISTEN_HOST, port).parse::<SocketAddr>() else { return false };
    TcpStream::connect_timeout(&addr, Duration::from_millis(500)).is_ok()
}

fn run_cmd_capture(program: &str, args: &[&str]) -> String {
    Command::new(program)
        .args(args)
        .stderr(Stdio::null())
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).to_string())
        .unwrap_or_default()
}

fn tmux_has(name: &str) -> bool {
    Command::new("tmux")
        .args(["has-session", "-t", name])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

#[derive(Clone, Default)]
struct ProcInfo {
    pid: u32,
    ram_mb: f64,
    cpu_pct: f64,
}

fn proc_stats(needle: &str) -> Option<ProcInfo> {
    let out = run_cmd_capture("ps", &["-eo", "pid,rss,pcpu,cmd"]);
    let mut first_pid = None;
    let mut ram_kb = 0f64;
    let mut cpu = 0f64;
    for line in out.lines().skip(1) {
        if line.contains(needle) && !line.contains("mc status") {
            let mut it = line.split_whitespace();
            let pid = it.next()?.parse::<u32>().ok()?;
            let rss = it.next()?.parse::<f64>().ok()?;
            let pcpu = it.next()?.parse::<f64>().ok()?;
            if first_pid.is_none() {
                first_pid = Some(pid);
            }
            ram_kb += rss;
            cpu += pcpu;
        }
    }
    first_pid.map(|pid| ProcInfo { pid, ram_mb: ram_kb / 1024.0, cpu_pct: cpu })
}

fn vps_ram() -> (f64, f64) {
    let cur = fs::read_to_string("/sys/fs/cgroup/memory.current")
        .ok()
        .and_then(|s| s.trim().parse::<f64>().ok())
        .unwrap_or(0.0);
    let max = fs::read_to_string("/sys/fs/cgroup/memory.max")
        .ok()
        .and_then(|s| s.trim().parse::<f64>().ok())
        .unwrap_or(0.0);
    let mut file_b = 0f64;
    let mut shmem_b = 0f64;
    if let Ok(stat) = fs::read_to_string("/sys/fs/cgroup/memory.stat") {
        for line in stat.lines() {
            let mut it = line.split_whitespace();
            match (it.next(), it.next()) {
                (Some("file"), Some(v)) => file_b = v.parse().unwrap_or(0.0),
                (Some("shmem"), Some(v)) => shmem_b = v.parse().unwrap_or(0.0),
                _ => {}
            }
        }
    }
    let used = (cur - (file_b - shmem_b).max(0.0)).max(0.0);
    (used / 1_073_741_824.0, max / 1_073_741_824.0)
}

fn run_watchdog() {
    println!("[WATCHDOG] Started (Rust TUI v2, 30s interval).");
    loop {
        if !Path::new(MC_FLAG).exists() {
            if !port_listening(JAVA_PORT) {
                println!("[WATCHDOG] Status Guard offline. Starting...");
                let _ = Command::new("tmux").args(["kill-session", "-t", "mc-guard"]).stderr(Stdio::null()).status();
                let _ = Command::new("tmux").args(["new-session", "-d", "-s", "mc-guard", "/usr/local/bin/mc guard"]).status();
            }
            if !Path::new(TUNNEL_FLAG).exists() && Path::new(PLAYIT_SECRET).exists() && !tmux_has("playit") {
                println!("[WATCHDOG] playit.gg offline. Starting...");
                let cmd = format!("/usr/local/bin/playit --secret-path {} --log-path /tmp/playit.log", PLAYIT_SECRET);
                let _ = Command::new("tmux").args(["new-session", "-d", "-s", "playit", &cmd]).status();
            }
        }
        thread::sleep(Duration::from_secs(30));
    }
}

fn start_all() -> &'static str {
    let _ = fs::create_dir_all("/etc/mc-status-guard");
    let _ = fs::remove_file(MC_FLAG);
    if !tmux_has("mc-guard") {
        let _ = Command::new("tmux").args(["new-session", "-d", "-s", "mc-guard", "/usr/local/bin/mc guard"]).status();
    }
    if !tmux_has("mc-autoheal") {
        let _ = Command::new("tmux").args(["new-session", "-d", "-s", "mc-autoheal", "/usr/local/bin/mc watchdog"]).status();
    }
    if !Path::new(TUNNEL_FLAG).exists() && Path::new(PLAYIT_SECRET).exists() && !tmux_has("playit") {
        let cmd = format!("/usr/local/bin/playit --secret-path {} --log-path /tmp/playit.log", PLAYIT_SECRET);
        let _ = Command::new("tmux").args(["new-session", "-d", "-s", "playit", &cmd]).status();
    }
    "Started MC Guard, Watchdog & playit.gg"
}

fn stop_all() -> &'static str {
    let _ = fs::create_dir_all("/etc/mc-status-guard");
    let _ = fs::write(MC_FLAG, "");
    for sess in ["mc-autoheal", "mc-guard", "playit"] {
        let _ = Command::new("tmux").args(["kill-session", "-t", sess]).stderr(Stdio::null()).status();
    }
    "Stopped MC Guard, Watchdog & playit.gg"
}

fn toggle_tunnel(enable: bool) -> &'static str {
    let _ = fs::create_dir_all("/etc/mc-status-guard");
    if enable {
        let _ = fs::remove_file(TUNNEL_FLAG);
        if Path::new(PLAYIT_SECRET).exists() && !tmux_has("playit") {
            let cmd = format!("/usr/local/bin/playit --secret-path {} --log-path /tmp/playit.log", PLAYIT_SECRET);
            let _ = Command::new("tmux").args(["new-session", "-d", "-s", "playit", &cmd]).status();
            "playit.gg tunnel resumed"
        } else {
            "playit.gg tunnel already running"
        }
    } else {
        let _ = fs::write(TUNNEL_FLAG, "");
        let _ = Command::new("tmux").args(["kill-session", "-t", "playit"]).stderr(Stdio::null()).status();
        "playit.gg tunnel paused"
    }
}

fn collect_logs() -> Vec<String> {
    let mut lines = Vec::new();
    lines.push("── mc-guard ──".to_string());
    let g = run_cmd_capture("tmux", &["capture-pane", "-pt", "mc-guard", "-S", "-10"]);
    if g.trim().is_empty() {
        lines.push("  (not running)".to_string());
    } else {
        for l in g.lines() {
            if !l.trim().is_empty() { lines.push(format!("  {l}")); }
        }
    }
    lines.push(String::new());
    lines.push("── mc-autoheal (watchdog) ──".to_string());
    let w = run_cmd_capture("tmux", &["capture-pane", "-pt", "mc-autoheal", "-S", "-10"]);
    if w.trim().is_empty() {
        lines.push("  (not running)".to_string());
    } else {
        for l in w.lines() {
            if !l.trim().is_empty() { lines.push(format!("  {l}")); }
        }
    }
    lines.push(String::new());
    lines.push("── playit.gg (last 12 lines) ──".to_string());
    if let Ok(s) = fs::read_to_string("/tmp/playit.log") {
        let all: Vec<&str> = s.lines().collect();
        let start = all.len().saturating_sub(12);
        for l in &all[start..] {
            lines.push(format!("  {l}"));
        }
    } else {
        lines.push("  (no log file yet)".to_string());
    }
    lines
}

// ─────────────────────────── CLI Subcommands ───────────────────────────

fn show_status_plain() {
    let g = proc_stats("mc guard");
    let w = proc_stats("mc watchdog");
    let pl = proc_stats("/usr/local/bin/playit --secret-path");
    let pw = proc_stats("/usr/local/bin/pwrp");
    let (used_g, max_g) = vps_ram();
    let mut tot_ram = 0.0;
    let mut tot_cpu = 0.0;

    println!();
    println!("{ANSI_CYAN}{ANSI_BOLD}┌────────────────────────────────────────────────────┐{ANSI_RESET}");
    println!("{ANSI_CYAN}{ANSI_BOLD}│     INVMC CONTROL PANEL  (MC · RUST TUI v2.0)      │{ANSI_RESET}");
    println!("{ANSI_CYAN}{ANSI_BOLD}└────────────────────────────────────────────────────┘{ANSI_RESET}");
    if let Some(p) = g {
        tot_ram += p.ram_mb; tot_cpu += p.cpu_pct;
        println!("  Status Guard  : {ANSI_GREEN}RUNNING{ANSI_RESET}    {ANSI_DIM}(PID {} · {:.1} MB · {:.1}% CPU){ANSI_RESET}", p.pid, p.ram_mb, p.cpu_pct);
    } else {
        println!("  Status Guard  : {ANSI_RED}STOPPED{ANSI_RESET}");
    }
    if port_listening(JAVA_PORT) {
        println!("  Java / Bedrock: {ANSI_GREEN}LISTENING{ANSI_RESET}  {ANSI_DIM}(TCP 25565 · UDP 19132 & 25565){ANSI_RESET}");
    } else {
        println!("  Java / Bedrock: {ANSI_RED}CLOSED{ANSI_RESET}");
    }
    if let Some(p) = w {
        tot_ram += p.ram_mb; tot_cpu += p.cpu_pct;
        println!("  Watchdog      : {ANSI_GREEN}RUNNING{ANSI_RESET}    {ANSI_DIM}(PID {} · {:.1} MB · {:.1}% CPU){ANSI_RESET}", p.pid, p.ram_mb, p.cpu_pct);
    } else {
        println!("  Watchdog      : {ANSI_RED}STOPPED{ANSI_RESET}");
    }
    if let Some(p) = pl {
        tot_ram += p.ram_mb; tot_cpu += p.cpu_pct;
        println!("  playit.gg     : {ANSI_GREEN}CONNECTED{ANSI_RESET}  {ANSI_DIM}(PID {} · {:.1} MB · {:.1}% CPU){ANSI_RESET}", p.pid, p.ram_mb, p.cpu_pct);
    } else if Path::new(TUNNEL_FLAG).exists() {
        println!("  playit.gg     : {ANSI_YELLOW}PAUSED{ANSI_RESET}");
    } else {
        println!("  playit.gg     : {ANSI_RED}STOPPED{ANSI_RESET}");
    }
    if let Some(p) = pw {
        tot_ram += p.ram_mb; tot_cpu += p.cpu_pct;
        println!("  Portwarp      : {ANSI_GREEN}RUNNING{ANSI_RESET}    {ANSI_DIM}(PID {} · {:.1} MB · {:.1}% CPU){ANSI_RESET}", p.pid, p.ram_mb, p.cpu_pct);
    } else {
        println!("  Portwarp      : {ANSI_DIM}STANDBY (autostart off){ANSI_RESET}");
    }
    println!("{ANSI_CYAN}──────────────────────────────────────────────────────{ANSI_RESET}");
    println!("  {ANSI_BOLD}MC Total{ANSI_RESET}      : {ANSI_CYAN}{tot_ram:.1} MB{ANSI_RESET} RAM  ·  {ANSI_CYAN}{tot_cpu:.1}%{ANSI_RESET} CPU");
    println!("  {ANSI_BOLD}VPS RAM{ANSI_RESET}       : {ANSI_DIM}{used_g:.1}/{max_g:.1}G{ANSI_RESET}");
    println!("{ANSI_CYAN}──────────────────────────────────────────────────────{ANSI_RESET}");
}

// ─────────────────────────── Stylish Ratatui TUI ───────────────────────────

#[derive(Default)]
struct Snapshot {
    guard: Option<ProcInfo>,
    watchdog: Option<ProcInfo>,
    playit: Option<ProcInfo>,
    portwarp: Option<ProcInfo>,
    port_ok: bool,
    autostart: bool,
    tunnel_paused: bool,
    tot_ram_mb: f64,
    tot_cpu: f64,
    vps_used_g: f64,
    vps_max_g: f64,
    logs: Vec<String>,
}

struct App {
    tab: usize,
    list_state: ListState,
    snap: Snapshot,
    ram_hist: Vec<u64>,
    cpu_hist: Vec<u64>,
    toast: String,
    toast_until: Option<Instant>,
    last_refresh: Instant,
    menu_area: Rect,
}

impl App {
    fn new() -> Self {
        let mut ls = ListState::default();
        ls.select(Some(0));
        let mut app = Self {
            tab: 0,
            list_state: ls,
            snap: Snapshot::default(),
            ram_hist: vec![0; 36],
            cpu_hist: vec![0; 36],
            toast: "Ready  ·  ↑/↓ Select  ·  Enter Run  ·  Tab Switch  ·  Mouse Enabled  ·  q Quit".to_string(),
            toast_until: None,
            last_refresh: Instant::now() - Duration::from_secs(10),
            menu_area: Rect::default(),
        };
        app.refresh();
        app
    }

    fn set_toast(&mut self, msg: impl Into<String>) {
        self.toast = msg.into();
        self.toast_until = Some(Instant::now() + Duration::from_secs(4));
    }

    fn refresh(&mut self) {
        let guard = proc_stats("mc guard");
        let watchdog = proc_stats("mc watchdog");
        let playit = proc_stats("/usr/local/bin/playit --secret-path");
        let portwarp = proc_stats("/usr/local/bin/pwrp");
        let port_ok = port_listening(JAVA_PORT);
        let autostart = !Path::new(MC_FLAG).exists();
        let tunnel_paused = Path::new(TUNNEL_FLAG).exists();
        let (vps_used_g, vps_max_g) = vps_ram();

        let mut tot_ram = 0.0;
        let mut tot_cpu = 0.0;
        for p in [&guard, &watchdog, &playit, &portwarp].into_iter().flatten() {
            tot_ram += p.ram_mb;
            tot_cpu += p.cpu_pct;
        }

        self.ram_hist.push((tot_ram * 10.0).round() as u64);
        if self.ram_hist.len() > 40 { self.ram_hist.remove(0); }
        self.cpu_hist.push((tot_cpu * 10.0).round() as u64);
        if self.cpu_hist.len() > 40 { self.cpu_hist.remove(0); }

        let logs = if self.tab == 1 { collect_logs() } else { self.snap.logs.clone() };

        self.snap = Snapshot {
            guard, watchdog, playit, portwarp, port_ok, autostart, tunnel_paused,
            tot_ram_mb: tot_ram, tot_cpu, vps_used_g, vps_max_g, logs,
        };
        self.last_refresh = Instant::now();
    }

    fn menu_labels(&self) -> Vec<(&'static str, String)> {
        vec![
            ("1", "Start All (Guard + Watchdog + playit)".to_string()),
            ("2", "Stop All (Clean Shutdown)".to_string()),
            ("3", "Restart All Services".to_string()),
            ("4", if self.snap.tunnel_paused { "Resume playit.gg Tunnel".to_string() } else { "Pause playit.gg Tunnel".to_string() }),
            ("5", "Open Live Logs Tab".to_string()),
            ("6", "Open Network & Endpoints Tab".to_string()),
            ("7", "Refresh Now".to_string()),
            ("q", "Exit Control Panel".to_string()),
        ]
    }

    fn run_action(&mut self, idx: usize) -> bool {
        match idx {
            0 => {
                let m = start_all();
                self.set_toast(format!("✓ {m}"));
                self.refresh();
            }
            1 => {
                let m = stop_all();
                self.set_toast(format!("■ {m}"));
                self.refresh();
            }
            2 => {
                stop_all();
                thread::sleep(Duration::from_millis(600));
                start_all();
                self.set_toast("↻ Restarted all services cleanly");
                self.refresh();
            }
            3 => {
                let m = toggle_tunnel(self.snap.tunnel_paused);
                self.set_toast(format!("⇄ {m}"));
                self.refresh();
            }
            4 => {
                self.tab = 1;
                self.snap.logs = collect_logs();
                self.set_toast("Showing live logs (auto-refreshes every 1s)");
            }
            5 => {
                self.tab = 2;
                self.set_toast("Showing network endpoints & specs");
            }
            6 => {
                self.refresh();
                self.set_toast("↻ Refreshed live telemetry");
            }
            7 => return true,
            _ => {}
        }
        false
    }
}

fn service_line<'a>(label: &'a str, info: &Option<ProcInfo>, connected_word: &'a str, paused: bool) -> Line<'a> {
    match info {
        Some(p) => Line::from(vec![
            Span::styled(format!("  {label:<13}"), Style::default().fg(Color::White)),
            Span::styled(format!("● {connected_word:<10}"), Style::default().fg(Color::Green).add_modifier(Modifier::BOLD)),
            Span::styled(format!("PID {:<6} {:>5.1} MB  {:>4.1}% CPU", p.pid, p.ram_mb, p.cpu_pct), Style::default().fg(Color::DarkGray)),
        ]),
        None if paused => Line::from(vec![
            Span::styled(format!("  {label:<13}"), Style::default().fg(Color::White)),
            Span::styled("● PAUSED    ", Style::default().fg(Color::Yellow).add_modifier(Modifier::BOLD)),
            Span::styled("manually disabled", Style::default().fg(Color::DarkGray)),
        ]),
        None => Line::from(vec![
            Span::styled(format!("  {label:<13}"), Style::default().fg(Color::White)),
            Span::styled("○ STOPPED   ", Style::default().fg(Color::Red).add_modifier(Modifier::BOLD)),
            Span::styled("inactive", Style::default().fg(Color::DarkGray)),
        ]),
    }
}

fn ui(f: &mut Frame, app: &mut App) {
    let area = f.area();
    let root = Layout::default()
        .direction(Direction::Vertical)
        .margin(1)
        .constraints([
            Constraint::Length(3), // Header + Tabs
            Constraint::Min(10),   // Main content
            Constraint::Length(3), // Bottom status / toast bar
        ])
        .split(area);

    // Header bar
    let header_chunks = Layout::default()
        .direction(Direction::Horizontal)
        .constraints([Constraint::Min(30), Constraint::Length(34)])
        .split(root[0]);

    let title = Paragraph::new(Line::from(vec![
        Span::styled(" ✦ ", Style::default().fg(Color::Yellow).add_modifier(Modifier::BOLD)),
        Span::styled("INVMC NETWORK", Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD)),
        Span::styled("  ·  ", Style::default().fg(Color::DarkGray)),
        Span::styled("RUST TUI v2.0", Style::default().fg(Color::LightMagenta).add_modifier(Modifier::BOLD)),
    ]))
    .block(Block::default().borders(Borders::ALL).border_type(BorderType::Rounded).border_style(Style::default().fg(Color::Cyan)));
    f.render_widget(title, header_chunks[0]);

    let tabs = Tabs::new(vec![" Dashboard ", " Logs ", " Network "])
        .select(app.tab)
        .style(Style::default().fg(Color::Gray))
        .highlight_style(Style::default().fg(Color::Black).bg(Color::Cyan).add_modifier(Modifier::BOLD))
        .block(Block::default().borders(Borders::ALL).border_type(BorderType::Rounded).border_style(Style::default().fg(Color::DarkGray)));
    f.render_widget(tabs, header_chunks[1]);

    // Body tabs
    match app.tab {
        0 => draw_dashboard(f, root[1], app),
        1 => draw_logs(f, root[1], app),
        _ => draw_network(f, root[1], app),
    }

    // Toast / footer bar
    let footer_text = if app.toast_until.map(|t| Instant::now() < t).unwrap_or(false) {
        app.toast.as_str()
    } else {
        "↑/↓ Select  ·  Enter Run  ·  1-7 Hotkeys  ·  Tab Switch  ·  Click Enabled  ·  q Quit"
    };
    let footer_color = if app.toast_until.map(|t| Instant::now() < t).unwrap_or(false) {
        Color::LightCyan
    } else {
        Color::DarkGray
    };
    let footer = Paragraph::new(Line::from(Span::styled(footer_text, Style::default().fg(footer_color))))
        .alignment(Alignment::Center)
        .block(Block::default().borders(Borders::ALL).border_type(BorderType::Rounded).border_style(Style::default().fg(Color::DarkGray)));
    f.render_widget(footer, root[2]);
}

fn draw_dashboard(f: &mut Frame, area: Rect, app: &mut App) {
    let cols = Layout::default()
        .direction(Direction::Horizontal)
        .constraints([Constraint::Percentage(60), Constraint::Percentage(40)])
        .split(area);

    // Left column: Services + Gauges + Sparklines
    let left = Layout::default()
        .direction(Direction::Vertical)
        .constraints([
            Constraint::Length(8), // Services
            Constraint::Length(6), // Gauges
            Constraint::Min(5),    // Sparklines
        ])
        .split(cols[0]);

    let s = &app.snap;
    let port_line = Line::from(vec![
        Span::styled("  Ports        ", Style::default().fg(Color::White)),
        if s.port_ok {
            Span::styled("● OPEN      ", Style::default().fg(Color::Green).add_modifier(Modifier::BOLD))
        } else {
            Span::styled("○ CLOSED    ", Style::default().fg(Color::Red).add_modifier(Modifier::BOLD))
        },
        Span::styled("TCP 25565 · UDP 19132 & 25565", Style::default().fg(Color::DarkGray)),
    ]);
    let auto_line = Line::from(vec![
        Span::styled("  Auto-Start   ", Style::default().fg(Color::White)),
        if s.autostart {
            Span::styled("● ENABLED   ", Style::default().fg(Color::Green).add_modifier(Modifier::BOLD))
        } else {
            Span::styled("○ DISABLED  ", Style::default().fg(Color::Yellow).add_modifier(Modifier::BOLD))
        },
        Span::styled("starts automatically on login", Style::default().fg(Color::DarkGray)),
    ]);
    let svc_lines = vec![
        service_line("Status Guard", &s.guard, "RUNNING", false),
        port_line,
        service_line("Watchdog", &s.watchdog, "RUNNING", false),
        service_line("playit.gg", &s.playit, "CONNECTED", s.tunnel_paused),
        service_line("Portwarp", &s.portwarp, "RUNNING", s.portwarp.is_none()),
        auto_line,
    ];
    let svc_widget = Paragraph::new(svc_lines).block(
        Block::default()
            .title(Span::styled(" Live Services ", Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD)))
            .borders(Borders::ALL)
            .border_type(BorderType::Rounded)
            .border_style(Style::default().fg(Color::Blue)),
    );
    f.render_widget(svc_widget, left[0]);

    // Resource Gauges
    let g_box = Block::default()
        .title(Span::styled(" Resource Usage ", Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD)))
        .borders(Borders::ALL)
        .border_type(BorderType::Rounded)
        .border_style(Style::default().fg(Color::Blue));
    let g_inner = g_box.inner(left[1]);
    f.render_widget(g_box, left[1]);
    let g_rows = Layout::default()
        .direction(Direction::Vertical)
        .constraints([Constraint::Length(2), Constraint::Length(2)])
        .split(g_inner);

    let vps_ratio = if s.vps_max_g > 0.0 { (s.vps_used_g / s.vps_max_g).clamp(0.0, 1.0) } else { 0.0 };
    let vps_gauge = Gauge::default()
        .gauge_style(Style::default().fg(Color::Cyan).bg(Color::Rgb(25, 35, 45)))
        .ratio(vps_ratio)
        .label(format!("VPS RAM  {:.1} / {:.1} GB  ({:.0}%)", s.vps_used_g, s.vps_max_g, vps_ratio * 100.0));
    f.render_widget(vps_gauge, g_rows[0]);

    let mc_ratio = (s.tot_ram_mb / 128.0).clamp(0.0, 1.0);
    let mc_gauge = Gauge::default()
        .gauge_style(Style::default().fg(Color::LightGreen).bg(Color::Rgb(25, 35, 45)))
        .ratio(mc_ratio)
        .label(format!("MC STACK {:.1} MB RAM  ·  {:.1}% CPU", s.tot_ram_mb, s.tot_cpu));
    f.render_widget(mc_gauge, g_rows[1]);

    // Sparkline history
    let sp_cols = Layout::default()
        .direction(Direction::Horizontal)
        .constraints([Constraint::Percentage(50), Constraint::Percentage(50)])
        .split(left[2]);

    let ram_sp = Sparkline::default()
        .block(
            Block::default()
                .title(Span::styled(" MC RAM Trend ", Style::default().fg(Color::LightGreen)))
                .borders(Borders::ALL)
                .border_type(BorderType::Rounded)
                .border_style(Style::default().fg(Color::DarkGray)),
        )
        .style(Style::default().fg(Color::LightGreen))
        .data(&app.ram_hist);
    f.render_widget(ram_sp, sp_cols[0]);

    let cpu_sp = Sparkline::default()
        .block(
            Block::default()
                .title(Span::styled(" MC CPU Trend ", Style::default().fg(Color::Yellow)))
                .borders(Borders::ALL)
                .border_type(BorderType::Rounded)
                .border_style(Style::default().fg(Color::DarkGray)),
        )
        .style(Style::default().fg(Color::Yellow))
        .data(&app.cpu_hist);
    f.render_widget(cpu_sp, sp_cols[1]);

    // Right column: Interactive Actions Menu
    let labels = app.menu_labels();
    let items: Vec<ListItem> = labels
        .iter()
        .map(|(k, text)| {
            ListItem::new(Line::from(vec![
                Span::styled(format!(" [{k}] "), Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD)),
                Span::styled(text.clone(), Style::default().fg(Color::White)),
            ]))
        })
        .collect();

    let menu = List::new(items)
        .block(
            Block::default()
                .title(Span::styled(" Quick Actions ", Style::default().fg(Color::Yellow).add_modifier(Modifier::BOLD)))
                .borders(Borders::ALL)
                .border_type(BorderType::Rounded)
                .border_style(Style::default().fg(Color::Cyan)),
        )
        .highlight_style(Style::default().bg(Color::Rgb(28, 65, 85)).fg(Color::White).add_modifier(Modifier::BOLD))
        .highlight_symbol("▸ ");
    app.menu_area = cols[1];
    f.render_stateful_widget(menu, cols[1], &mut app.list_state);
}

fn draw_logs(f: &mut Frame, area: Rect, app: &App) {
    let text: Vec<Line> = app.snap.logs.iter().map(|l| Line::from(l.as_str())).collect();
    let p = Paragraph::new(text)
        .wrap(Wrap { trim: false })
        .block(
            Block::default()
                .title(Span::styled(" Live Logs (mc-guard · watchdog · playit.gg) ", Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD)))
                .borders(Borders::ALL)
                .border_type(BorderType::Rounded)
                .border_style(Style::default().fg(Color::Blue)),
        );
    f.render_widget(p, area);
}

fn draw_network(f: &mut Frame, area: Rect, _app: &App) {
    let lines = vec![
        Line::from(Span::styled("  Active Tunnel Endpoints (playit.gg)", Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD))),
        Line::from(""),
        Line::from(vec![Span::styled("  Java / Pojav   : ", Style::default().fg(Color::White)), Span::styled("substrate-sphinx.tun.ply.gg", Style::default().fg(Color::LightGreen).add_modifier(Modifier::BOLD))]),
        Line::from(vec![Span::styled("  Bedrock RakNet : ", Style::default().fg(Color::White)), Span::styled("substrate-nixon.tun.ply.gg:20385", Style::default().fg(Color::LightGreen).add_modifier(Modifier::BOLD))]),
        Line::from(""),
        Line::from(Span::styled("  Cloudflare Domains (invmc.in)", Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD))),
        Line::from(""),
        Line::from(vec![Span::styled("  Website        : ", Style::default().fg(Color::White)), Span::styled(WEBSITE, Style::default().fg(Color::Aqua_fallback()))]),
        Line::from(vec![Span::styled("  Discord        : ", Style::default().fg(Color::White)), Span::styled(DISCORD, Style::default().fg(Color::LightBlue))]),
        Line::from(vec![Span::styled("  DNS Records    : ", Style::default().fg(Color::White)), Span::styled("play.invmc.in · mc.invmc.in · invmc.in", Style::default().fg(Color::Gray))]),
        Line::from(""),
        Line::from(Span::styled("  MOTD Mode      : ", Style::default().fg(Color::White))),
        Line::from(vec![Span::styled("    Refresh 1    : ", Style::default().fg(Color::DarkGray)), Span::styled("✦ INVMC NETWORK ✦ » UNDER MAINTENANCE", Style::default().fg(Color::Yellow))]),
        Line::from(vec![Span::styled("    Refresh 2    : ", Style::default().fg(Color::DarkGray)), Span::styled("⚡ INVMC NETWORK ⚡ » UNDER MAINTENANCE", Style::default().fg(Color::Yellow))]),
        Line::from(vec![Span::styled("    Players      : ", Style::default().fg(Color::DarkGray)), Span::styled("67 / 69  (Under Maintenance)", Style::default().fg(Color::LightGreen))]),
    ];
    let p = Paragraph::new(lines).block(
        Block::default()
            .title(Span::styled(" Network & Status Details ", Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD)))
            .borders(Borders::ALL)
            .border_type(BorderType::Rounded)
            .border_style(Style::default().fg(Color::Blue)),
    );
    f.render_widget(p, area);
}

trait AquaExt {
    #[allow(non_snake_case)]
    fn Aqua_fallback() -> Color { Color::Cyan }
}
impl AquaExt for Color {}

fn run_tui() -> io::Result<()> {
    enable_raw_mode()?;
    let mut stdout = io::stdout();
    execute!(stdout, EnterAlternateScreen, EnableMouseCapture)?;
    let backend = CrosstermBackend::new(stdout);
    let mut terminal = Terminal::new(backend)?;

    let mut app = App::new();
    let res = (|| -> io::Result<()> {
        loop {
            if app.last_refresh.elapsed() >= Duration::from_secs(1) {
                app.refresh();
            }
            terminal.draw(|f| ui(f, &mut app))?;

            if event::poll(Duration::from_millis(200))? {
                match event::read()? {
                    Event::Key(key) if key.kind == KeyEventKind::Press => match key.code {
                        KeyCode::Char('q') | KeyCode::Esc => break,
                        KeyCode::Tab => {
                            app.tab = (app.tab + 1) % 3;
                            if app.tab == 1 { app.snap.logs = collect_logs(); }
                        }
                        KeyCode::Up | KeyCode::Char('k') => {
                            let i = app.list_state.selected().unwrap_or(0);
                            let next = if i == 0 { 7 } else { i - 1 };
                            app.list_state.select(Some(next));
                        }
                        KeyCode::Down | KeyCode::Char('j') => {
                            let i = app.list_state.selected().unwrap_or(0);
                            app.list_state.select(Some((i + 1) % 8));
                        }
                        KeyCode::Enter => {
                            if app.tab == 0 {
                                let i = app.list_state.selected().unwrap_or(0);
                                if app.run_action(i) { break; }
                            }
                        }
                        KeyCode::Char('1') => { app.run_action(0); }
                        KeyCode::Char('2') => { app.run_action(1); }
                        KeyCode::Char('3') => { app.run_action(2); }
                        KeyCode::Char('4') => { app.run_action(3); }
                        KeyCode::Char('5') => { app.run_action(4); }
                        KeyCode::Char('6') => { app.run_action(5); }
                        KeyCode::Char('7') => { app.run_action(6); }
                        _ => {}
                    },
                    Event::Mouse(m) => {
                        if matches!(m.kind, MouseEventKind::Down(_)) && app.tab == 0 {
                            let ma = app.menu_area;
                            if m.column >= ma.x && m.column < ma.x + ma.width && m.row > ma.y && m.row < ma.y + ma.height - 1 {
                                let row = (m.row - ma.y - 1) as usize;
                                if row < 8 {
                                    app.list_state.select(Some(row));
                                    if app.run_action(row) { break; }
                                }
                            }
                        }
                    }
                    _ => {}
                }
            }
        }
        Ok(())
    })();

    disable_raw_mode()?;
    execute!(terminal.backend_mut(), LeaveAlternateScreen, DisableMouseCapture)?;
    terminal.show_cursor()?;
    res
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(|s| s.as_str()) {
        None => {
            if let Err(e) = run_tui() {
                eprintln!("TUI error: {e}");
                show_status_plain();
            }
        }
        Some("guard") => run_guard(),
        Some("watchdog") => run_watchdog(),
        Some("status") => show_status_plain(),
        Some("start") => { println!("{}", start_all()); thread::sleep(Duration::from_secs(1)); show_status_plain(); }
        Some("stop") => { println!("{}", stop_all()); thread::sleep(Duration::from_secs(1)); show_status_plain(); }
        Some("restart") => { stop_all(); thread::sleep(Duration::from_secs(1)); start_all(); thread::sleep(Duration::from_secs(1)); show_status_plain(); }
        Some("tunnel-start") => { println!("{}", toggle_tunnel(true)); show_status_plain(); }
        Some("tunnel-stop") => { println!("{}", toggle_tunnel(false)); show_status_plain(); }
        Some("logs") => { for l in collect_logs() { println!("{l}"); } }
        Some(_) => {
            println!("Usage: mc [status|start|stop|restart|tunnel-start|tunnel-stop|logs|guard|watchdog]");
            std::process::exit(1);
        }
    }
}

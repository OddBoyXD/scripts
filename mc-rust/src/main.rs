// Clean, compact, phone-friendly INVMC Control Panel + Java TCP / Bedrock UDP Guard + Watchdog.

use crossterm::{
    event::{self, DisableMouseCapture, EnableMouseCapture, Event, KeyCode, KeyEventKind, MouseEventKind},
    execute,
    terminal::{disable_raw_mode, enable_raw_mode, EnterAlternateScreen, LeaveAlternateScreen},
};
use ratatui::{
    backend::CrosstermBackend,
    layout::{Constraint, Direction, Layout, Rect},
    style::{Color, Modifier, Style},
    text::{Line, Span},
    widgets::{Block, BorderType, Borders, Gauge, List, ListItem, ListState, Paragraph, Wrap},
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
                if lc == 'l' { bold = true; }
                else if lc == 'r' || "0123456789abcdef".contains(lc) { bold = false; }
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
        px += w + if bold && ch != ' ' { 1 } else { 0 };
    }
    px
}

fn center_motd_line(line: &str, target_px: usize) -> String {
    let w = mc_text_px(line);
    if w >= target_px { return line.to_string(); }
    let spaces = ((target_px - w) as f64 / 2.0 / 4.0).round() as usize;
    format!("{}{}", " ".repeat(spaces), line)
}

fn get_motd_pair() -> (&'static str, &'static str) {
    if next_ping_index() % 2 == 0 {
        ("§b§l✦ INVMC NETWORK ✦ §8» §e§lUNDER MAINTENANCE", "§7Check our server status at §b§lhttps://invmc.in")
    } else {
        ("§e§l⚡ INVMC NETWORK ⚡ §8» §6§lUNDER MAINTENANCE", "§7Join our Discord: §9§lhttps://invmc.in/discord")
    }
}

fn build_status_json(protocol: i32, favicon: &str) -> String {
    let (raw1, raw2) = get_motd_pair();
    let motd = format!("{}\n{}", center_motd_line(raw1, 260), center_motd_line(raw2, 260));
    let fav_part = if favicon.is_empty() { String::new() } else { format!(",\"favicon\":\"{}\"", json_escape(favicon)) };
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
        if u == 0 { out.push(b); break; }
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
        num |= ((buf[0] & 0x7f) as i32) << (7 * i);
        if buf[0] & 0x80 == 0 { return Ok(num); }
    }
    Err(io::Error::new(io::ErrorKind::InvalidData, "varint too big"))
}

fn read_varint_buf(buf: &[u8], mut pos: usize) -> Option<(i32, usize)> {
    let mut num = 0i32;
    for i in 0..5 {
        let b = *buf.get(pos)?;
        pos += 1;
        num |= ((b & 0x7f) as i32) << (7 * i);
        if b & 0x80 == 0 { return Some((num, pos)); }
    }
    None
}

fn read_packet(stream: &mut TcpStream) -> io::Result<(i32, Vec<u8>)> {
    let len = read_varint_stream(stream)?;
    if len <= 0 || len > 65536 { return Err(io::Error::new(io::ErrorKind::InvalidData, "bad length")); }
    let mut raw = vec![0u8; len as usize];
    stream.read_exact(&mut raw)?;
    let (pid, pos) = read_varint_buf(&raw, 0).ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "bad pid"))?;
    Ok((pid, raw[pos..].to_vec()))
}

fn handle_tcp(mut conn: TcpStream, favicon: &str, kick_json: &str) {
    let _ = conn.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = conn.set_write_timeout(Some(Duration::from_secs(5)));
    let Ok((pid, data)) = read_packet(&mut conn) else { return };
    if pid != 0x00 { return; }
    let Some((proto, pos)) = read_varint_buf(&data, 0) else { return };
    let Some((slen, pos)) = read_varint_buf(&data, pos) else { return };
    let Some((next_state, _)) = read_varint_buf(&data, pos.saturating_add(slen.max(0) as usize).saturating_add(2)) else { return };
    if next_state == 1 {
        if let Ok((0x00, _)) = read_packet(&mut conn) {
            let _ = conn.write_all(&pack_string_packet(0x00, &build_status_json(proto, favicon)));
        }
        if let Ok((0x01, d3)) = read_packet(&mut conn) {
            if d3.len() == 8 { let _ = conn.write_all(&pack_packet(0x01, &d3)); }
        }
    } else if next_state == 2 {
        let _ = read_packet(&mut conn);
        let _ = conn.write_all(&pack_string_packet(0x00, kick_json));
    }
}

fn udp_bedrock_loop(port: u16) {
    let addr = format!("{}:{}", LISTEN_HOST, port);
    let Ok(sock) = UdpSocket::bind(&addr) else { eprintln!("[GUARD] UDP bind {addr} failed"); return; };
    println!("[GUARD] Bedrock UDP on {addr}");
    let mut buf = [0u8; 2048];
    loop {
        if let Ok((n, peer)) = sock.recv_from(&mut buf) {
            if n >= 25 && (buf[0] == 0x01 || buf[0] == 0x02) && buf[9..25] == RAKNET_MAGIC {
                let _ = sock.send_to(&build_bedrock_pong(&buf[1..9]), peer);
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
    println!("[GUARD] Java TCP on {addr} (INVMC · 67/69)");
    for stream in listener.incoming().flatten() {
        thread::spawn(move || handle_tcp(stream, favicon, kick_json));
    }
}

// ─────────────────────────── System Helpers ───────────────────────────

fn port_listening(port: u16) -> bool {
    let Ok(addr) = format!("{}:{}", LISTEN_HOST, port).parse::<SocketAddr>() else { return false };
    TcpStream::connect_timeout(&addr, Duration::from_millis(400)).is_ok()
}

fn run_cmd_capture(program: &str, args: &[&str]) -> String {
    Command::new(program).args(args).stderr(Stdio::null()).output()
        .map(|o| String::from_utf8_lossy(&o.stdout).to_string())
        .unwrap_or_default()
}

fn tmux_has(name: &str) -> bool {
    Command::new("tmux").args(["has-session", "-t", name])
        .stdout(Stdio::null()).stderr(Stdio::null()).status()
        .map(|s| s.success()).unwrap_or(false)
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
            if first_pid.is_none() { first_pid = Some(pid); }
            ram_kb += rss;
            cpu += pcpu;
        }
    }
    first_pid.map(|pid| ProcInfo { pid, ram_mb: ram_kb / 1024.0, cpu_pct: cpu })
}

fn vps_ram() -> (f64, f64) {
    let cur = fs::read_to_string("/sys/fs/cgroup/memory.current").ok().and_then(|s| s.trim().parse::<f64>().ok()).unwrap_or(0.0);
    let max = fs::read_to_string("/sys/fs/cgroup/memory.max").ok().and_then(|s| s.trim().parse::<f64>().ok()).unwrap_or(0.0);
    let (mut file_b, mut shmem_b) = (0f64, 0f64);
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
    ((cur - (file_b - shmem_b).max(0.0)).max(0.0) / 1_073_741_824.0, max / 1_073_741_824.0)
}

fn run_watchdog() {
    println!("[WATCHDOG] Started (30s interval).");
    loop {
        if !Path::new(MC_FLAG).exists() {
            if !port_listening(JAVA_PORT) {
                let _ = Command::new("tmux").args(["kill-session", "-t", "mc-guard"]).stderr(Stdio::null()).status();
                let _ = Command::new("tmux").args(["new-session", "-d", "-s", "mc-guard", "/usr/local/bin/mc guard"]).status();
            }
            if !Path::new(TUNNEL_FLAG).exists() && Path::new(PLAYIT_SECRET).exists() && !tmux_has("playit") {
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
    "Started all services"
}

fn stop_all() -> &'static str {
    let _ = fs::create_dir_all("/etc/mc-status-guard");
    let _ = fs::write(MC_FLAG, "");
    for sess in ["mc-autoheal", "mc-guard", "playit"] {
        let _ = Command::new("tmux").args(["kill-session", "-t", sess]).stderr(Stdio::null()).status();
    }
    "Stopped all services"
}

fn toggle_tunnel(enable: bool) -> &'static str {
    let _ = fs::create_dir_all("/etc/mc-status-guard");
    if enable {
        let _ = fs::remove_file(TUNNEL_FLAG);
        if Path::new(PLAYIT_SECRET).exists() && !tmux_has("playit") {
            let cmd = format!("/usr/local/bin/playit --secret-path {} --log-path /tmp/playit.log", PLAYIT_SECRET);
            let _ = Command::new("tmux").args(["new-session", "-d", "-s", "playit", &cmd]).status();
            "playit.gg started"
        } else {
            "playit.gg already running"
        }
    } else {
        let _ = fs::write(TUNNEL_FLAG, "");
        let _ = Command::new("tmux").args(["kill-session", "-t", "playit"]).stderr(Stdio::null()).status();
        "playit.gg paused"
    }
}

fn collect_logs() -> Vec<String> {
    let mut lines = Vec::new();
    lines.push("• mc-guard".to_string());
    for l in run_cmd_capture("tmux", &["capture-pane", "-pt", "mc-guard", "-S", "-6"]).lines() {
        if !l.trim().is_empty() { lines.push(format!("  {l}")); }
    }
    lines.push(String::new());
    lines.push("• watchdog".to_string());
    for l in run_cmd_capture("tmux", &["capture-pane", "-pt", "mc-autoheal", "-S", "-6"]).lines() {
        if !l.trim().is_empty() { lines.push(format!("  {l}")); }
    }
    lines.push(String::new());
    lines.push("• playit.gg".to_string());
    if let Ok(s) = fs::read_to_string("/tmp/playit.log") {
        let all: Vec<&str> = s.lines().collect();
        for l in &all[all.len().saturating_sub(10)..] { lines.push(format!("  {l}")); }
    } else {
        lines.push("  (no log)".to_string());
    }
    lines
}

fn show_status_plain() {
    let g = proc_stats("mc guard");
    let w = proc_stats("mc watchdog");
    let pl = proc_stats("/usr/local/bin/playit --secret-path");
    let pw = proc_stats("/usr/local/bin/pwrp");
    let (ug, mg) = vps_ram();
    let tot_ram: f64 = [&g, &w, &pl, &pw].into_iter().flatten().map(|p| p.ram_mb).sum();
    let tot_cpu: f64 = [&g, &w, &pl, &pw].into_iter().flatten().map(|p| p.cpu_pct).sum();

    println!();
    println!("{ANSI_CYAN}{ANSI_BOLD}  INVMC  ·  Minecraft Control{ANSI_RESET}");
    println!("{ANSI_DIM}  ──────────────────────────────────{ANSI_RESET}");
    match g {
        Some(p) => println!("  Guard      {ANSI_GREEN}● ON {ANSI_RESET}  {:.1} MB · {:.1}%", p.ram_mb, p.cpu_pct),
        None => println!("  Guard      {ANSI_RED}○ OFF{ANSI_RESET}"),
    }
    if port_listening(JAVA_PORT) {
        println!("  Ports      {ANSI_GREEN}● OPEN{ANSI_RESET}  25565 · 19132");
    } else {
        println!("  Ports      {ANSI_RED}○ SHUT{ANSI_RESET}");
    }
    match w {
        Some(p) => println!("  Watchdog   {ANSI_GREEN}● ON {ANSI_RESET}  {:.1} MB · {:.1}%", p.ram_mb, p.cpu_pct),
        None => println!("  Watchdog   {ANSI_RED}○ OFF{ANSI_RESET}"),
    }
    match pl {
        Some(p) => println!("  playit.gg  {ANSI_GREEN}● ON {ANSI_RESET}  {:.1} MB · {:.1}%", p.ram_mb, p.cpu_pct),
        None if Path::new(TUNNEL_FLAG).exists() => println!("  playit.gg  {ANSI_YELLOW}◐ PAUSED{ANSI_RESET}"),
        None => println!("  playit.gg  {ANSI_RED}○ OFF{ANSI_RESET}"),
    }
    if let Some(p) = pw {
        println!("  Portwarp   {ANSI_GREEN}● ON {ANSI_RESET}  {:.1} MB · {:.1}%", p.ram_mb, p.cpu_pct);
    } else {
        println!("  Portwarp   {ANSI_DIM}○ OFF   standby{ANSI_RESET}");
    }
    println!("{ANSI_DIM}  ──────────────────────────────────{ANSI_RESET}");
    println!("  Total      {ANSI_CYAN}{tot_ram:.1} MB{ANSI_RESET} · {tot_cpu:.1}%  {ANSI_DIM}(VPS {ug:.1}/{mg:.1}G){ANSI_RESET}");
    println!();
}

// ─────────────────────────── Clean Single-Card TUI ───────────────────────────

#[derive(Default)]
struct App {
    show_logs: bool,
    sel: ListState,
    guard: Option<ProcInfo>,
    watchdog: Option<ProcInfo>,
    playit: Option<ProcInfo>,
    portwarp: Option<ProcInfo>,
    port_ok: bool,
    paused: bool,
    tot_ram: f64,
    tot_cpu: f64,
    vps_used: f64,
    vps_max: f64,
    logs: Vec<String>,
    msg: String,
    menu_rect: Rect,
}

impl App {
    fn new() -> Self {
        let mut sel = ListState::default();
        sel.select(Some(0));
        let mut a = Self { sel, ..Default::default() };
        a.refresh();
        a
    }

    fn refresh(&mut self) {
        self.guard = proc_stats("mc guard");
        self.watchdog = proc_stats("mc watchdog");
        self.playit = proc_stats("/usr/local/bin/playit --secret-path");
        self.portwarp = proc_stats("/usr/local/bin/pwrp");
        self.port_ok = port_listening(JAVA_PORT);
        self.paused = Path::new(TUNNEL_FLAG).exists();
        let (u, m) = vps_ram();
        self.vps_used = u;
        self.vps_max = m;
        self.tot_ram = [&self.guard, &self.watchdog, &self.playit, &self.portwarp].into_iter().flatten().map(|p| p.ram_mb).sum();
        self.tot_cpu = [&self.guard, &self.watchdog, &self.playit, &self.portwarp].into_iter().flatten().map(|p| p.cpu_pct).sum();
        if self.show_logs { self.logs = collect_logs(); }
    }

    fn run_action(&mut self, i: usize) -> bool {
        match i {
            0 => { self.msg = start_all().to_string(); self.refresh(); }
            1 => { self.msg = stop_all().to_string(); self.refresh(); }
            2 => { stop_all(); thread::sleep(Duration::from_millis(400)); start_all(); self.msg = "Restarted all".to_string(); self.refresh(); }
            3 => { self.msg = toggle_tunnel(self.paused).to_string(); self.refresh(); }
            4 => { self.show_logs = true; self.logs = collect_logs(); self.msg.clear(); }
            5 => return true,
            _ => {}
        }
        false
    }
}

fn row_line<'a>(label: &'a str, info: &Option<ProcInfo>, paused: bool, dim_off: bool) -> Line<'a> {
    match info {
        Some(p) => Line::from(vec![
            Span::styled(format!("  {label:<11}"), Style::default().fg(Color::White)),
            Span::styled("● ON   ", Style::default().fg(Color::Green).add_modifier(Modifier::BOLD)),
            Span::styled(format!("{:>5.1} MB  {:>4.1}%", p.ram_mb, p.cpu_pct), Style::default().fg(Color::Gray)),
        ]),
        None if paused => Line::from(vec![
            Span::styled(format!("  {label:<11}"), Style::default().fg(Color::White)),
            Span::styled("◐ PAUSE", Style::default().fg(Color::Yellow).add_modifier(Modifier::BOLD)),
        ]),
        None if dim_off => Line::from(vec![
            Span::styled(format!("  {label:<11}"), Style::default().fg(Color::DarkGray)),
            Span::styled("○ OFF  ", Style::default().fg(Color::DarkGray)),
            Span::styled("standby", Style::default().fg(Color::DarkGray)),
        ]),
        None => Line::from(vec![
            Span::styled(format!("  {label:<11}"), Style::default().fg(Color::White)),
            Span::styled("○ OFF  ", Style::default().fg(Color::Red).add_modifier(Modifier::BOLD)),
        ]),
    }
}

fn ui(f: &mut Frame, app: &mut App) {
    let area = f.area();

    if app.show_logs {
        let lines: Vec<Line> = app.logs.iter().map(|s| Line::from(s.as_str())).collect();
        let p = Paragraph::new(lines)
            .wrap(Wrap { trim: false })
            .block(
                Block::default()
                    .title(Span::styled(" Logs (press Enter / q to go back) ", Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD)))
                    .borders(Borders::ALL)
                    .border_type(BorderType::Rounded)
                    .border_style(Style::default().fg(Color::DarkGray)),
            );
        f.render_widget(p, area);
        return;
    }

    // Center ONE clean compact card (max width 46, max height 21)
    let card_w = area.width.min(46);
    let card_h = area.height.min(20);
    let x = area.x + (area.width.saturating_sub(card_w)) / 2;
    let y = area.y + (area.height.saturating_sub(card_h)) / 2;
    let card_area = Rect::new(x, y, card_w, card_h);

    let outer = Block::default()
        .title(Span::styled(" ✦ INVMC ", Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD)))
        .title_bottom(Span::styled(" ↑↓ move · Enter run · 0 quit ", Style::default().fg(Color::DarkGray)))
        .borders(Borders::ALL)
        .border_type(BorderType::Rounded)
        .border_style(Style::default().fg(Color::Cyan));
    let inner = outer.inner(card_area);
    f.render_widget(outer, card_area);

    let rows = Layout::default()
        .direction(Direction::Vertical)
        .constraints([
            Constraint::Length(6), // Status lines
            Constraint::Length(1), // Spacer
            Constraint::Length(1), // Slim RAM bar
            Constraint::Length(1), // Total line
            Constraint::Length(1), // Message line
            Constraint::Min(6),    // Clean menu
        ])
        .split(inner);

    let port_line = Line::from(vec![
        Span::styled("  Ports      ", Style::default().fg(Color::White)),
        if app.port_ok {
            Span::styled("● OPEN ", Style::default().fg(Color::Green).add_modifier(Modifier::BOLD))
        } else {
            Span::styled("○ SHUT ", Style::default().fg(Color::Red).add_modifier(Modifier::BOLD))
        },
        Span::styled("25565 · 19132", Style::default().fg(Color::Gray)),
    ]);

    let status_lines = vec![
        row_line("Guard", &app.guard, false, false),
        port_line,
        row_line("Watchdog", &app.watchdog, false, false),
        row_line("playit.gg", &app.playit, app.paused, false),
        row_line("Portwarp", &app.portwarp, false, true),
    ];
    f.render_widget(Paragraph::new(status_lines), rows[0]);

    let ratio = if app.vps_max > 0.0 { (app.vps_used / app.vps_max).clamp(0.0, 1.0) } else { 0.0 };
    let ram_area = Rect::new(rows[2].x + 2, rows[2].y, rows[2].width.saturating_sub(4), 1);
    let gauge = Gauge::default()
        .gauge_style(Style::default().fg(Color::Cyan).bg(Color::Rgb(30, 38, 46)))
        .ratio(ratio)
        .label(format!("VPS {:.1}/{:.1}G", app.vps_used, app.vps_max));
    f.render_widget(gauge, ram_area);

    let total_line = Line::from(vec![
        Span::styled("  MC Total   ", Style::default().fg(Color::DarkGray)),
        Span::styled(format!("{:.1} MB", app.tot_ram), Style::default().fg(Color::LightGreen).add_modifier(Modifier::BOLD)),
        Span::styled(format!("  ·  {:.1}% CPU", app.tot_cpu), Style::default().fg(Color::Gray)),
    ]);
    f.render_widget(Paragraph::new(total_line), rows[3]);

    let msg_color = if app.msg.is_empty() { Color::DarkGray } else { Color::Yellow };
    let msg_text = if app.msg.is_empty() { "  ──────────────────────────".to_string() } else { format!("  ✓ {}", app.msg) };
    f.render_widget(Paragraph::new(Span::styled(msg_text, Style::default().fg(msg_color))), rows[4]);

    let items = vec![
        ("1", "Start All"),
        ("2", "Stop All"),
        ("3", "Restart All"),
        ("4", if app.paused { "Resume playit" } else { "Pause playit" }),
        ("5", "Logs"),
        ("0", "Exit"),
    ]
    .into_iter()
    .map(|(k, t)| {
        ListItem::new(Line::from(vec![
            Span::styled(format!("  {k}  "), Style::default().fg(Color::Cyan).add_modifier(Modifier::BOLD)),
            Span::styled(t, Style::default().fg(Color::White)),
        ]))
    })
    .collect::<Vec<_>>();

    app.menu_rect = rows[5];
    let menu = List::new(items)
        .highlight_style(Style::default().bg(Color::Rgb(28, 58, 72)).fg(Color::White).add_modifier(Modifier::BOLD))
        .highlight_symbol("▸");
    f.render_stateful_widget(menu, rows[5], &mut app.sel);
}

fn run_tui() -> io::Result<()> {
    enable_raw_mode()?;
    let mut stdout = io::stdout();
    execute!(stdout, EnterAlternateScreen, EnableMouseCapture)?;
    let backend = CrosstermBackend::new(stdout);
    let mut terminal = Terminal::new(backend)?;

    let mut app = App::new();
    let mut last_tick = Instant::now();
    let res = (|| -> io::Result<()> {
        loop {
            if last_tick.elapsed() >= Duration::from_secs(1) {
                app.refresh();
                last_tick = Instant::now();
            }
            terminal.draw(|f| ui(f, &mut app))?;
            if event::poll(Duration::from_millis(200))? {
                match event::read()? {
                    Event::Key(k) if k.kind == KeyEventKind::Press => {
                        if app.show_logs {
                            if matches!(k.code, KeyCode::Esc | KeyCode::Enter | KeyCode::Char('q') | KeyCode::Char('0')) {
                                app.show_logs = false;
                            }
                            continue;
                        }
                        match k.code {
                            KeyCode::Char('q') | KeyCode::Esc | KeyCode::Char('0') => break,
                            KeyCode::Up | KeyCode::Char('k') => {
                                let i = app.sel.selected().unwrap_or(0);
                                app.sel.select(Some(if i == 0 { 5 } else { i - 1 }));
                            }
                            KeyCode::Down | KeyCode::Char('j') => {
                                let i = app.sel.selected().unwrap_or(0);
                                app.sel.select(Some((i + 1) % 6));
                            }
                            KeyCode::Enter => {
                                if app.run_action(app.sel.selected().unwrap_or(0)) { break; }
                            }
                            KeyCode::Char('1') => { app.sel.select(Some(0)); app.run_action(0); }
                            KeyCode::Char('2') => { app.sel.select(Some(1)); app.run_action(1); }
                            KeyCode::Char('3') => { app.sel.select(Some(2)); app.run_action(2); }
                            KeyCode::Char('4') => { app.sel.select(Some(3)); app.run_action(3); }
                            KeyCode::Char('5') => { app.sel.select(Some(4)); app.run_action(4); }
                            _ => {}
                        }
                    }
                    Event::Mouse(m) if matches!(m.kind, MouseEventKind::Down(_)) => {
                        if app.show_logs {
                            app.show_logs = false;
                            continue;
                        }
                        let r = app.menu_rect;
                        if m.column >= r.x && m.column < r.x + r.width && m.row >= r.y && m.row < r.y + 6 {
                            let idx = (m.row - r.y) as usize;
                            app.sel.select(Some(idx));
                            if app.run_action(idx) { break; }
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

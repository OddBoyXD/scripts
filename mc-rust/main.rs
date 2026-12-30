// All-in-one INVMC Minecraft Status Guard (Java TCP + Bedrock UDP), Watchdog & Control Menu.
// Pure Rust stdlib (zero external crates) — compiles in seconds to a ~500 KB–1 MB binary.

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
const BEDROCK_GUID: u64 = 0x494E_564D_4332_3032; // "INVMC202"
const BEDROCK_PROTO: u32 = 766;

const GREEN: &str = "\x1b[0;32m";
const RED: &str = "\x1b[0;31m";
const YELLOW: &str = "\x1b[1;33m";
const CYAN: &str = "\x1b[0;36m";
const DIM: &str = "\x1b[2m";
const BOLD: &str = "\x1b[1m";
const RESET: &str = "\x1b[0m";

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
        protocol,
        WEBSITE,
        DISCORD,
        json_escape(&motd),
        fav_part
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
        l1.replace(';', ","),
        BEDROCK_PROTO,
        BEDROCK_GUID,
        l2.replace(';', ","),
        PUBLIC_BEDROCK_PORT,
        PUBLIC_BEDROCK_PORT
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

fn pack_varint(mut val: i32, out: &mut Vec<u8>) {
    let mut u = val as u32;
    loop {
        let b = (u & 0x7f) as u8;
        u >>= 7;
        if u == 0 {
            out.push(b);
            break;
        } else {
            out.push(b | 0x80);
        }
    }
    let _ = &mut val;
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
    let sock = match UdpSocket::bind(&addr) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("[STATUS-GUARD] UDP bind {} failed: {}", addr, e);
            return;
        }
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
    println!("[STATUS-GUARD] Java TCP listening on {} (INVMC Rust · 67/69)", addr);

    for stream in listener.incoming().flatten() {
        thread::spawn(move || handle_tcp(stream, favicon, kick_json));
    }
}

fn port_listening(port: u16) -> bool {
    let Ok(addr) = format!("{}:{}", LISTEN_HOST, port).parse::<SocketAddr>() else { return false };
    TcpStream::connect_timeout(&addr, Duration::from_secs(1)).is_ok()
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

fn proc_stats(needle: &str) -> Option<(u32, f64, f64)> {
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
    first_pid.map(|p| (p, ram_kb / 1024.0, cpu))
}

fn vps_ram_text() -> String {
    let cur = fs::read_to_string("/sys/fs/cgroup/memory.current")
        .ok()
        .and_then(|s| s.trim().parse::<f64>().ok());
    let max = fs::read_to_string("/sys/fs/cgroup/memory.max")
        .ok()
        .and_then(|s| s.trim().parse::<f64>().ok());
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
    match (cur, max) {
        (Some(c), Some(m)) if m > 0.0 => {
            let used = (c - (file_b - shmem_b).max(0.0)).max(0.0);
            let ug = used / 1_073_741_824.0;
            let mg = m / 1_073_741_824.0;
            let filled = ((used / m) * 10.0).round().clamp(0.0, 10.0) as usize;
            let bar = format!("{}{}", "█".repeat(filled), "░".repeat(10 - filled));
            format!("{:.1}/{:.1}G [{}]", ug, mg, bar)
        }
        _ => "N/A".to_string(),
    }
}

fn run_watchdog() {
    println!("[WATCHDOG] Started (Rust, 30s interval).");
    loop {
        if !Path::new(MC_FLAG).exists() {
            if !port_listening(JAVA_PORT) {
                println!("[WATCHDOG] Status Guard offline on 25565. Starting...");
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

fn show_status() {
    let g = proc_stats("mc guard");
    let w = proc_stats("mc watchdog");
    let pl = proc_stats("/usr/local/bin/playit --secret-path");
    let pw = proc_stats("/usr/local/bin/pwrp");

    let mut tot_ram = 0.0;
    let mut tot_cpu = 0.0;

    println!();
    println!("{CYAN}{BOLD}┌────────────────────────────────────────────────────┐{RESET}");
    println!("{CYAN}{BOLD}│       MINECRAFT CONTROL PANEL  (MC · RUST)         │{RESET}");
    println!("{CYAN}{BOLD}└────────────────────────────────────────────────────┘{RESET}");

    match g {
        Some((pid, r, c)) => {
            tot_ram += r;
            tot_cpu += c;
            println!("  Status Guard  : {GREEN}RUNNING{RESET}    {DIM}(PID {pid} · {r:.1} MB · {c:.1}% CPU){RESET}");
        }
        None => println!("  Status Guard  : {RED}STOPPED{RESET}"),
    }

    if port_listening(JAVA_PORT) {
        println!("  Java / Bedrock: {GREEN}LISTENING{RESET}  {DIM}(TCP 25565 · UDP 19132 & 25565){RESET}");
    } else {
        println!("  Java / Bedrock: {RED}CLOSED{RESET}");
    }

    match w {
        Some((pid, r, c)) => {
            tot_ram += r;
            tot_cpu += c;
            println!("  Watchdog      : {GREEN}RUNNING{RESET}    {DIM}(PID {pid} · {r:.1} MB · {c:.1}% CPU){RESET}");
        }
        None => println!("  Watchdog      : {RED}STOPPED{RESET}"),
    }

    match pl {
        Some((pid, r, c)) => {
            tot_ram += r;
            tot_cpu += c;
            println!("  playit.gg     : {GREEN}CONNECTED{RESET}  {DIM}(PID {pid} · {r:.1} MB · {c:.1}% CPU){RESET}");
        }
        None if Path::new(TUNNEL_FLAG).exists() => println!("  playit.gg     : {YELLOW}PAUSED{RESET}     {DIM}(disabled){RESET}"),
        None => println!("  playit.gg     : {RED}STOPPED{RESET}"),
    }

    match pw {
        Some((pid, r, c)) => {
            tot_ram += r;
            tot_cpu += c;
            println!("  Portwarp      : {GREEN}RUNNING{RESET}    {DIM}(PID {pid} · {r:.1} MB · {c:.1}% CPU){RESET}");
        }
        None => println!("  Portwarp      : {DIM}STANDBY{RESET}    {DIM}(installed · untouched){RESET}"),
    }

    if Path::new(MC_FLAG).exists() {
        println!("  Auto-Start    : {YELLOW}DISABLED{RESET}   {DIM}(stays off on login){RESET}");
    } else {
        println!("  Auto-Start    : {GREEN}ENABLED{RESET}    {DIM}(starts on login){RESET}");
    }
    println!("{CYAN}──────────────────────────────────────────────────────{RESET}");
    println!("  {BOLD}MC Total{RESET}      : {CYAN}{tot_ram:.1} MB{RESET} RAM  ·  {CYAN}{tot_cpu:.1}%{RESET} CPU");
    println!("  {BOLD}VPS RAM{RESET}       : {DIM}{}{RESET}", vps_ram_text());
    println!("{CYAN}──────────────────────────────────────────────────────{RESET}");
}

fn start_all() {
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
    thread::sleep(Duration::from_secs(1));
    println!("{GREEN}[OK] Rust MC Guard, Watchdog & playit.gg started.{RESET}");
}

fn stop_all() {
    let _ = fs::create_dir_all("/etc/mc-status-guard");
    let _ = fs::write(MC_FLAG, "");
    for sess in ["mc-autoheal", "mc-guard", "playit"] {
        let _ = Command::new("tmux").args(["kill-session", "-t", sess]).stderr(Stdio::null()).status();
    }
    thread::sleep(Duration::from_secs(1));
    println!("{YELLOW}[OK] MC Guard, Watchdog & playit.gg stopped cleanly.{RESET}");
}

fn toggle_tunnel(enable: bool) {
    let _ = fs::create_dir_all("/etc/mc-status-guard");
    if enable {
        let _ = fs::remove_file(TUNNEL_FLAG);
        if Path::new(PLAYIT_SECRET).exists() && !tmux_has("playit") {
            let cmd = format!("/usr/local/bin/playit --secret-path {} --log-path /tmp/playit.log", PLAYIT_SECRET);
            let _ = Command::new("tmux").args(["new-session", "-d", "-s", "playit", &cmd]).status();
            thread::sleep(Duration::from_secs(1));
            println!("{GREEN}[OK] playit.gg tunnel started.{RESET}");
        } else {
            println!("{GREEN}[OK] playit.gg tunnel already running.{RESET}");
        }
    } else {
        let _ = fs::write(TUNNEL_FLAG, "");
        let _ = Command::new("tmux").args(["kill-session", "-t", "playit"]).stderr(Stdio::null()).status();
        println!("{YELLOW}[OK] playit.gg tunnel paused.{RESET}");
    }
}

fn show_logs() {
    println!("\n{BOLD}--- mc-guard (last 12 lines) ---{RESET}");
    let g = run_cmd_capture("tmux", &["capture-pane", "-pt", "mc-guard", "-S", "-12"]);
    print!("{}", if g.trim().is_empty() { "(not running)\n" } else { &g });

    println!("\n{BOLD}--- mc-autoheal (last 12 lines) ---{RESET}");
    let w = run_cmd_capture("tmux", &["capture-pane", "-pt", "mc-autoheal", "-S", "-12"]);
    print!("{}", if w.trim().is_empty() { "(not running)\n" } else { &w });

    println!("\n{BOLD}--- playit.gg (last 12 lines) ---{RESET}");
    match fs::read_to_string("/tmp/playit.log") {
        Ok(s) => {
            let lines: Vec<&str> = s.lines().collect();
            let start = lines.len().saturating_sub(12);
            for l in &lines[start..] {
                println!("{}", l);
            }
        }
        Err(_) => println!("(no log file yet)"),
    }
    println!();
}

fn menu() {
    loop {
        print!("\x1b[2J\x1b[H");
        let _ = io::stdout().flush();
        show_status();
        let paused = Path::new(TUNNEL_FLAG).exists();
        println!("  1) Start All (Guard + Watchdog + playit.gg)");
        println!("  2) Stop All (Clean Shutdown)");
        println!("  3) Restart All");
        println!("  4) {} playit.gg Tunnel", if paused { "Start" } else { "Pause" });
        println!("  5) View Logs");
        println!("  6) Portwarp Status");
        println!("  7) Refresh");
        println!("  0) Exit");
        println!();
        print!("  Select [0-7]: ");
        let _ = io::stdout().flush();

        let mut input = String::new();
        if io::stdin().read_line(&mut input).is_err() {
            break;
        }
        println!();
        match input.trim() {
            "1" => start_all(),
            "2" => stop_all(),
            "3" => {
                stop_all();
                thread::sleep(Duration::from_secs(1));
                start_all();
            }
            "4" => toggle_tunnel(paused),
            "5" => show_logs(),
            "6" => {
                let out = run_cmd_capture("/usr/local/bin/pwrp", &["ps"]);
                println!("{}", out);
            }
            "7" => continue,
            "0" => {
                println!("Bye!");
                break;
            }
            _ => println!("{RED}  Invalid option.{RESET}"),
        }
        println!();
        print!("  Press Enter to continue...");
        let _ = io::stdout().flush();
        let mut _pause = String::new();
        let _ = io::stdin().read_line(&mut _pause);
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(|s| s.as_str()) {
        None => menu(),
        Some("guard") => run_guard(),
        Some("watchdog") => run_watchdog(),
        Some("status") => show_status(),
        Some("start") => { start_all(); show_status(); }
        Some("stop") => { stop_all(); show_status(); }
        Some("restart") => { stop_all(); thread::sleep(Duration::from_secs(1)); start_all(); show_status(); }
        Some("tunnel-start") => { toggle_tunnel(true); show_status(); }
        Some("tunnel-stop") => { toggle_tunnel(false); show_status(); }
        Some("logs") => show_logs(),
        Some(_) => {
            println!("Usage: mc [status|start|stop|restart|tunnel-start|tunnel-stop|logs|guard|watchdog]");
            std::process::exit(1);
        }
    }
}

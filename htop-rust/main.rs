// Fast, clean, grouped VPS process monitor replacing broken/slow htop 3.3.0 in proot.
// Pure Rust stdlib (zero external crates). Shows real VPS cgroup RAM + deduplicates duplicate commands.

use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::io::{self, Write};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const GREEN: &str = "\x1b[0;32m";
const YELLOW: &str = "\x1b[1;33m";
const CYAN: &str = "\x1b[0;36m";
const RED: &str = "\x1b[0;31m";
const DIM: &str = "\x1b[2m";
const BOLD: &str = "\x1b[1m";
const RESET: &str = "\x1b[0m";

#[derive(Clone)]
struct ProcRow {
    pid: u32,
    user: String,
    rss_kb: u64,
    cpu_pct: f64,
    comm: String,
    args: String,
}

#[derive(Clone)]
struct GroupRow {
    key: String,
    lead_pid: u32,
    count: usize,
    user: String,
    rss_kb: u64,
    cpu_pct: f64,
    label: String,
}

fn read_vps_ram() -> (f64, f64, f64) {
    let cur = fs::read_to_string("/sys/fs/cgroup/memory.current")
        .ok()
        .and_then(|s| s.trim().parse::<f64>().ok())
        .unwrap_or(0.0);
    let max = fs::read_to_string("/sys/fs/cgroup/memory.max")
        .ok()
        .and_then(|s| s.trim().parse::<f64>().ok())
        .unwrap_or(0.0);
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
    let cache = (file_b - shmem_b).max(0.0);
    let used = (cur - cache).max(0.0);
    (used / 1_073_741_824.0, max / 1_073_741_824.0, cache / 1_073_741_824.0)
}

fn read_uptime_str() -> String {
    let s = fs::read_to_string("/proc/uptime").unwrap_or_default();
    let secs = s.split_whitespace().next().and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0) as u64;
    let d = secs / 86400;
    let h = (secs % 86400) / 3600;
    let m = (secs % 3600) / 60;
    if d > 0 {
        format!("{}d {:02}h {:02}m", d, h, m)
    } else {
        format!("{}h {:02}m", h, m)
    }
}

fn make_bar(used: f64, total: f64, width: usize) -> String {
    if total <= 0.0 {
        return "░".repeat(width);
    }
    let filled = ((used / total) * width as f64).round().clamp(0.0, width as f64) as usize;
    format!("{}{}", "█".repeat(filled), "░".repeat(width - filled))
}

fn short_cmd(comm: &str, args: &str) -> String {
    let a = args.trim();
    if a.is_empty() {
        return comm.to_string();
    }
    // Collapse huge paths/proot/altare noise into readable short labels
    if comm == "proot" {
        return "proot".to_string();
    }
    if comm == "altare-sshd" || comm == "/.altare-sshd" || a.starts_with("/.altare-sshd") {
        return "altare-sshd".to_string();
    }
    if comm.starts_with("tmux") {
        return "tmux".to_string();
    }
    if comm == "opencode" {
        return "opencode".to_string();
    }
    if comm == "python3" || comm == "python" {
        for tok in a.split_whitespace().skip(1) {
            if !tok.starts_with('-') {
                let name = tok.rsplit('/').next().unwrap_or(tok);
                return format!("python3 {}", name);
            }
        }
        return "python3".to_string();
    }
    if comm == "tor" {
        return "tor".to_string();
    }
    if comm == "playit" {
        return "playit".to_string();
    }
    if comm == "sybil-retry-pro" || a.contains("sybil-retry-proxy") {
        return "sybil-retry-proxy".to_string();
    }
    if a.contains("/usr/local/bin/mc guard") {
        return "mc guard".to_string();
    }
    if a.contains("/usr/local/bin/mc watchdog") {
        return "mc watchdog".to_string();
    }
    let base = a.split_whitespace().next().unwrap_or(comm);
    base.rsplit('/').next().unwrap_or(comm).to_string()
}

fn fetch_procs() -> Vec<ProcRow> {
    let out = Command::new("ps")
        .args(["-eo", "pid,user,rss,pcpu,comm,args", "--no-headers"])
        .stderr(Stdio::null())
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).to_string())
        .unwrap_or_default();
    let my_pid = std::process::id();
    let mut rows = Vec::new();
    for line in out.lines() {
        let mut it = line.split_whitespace();
        let Some(pid_s) = it.next() else { continue };
        let Ok(pid) = pid_s.parse::<u32>() else { continue };
        if pid == my_pid {
            continue;
        }
        let Some(user) = it.next() else { continue };
        let rss_kb = it.next().and_then(|s| s.parse::<u64>().ok()).unwrap_or(0);
        let cpu_pct = it.next().and_then(|s| s.parse::<f64>().ok()).unwrap_or(0.0);
        let Some(comm) = it.next() else { continue };
        let args = it.collect::<Vec<_>>().join(" ");
        if comm == "ps" || comm == "htop" || comm == "htop-rust" {
            continue;
        }
        rows.push(ProcRow {
            pid,
            user: user.to_string(),
            rss_kb,
            cpu_pct,
            comm: comm.to_string(),
            args,
        });
    }
    rows
}

fn group_procs(rows: &[ProcRow]) -> Vec<GroupRow> {
    let mut map: BTreeMap<String, GroupRow> = BTreeMap::new();
    for r in rows {
        let key = short_cmd(&r.comm, &r.args);
        let entry = map.entry(key.clone()).or_insert_with(|| GroupRow {
            key: key.clone(),
            lead_pid: r.pid,
            count: 0,
            user: r.user.clone(),
            rss_kb: 0,
            cpu_pct: 0.0,
            label: key,
        });
        entry.count += 1;
        entry.rss_kb += r.rss_kb;
        entry.cpu_pct += r.cpu_pct;
        if r.rss_kb > 0 && r.pid < entry.lead_pid {
            entry.lead_pid = r.pid;
        }
    }
    map.into_values().collect()
}

fn render(sort_by_cpu: bool, grouped: bool) {
    let (used_g, max_g, cache_g) = read_vps_ram();
    let rows = fetch_procs();
    let total_procs = rows.len();
    let total_cpu: f64 = rows.iter().map(|r| r.cpu_pct).sum();
    let ram_bar = make_bar(used_g, max_g, 18);
    let cpu_bar = make_bar(total_cpu.min(200.0), 200.0, 18);
    let ram_pct = if max_g > 0.0 { (used_g / max_g) * 100.0 } else { 0.0 };

    let mut out = String::with_capacity(4096);
    out.push_str("\x1b[H\x1b[2J");
    out.push_str(&format!(
        "{CYAN}{BOLD}  VPS MONITOR (htop){RESET}  {DIM}·  up {}  ·  {} procs  ·  mode: {}  ·  sort: {}{RESET}\r\n",
        read_uptime_str(),
        total_procs,
        if grouped { "grouped" } else { "all" },
        if sort_by_cpu { "CPU" } else { "RAM" },
    ));
    out.push_str(&format!(
        "  {GREEN}RAM{RESET} [{CYAN}{ram_bar}{RESET}] {BOLD}{used_g:.2}/{max_g:.2}G{RESET} ({ram_pct:.0}%)  {DIM}cache {cache_g:.2}G{RESET}\r\n"
    ));
    out.push_str(&format!(
        "  {YELLOW}CPU{RESET} [{YELLOW}{cpu_bar}{RESET}] {BOLD}{total_cpu:.1}%{RESET} / 200%\r\n"
    ));
    out.push_str(&format!("{DIM}  ──────────────────────────────────────────────────────────────{RESET}\r\n"));
    out.push_str(&format!(
        "{BOLD}  {:>7}  {:>4}  {:>8}  {:>6}  {}{RESET}\r\n",
        "PID", "CNT", "RAM", "CPU%", "COMMAND"
    ));
    out.push_str(&format!("{DIM}  ──────────────────────────────────────────────────────────────{RESET}\r\n"));

    if grouped {
        let mut groups = group_procs(&rows);
        if sort_by_cpu {
            groups.sort_by(|a, b| b.cpu_pct.partial_cmp(&a.cpu_pct).unwrap_or(std::cmp::Ordering::Equal));
        } else {
            groups.sort_by(|a, b| b.rss_kb.cmp(&a.rss_kb));
        }
        for g in groups.into_iter().take(18) {
            let ram_mb = g.rss_kb as f64 / 1024.0;
            let cnt_s = if g.count > 1 { format!("x{}", g.count) } else { "1".to_string() };
            let cpu_col = if g.cpu_pct >= 20.0 { RED } else if g.cpu_pct >= 5.0 { YELLOW } else { DIM };
            let _ = (&g.user, &g.key);
            out.push_str(&format!(
                "  {:>7}  {DIM}{:>4}{RESET}  {CYAN}{:>6.1}MB{RESET}  {cpu_col}{:>5.1}%{RESET}  {}\r\n",
                g.lead_pid, cnt_s, ram_mb, g.cpu_pct, g.label
            ));
        }
    } else {
        let mut list = rows;
        if sort_by_cpu {
            list.sort_by(|a, b| b.cpu_pct.partial_cmp(&a.cpu_pct).unwrap_or(std::cmp::Ordering::Equal));
        } else {
            list.sort_by(|a, b| b.rss_kb.cmp(&a.rss_kb));
        }
        for r in list.into_iter().take(18) {
            let ram_mb = r.rss_kb as f64 / 1024.0;
            let cpu_col = if r.cpu_pct >= 20.0 { RED } else if r.cpu_pct >= 5.0 { YELLOW } else { DIM };
            let lbl = short_cmd(&r.comm, &r.args);
            out.push_str(&format!(
                "  {:>7}  {DIM}{:>4}{RESET}  {CYAN}{:>6.1}MB{RESET}  {cpu_col}{:>5.1}%{RESET}  {}\r\n",
                r.pid, "1", ram_mb, r.cpu_pct, lbl
            ));
        }
    }

    out.push_str(&format!("{DIM}  ──────────────────────────────────────────────────────────────{RESET}\r\n"));
    out.push_str(&format!(
        "  {CYAN}m{RESET} RAM  ·  {CYAN}c{RESET} CPU  ·  {CYAN}g{RESET} Group/All  ·  {CYAN}q{RESET} Quit\r\n"
    ));
    let _ = io::stdout().write_all(out.as_bytes());
    let _ = io::stdout().flush();
}

fn main() {
    let args: Vec<String> = env::args().collect();
    if args.iter().any(|a| a == "--host") {
        let rest: Vec<&str> = args.iter().skip(1).filter(|a| *a != "--host").map(|s| s.as_str()).collect();
        let _ = Command::new("/usr/bin/htop").args(rest).status();
        return;
    }
    if args.iter().any(|a| a == "--once" || a == "-1") {
        render(false, true);
        return;
    }

    // Put terminal in raw/non-blocking mode using stty (zero external crates!)
    let _ = Command::new("stty").args(["-echo", "-icanon", "min", "0", "time", "0"]).stdin(Stdio::inherit()).status();

    let mut sort_by_cpu = false;
    let mut grouped = true;
    let mut last_draw = Instant::now() - Duration::from_secs(10);
    let mut stdin_buf = [0u8; 8];

    loop {
        if last_draw.elapsed() >= Duration::from_millis(1500) {
            render(sort_by_cpu, grouped);
            last_draw = Instant::now();
        }
        if let Ok(n) = io::Read::read(&mut io::stdin(), &mut stdin_buf) {
            if n > 0 {
                match stdin_buf[0] {
                    b'q' | b'Q' | 3 => break, // q or Ctrl+C
                    b'm' | b'M' => { sort_by_cpu = false; last_draw = Instant::now() - Duration::from_secs(10); }
                    b'c' | b'C' => { sort_by_cpu = true; last_draw = Instant::now() - Duration::from_secs(10); }
                    b'g' | b'G' => { grouped = !grouped; last_draw = Instant::now() - Duration::from_secs(10); }
                    _ => {}
                }
            }
        }
        thread::sleep(Duration::from_millis(120));
    }

    let _ = Command::new("stty").args(["sane"]).stdin(Stdio::inherit()).status();
    println!();
}

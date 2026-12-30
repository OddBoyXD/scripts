// Ultra-fast Rust replacement for /usr/local/bin/sb-ram (matches Python output exactly).
use std::fs;

const BAR_LEN: usize = 10;

fn run() -> Option<String> {
    let cur: f64 = fs::read_to_string("/sys/fs/cgroup/memory.current")
        .ok()?
        .trim()
        .parse()
        .ok()?;
    let stat = fs::read_to_string("/sys/fs/cgroup/memory.stat").ok()?;
    let mut file_b: f64 = 0.0;
    let mut shmem_b: f64 = 0.0;
    for line in stat.lines() {
        let mut it = line.split_whitespace();
        match (it.next(), it.next()) {
            (Some("file"), Some(v)) => file_b = v.parse().unwrap_or(0.0),
            (Some("shmem"), Some(v)) => shmem_b = v.parse().unwrap_or(0.0),
            _ => {}
        }
    }
    let cache = (file_b - shmem_b).max(0.0);
    let used = (cur - cache).max(0.0);
    let raw_max = fs::read_to_string("/sys/fs/cgroup/memory.max").ok()?;
    let raw_max = raw_max.trim();
    let lim: f64 = if raw_max == "max" { 0.0 } else { raw_max.parse().unwrap_or(0.0) };
    let used_g = used / 1_073_741_824.0;
    if lim > 0.0 {
        let lim_g = lim / 1_073_741_824.0;
        let filled = ((used / lim) * BAR_LEN as f64).round().clamp(0.0, BAR_LEN as f64) as usize;
        let bar = format!("{}{}", "█".repeat(filled), "░".repeat(BAR_LEN - filled));
        Some(format!("RAM: {:.1}/{:.1}G [{}]", used_g, lim_g, bar))
    } else {
        Some(format!("RAM: {:.1}G", used_g))
    }
}

fn main() {
    println!("{}", run().unwrap_or_else(|| "RAM: N/A".to_string()));
}

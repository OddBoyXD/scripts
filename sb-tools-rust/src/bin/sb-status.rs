// Ultra-fast Rust replacement for /usr/local/bin/sb-status (100% identical output & caches).
use chrono::{DateTime, Duration as ChronoDuration, NaiveDate, TimeZone, Utc};
use rusqlite::{Connection, OpenFlags};
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::fs;
use std::io::{BufRead, BufReader};
use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const DB_FILE: &str = "/root/.local/share/opencode/opencode.db";
const LOG_FILE: &str = "/root/.local/share/opencode/log/opencode.log";
const MODEL_FILE: &str = "/root/.local/state/opencode/model.json";
const CONFIG_FILE: &str = "/root/.config/opencode/opencode.jsonc";
const HWM_FILE: &str = "/root/.local/state/sb-daily-ids.json";
const HMS_CACHE_FILE: &str = "/root/.local/state/hms-quota-cache.json";
const TH_CACHE_FILE: &str = "/root/.local/state/th-quota-cache.json";
const MUNITO_CACHE_FILE: &str = "/root/.local/state/munito-quota-cache.json";
const QUOTUM_CACHE_FILE: &str = "/root/.local/state/quotum-quota-cache.json";
const LIMIT: u64 = 200;
const BAR_LEN: usize = 10;

fn now_unix_f64() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn make_bar(used: f64, limit: f64) -> String {
    let denom = if limit < 1.0 { 1.0 } else { limit };
    let filled = ((used / denom) * BAR_LEN as f64)
        .round()
        .clamp(0.0, BAR_LEN as f64) as usize;
    format!("{}{}", "█".repeat(filled), "░".repeat(BAR_LEN - filled))
}

fn read_json(path: &str) -> Option<Value> {
    let s = fs::read_to_string(path).ok()?;
    serde_json::from_str(&s).ok()
}

fn write_json_atomic(path: &str, val: &Value) {
    if let Some(parent) = Path::new(path).parent() {
        let _ = fs::create_dir_all(parent);
    }
    let tmp = format!("{}.tmp", path);
    if let Ok(s) = serde_json::to_string(val) {
        if fs::write(&tmp, s).is_ok() {
            let _ = fs::rename(&tmp, path);
        }
    }
}

fn read_cache(path: &str, max_age_s: f64) -> Option<Value> {
    let cached = read_json(path)?;
    let ts = cached.get("ts")?.as_f64()?;
    if now_unix_f64() - ts < max_age_s {
        let d = cached.get("data")?;
        if d.is_object() {
            return Some(d.clone());
        }
    }
    None
}

fn read_stale_cache(path: &str) -> Option<Value> {
    let cached = read_json(path)?;
    let d = cached.get("data")?;
    if d.is_object() { Some(d.clone()) } else { None }
}

fn save_cache(path: &str, data: &Value) {
    write_json_atomic(path, &json!({"ts": now_unix_f64(), "data": data}));
}

fn get_api_key(provider: &str) -> Option<String> {
    let cfg = read_json(CONFIG_FILE)?;
    cfg.get("provider")?
        .get(provider)?
        .get("options")?
        .get("apiKey")?
        .as_str()
        .map(|s| s.to_string())
}

fn make_agent(timeout_s: u64) -> ureq::Agent {
    ureq::AgentBuilder::new()
        .timeout_connect(Duration::from_secs(timeout_s))
        .timeout_read(Duration::from_secs(timeout_s))
        .build()
}

fn parse_reset_hm(reset_str: &str, now: DateTime<Utc>, fallback: (i64, i64)) -> (i64, i64) {
    if reset_str.is_empty() {
        return fallback;
    }
    if let Ok(rdt) = DateTime::parse_from_rfc3339(reset_str) {
        let rs = (rdt.with_timezone(&Utc) - now).num_seconds().max(0);
        return (rs / 3600, (rs % 3600) / 60);
    }
    fallback
}

fn open_db_ro() -> Option<Connection> {
    if !Path::new(DB_FILE).exists() {
        return None;
    }
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let conn = Connection::open_with_flags(DB_FILE, flags).ok()?;
    let _ = conn.busy_timeout(Duration::from_secs(2));
    Some(conn)
}

fn count_log_streams(today: &str, provider: &str) -> u64 {
    let Ok(f) = fs::File::open(LOG_FILE) else { return 0 };
    let prefix = format!("timestamp={}", today);
    let target_pid = format!("providerID={} ", provider);
    let mut count = 0u64;
    let reader = BufReader::new(f);
    for line in reader.lines().flatten() {
        if line.contains(&prefix) && line.contains("message=stream ") && line.contains(&target_pid) {
            count += 1;
        }
    }
    count
}

fn main() {
    let now = Utc::now();
    let today_date: NaiveDate = now.date_naive();
    let today = today_date.format("%Y-%m-%d").to_string();
    let start_dt = Utc.from_utc_datetime(&today_date.and_hms_opt(0, 0, 0).unwrap());
    let start_ms = start_dt.timestamp_millis();
    let next_reset = start_dt + ChronoDuration::days(1);
    let rem_sec = (next_reset - now).num_seconds().max(0);
    let rem_h = rem_sec / 3600;
    let rem_m = (rem_sec % 3600) / 60;

    let mut active_pid = "sandbase".to_string();
    let mut active_mid = String::new();
    if let Some(m) = read_json(MODEL_FILE) {
        if let Some(first) = m.get("recent").and_then(|v| v.as_array()).and_then(|a| a.first()) {
            if let Some(pid) = first.get("providerID").and_then(|v| v.as_str()) {
                if matches!(
                    pid,
                    "sandbase" | "sandbase-2" | "freepi" | "hms" | "tokenharbor" | "munito" | "quotum" | "sybil" | "kitani" | "bypassed"
                ) {
                    active_pid = pid.to_string();
                    active_mid = first.get("modelID").and_then(|v| v.as_str()).unwrap_or("").to_string();
                }
            }
        }
    }

    match active_pid.as_str() {
        "freepi" => {
            println!("FreePI · Free");
            return;
        }
        "munito" => {
            let (label, lim): (&str, u64) = match active_mid.as_str() {
                "deepseek-ai/deepseek-v4.1-flash-1214" => ("M-1214", 4_000_000),
                "deepseek-ai/deepseek-v4.1-flash-1017" => ("M-1017", 2_000_000),
                _ => ("M-4M", 4_000_000),
            };
            let mut q = read_cache(MUNITO_CACHE_FILE, 60.0);
            if q.is_none() {
                if let Some(key) = get_api_key("munito") {
                    if let Ok(resp) = make_agent(8)
                        .get("https://api.munito.ai/admin/v1/usage?range=24h&group_by=model")
                        .set("Authorization", &format!("Bearer {}", key))
                        .set("User-Agent", "Mozilla/5.0")
                        .call()
                    {
                        if let Ok(raw) = resp.into_json::<Value>() {
                            let mut by_model = serde_json::Map::new();
                            if let Some(groups) = raw.get("groups").and_then(|v| v.as_array()) {
                                for g in groups {
                                    let mid = g.get("id").or_else(|| g.get("name")).and_then(|v| v.as_str()).unwrap_or("");
                                    if !mid.is_empty() {
                                        let tot = g.get("total_tokens").and_then(|v| v.as_u64()).unwrap_or(0);
                                        by_model.insert(mid.to_string(), json!(tot));
                                    }
                                }
                            }
                            let data = json!({"by_model": by_model});
                            save_cache(MUNITO_CACHE_FILE, &data);
                            q = Some(data);
                        }
                    }
                }
                if q.is_none() {
                    q = read_stale_cache(MUNITO_CACHE_FILE);
                }
            }
            if let Some(data) = q {
                let used = data.get("by_model").and_then(|m| m.get(&active_mid)).and_then(|v| v.as_u64()).unwrap_or(0);
                let used_m = used as f64 / 1_000_000.0;
                let lim_m = lim as f64 / 1_000_000.0;
                println!("{}: {:.1}/{:.0}M [{}] | Reset: {:02}h {:02}m", label, used_m, lim_m, make_bar(used as f64, lim as f64), rem_h, rem_m);
            } else {
                println!("{}: N/A | Reset: {:02}h {:02}m", label, rem_h, rem_m);
            }
            return;
        }
        "quotum" => {
            let mut q = read_cache(QUOTUM_CACHE_FILE, 60.0);
            if q.is_none() {
                if let Some(key) = get_api_key("quotum") {
                    if let Ok(resp) = make_agent(6)
                        .get("https://api.quotum.org/v1/usage")
                        .set("Authorization", &format!("Bearer {}", key))
                        .set("User-Agent", "Mozilla/5.0")
                        .call()
                    {
                        if let Ok(raw) = resp.into_json::<Value>() {
                            let fi = raw.get("balance").and_then(|b| b.get("free"));
                            let lim = fi.and_then(|f| f.get("limit")).and_then(|v| v.as_i64()).unwrap_or(4_000_000);
                            let lim = if lim == 0 { 4_000_000 } else { lim };
                            let left = fi.and_then(|f| f.get("tokens_left")).and_then(|v| v.as_i64()).unwrap_or(lim);
                            let rst = fi.and_then(|f| f.get("reset")).and_then(|v| v.as_str()).unwrap_or("");
                            let data = json!({"used": (lim - left).max(0), "limit": lim, "left": left, "reset": rst});
                            save_cache(QUOTUM_CACHE_FILE, &data);
                            q = Some(data);
                        }
                    }
                }
                if q.is_none() {
                    q = read_stale_cache(QUOTUM_CACHE_FILE);
                }
            }
            if let Some(data) = q {
                let used = data.get("used").and_then(|v| v.as_f64()).unwrap_or(0.0);
                let lim = data.get("limit").and_then(|v| v.as_f64()).unwrap_or(4_000_000.0);
                let rst = data.get("reset").and_then(|v| v.as_str()).unwrap_or("");
                let (rh, rm) = parse_reset_hm(rst, now, (rem_h, rem_m));
                println!("QTM: {:.1}/{:.0}M [{}] | Reset: {:02}h {:02}m", used / 1_000_000.0, lim / 1_000_000.0, make_bar(used, lim), rh, rm);
            } else {
                println!("QTM: N/A | Reset: {:02}h {:02}m", rem_h, rem_m);
            }
            return;
        }
        "sybil" => {
            let sybil_limit = 5_000_000.0;
            let mut used_tokens: u64 = 0;
            if let Some(conn) = open_db_ro() {
                if let Ok(mut stmt) = conn.prepare("SELECT data FROM message WHERE time_created >= ?1") {
                    if let Ok(rows) = stmt.query_map([start_ms], |row| row.get::<_, String>(0)) {
                        for raw in rows.flatten() {
                            if let Ok(d) = serde_json::from_str::<Value>(&raw) {
                                if d.get("role").and_then(|v| v.as_str()) == Some("assistant")
                                    && d.get("providerID").and_then(|v| v.as_str()) == Some("sybil")
                                {
                                    let toks = d.get("tokens");
                                    let inp = toks.and_then(|t| t.get("input")).and_then(|v| v.as_u64()).unwrap_or(0);
                                    let cr = toks.and_then(|t| t.get("cache")).and_then(|c| c.get("read")).and_then(|v| v.as_u64()).unwrap_or(0);
                                    used_tokens += inp + cr;
                                }
                            }
                        }
                    }
                }
            }
            let used_m = used_tokens as f64 / 1_000_000.0;
            println!("SYB: {:.1}/{:.0}M [{}] | Reset: {:02}h {:02}m", used_m, sybil_limit / 1_000_000.0, make_bar(used_tokens as f64, sybil_limit), rem_h, rem_m);
            return;
        }
        "bypassed" => {
            let bp_limit = 20_000_000.0;
            let mut used_tokens: u64 = 0;
            if let Some(conn) = open_db_ro() {
                if let Ok(mut stmt) = conn.prepare("SELECT data FROM message WHERE time_created >= ?1") {
                    if let Ok(rows) = stmt.query_map([start_ms], |row| row.get::<_, String>(0)) {
                        for raw in rows.flatten() {
                            if let Ok(d) = serde_json::from_str::<Value>(&raw) {
                                if d.get("role").and_then(|v| v.as_str()) == Some("assistant")
                                    && d.get("providerID").and_then(|v| v.as_str()) == Some("bypassed")
                                {
                                    let toks = d.get("tokens");
                                    let inp = toks.and_then(|t| t.get("input")).and_then(|v| v.as_u64()).unwrap_or(0);
                                    let cr = toks.and_then(|t| t.get("cache")).and_then(|c| c.get("read")).and_then(|v| v.as_u64()).unwrap_or(0);
                                    used_tokens += inp + cr;
                                }
                            }
                        }
                    }
                }
            }
            let used_m = used_tokens as f64 / 1_000_000.0;
            println!("BYP: {:.1}/{:.0}M [{}] | Reset: {:02}h {:02}m", used_m, bp_limit / 1_000_000.0, make_bar(used_tokens as f64, bp_limit), rem_h, rem_m);
            return;
        }
        "kitani" => {
            let kit_limit: u64 = 200;
            let mut db_count: u64 = 0;
            if let Some(conn) = open_db_ro() {
                if let Ok(mut stmt) = conn.prepare("SELECT data FROM message WHERE time_created >= ?1") {
                    if let Ok(rows) = stmt.query_map([start_ms], |row| row.get::<_, String>(0)) {
                        for raw in rows.flatten() {
                            if let Ok(d) = serde_json::from_str::<Value>(&raw) {
                                if d.get("role").and_then(|v| v.as_str()) == Some("assistant")
                                    && d.get("providerID").and_then(|v| v.as_str()) == Some("kitani")
                                    && d.get("error").is_none()
                                {
                                    db_count += 1;
                                }
                            }
                        }
                    }
                }
            }
            let log_count = count_log_streams(&today, "kitani");
            let count = db_count.max(log_count);
            println!("KIT: {}/{} [{}] | Reset: {:02}h {:02}m", count, kit_limit, make_bar(count.min(kit_limit) as f64, kit_limit as f64), rem_h, rem_m);
            return;
        }
        "tokenharbor" => {
            let mut q = read_cache(TH_CACHE_FILE, 60.0);
            if q.is_none() {
                if let Some(key) = get_api_key("tokenharbor") {
                    if let Ok(resp) = make_agent(5)
                        .get("https://tokenharbor.ai/api/cli/free-tier")
                        .set("Authorization", &format!("Bearer {}", key))
                        .set("User-Agent", "Mozilla/5.0")
                        .call()
                    {
                        if let Ok(raw) = resp.into_json::<Value>() {
                            save_cache(TH_CACHE_FILE, &raw);
                            q = Some(raw);
                        }
                    }
                }
                if q.is_none() {
                    q = read_stale_cache(TH_CACHE_FILE);
                }
            }
            if let Some(data) = q {
                let pct = data.get("used_pct").and_then(|v| v.as_f64()).unwrap_or(0.0).round().clamp(0.0, 100.0) as u64;
                let reqs = data.get("req_used").and_then(|v| v.as_u64()).unwrap_or(0);
                let mut rst_str = format!("{:02}h {:02}m", rem_h, rem_m);
                if let Some(rs_s) = data.get("reset_at").and_then(|v| v.as_str()) {
                    if let Ok(rdt) = DateTime::parse_from_rfc3339(rs_s) {
                        let rs = (rdt.with_timezone(&Utc) - now).num_seconds().max(0);
                        let days = rs / 86400;
                        let hrs = (rs % 86400) / 3600;
                        let mins = (rs % 3600) / 60;
                        rst_str = if days > 0 { format!("{}d {:02}h", days, hrs) } else { format!("{:02}h {:02}m", hrs, mins) };
                    }
                }
                println!("TH: {}% ({}r) [{}] | Reset: {}", pct, reqs, make_bar(pct as f64, 100.0), rst_str);
            } else {
                println!("TH: N/A | Reset: {:02}h {:02}m", rem_h, rem_m);
            }
            return;
        }
        "hms" => {
            let mut q = read_cache(HMS_CACHE_FILE, 60.0);
            if q.is_none() {
                if let Some(key) = get_api_key("hms") {
                    if let Ok(resp) = make_agent(5)
                        .get("https://hmsai.com/v1/models")
                        .set("Authorization", &format!("Bearer {}", key))
                        .set("User-Agent", "Mozilla/5.0")
                        .call()
                    {
                        let used: i64 = resp.header("x-quota-used").and_then(|s| s.parse().ok()).unwrap_or(0);
                        let lim: i64 = resp.header("x-quota-limit").and_then(|s| s.parse().ok()).unwrap_or(10_000_000);
                        let rem: i64 = resp.header("x-quota-remaining").and_then(|s| s.parse().ok()).unwrap_or((lim - used).max(0));
                        let rst = resp.header("x-quota-reset").unwrap_or("").to_string();
                        let data = json!({"used": used, "limit": lim, "remaining": rem, "reset": rst});
                        save_cache(HMS_CACHE_FILE, &data);
                        q = Some(data);
                    }
                }
                if q.is_none() {
                    q = read_stale_cache(HMS_CACHE_FILE);
                }
            }
            if let Some(data) = q {
                let used = data.get("used").and_then(|v| v.as_f64()).unwrap_or(0.0);
                let lim = data.get("limit").and_then(|v| v.as_f64()).unwrap_or(10_000_000.0);
                let rst = data.get("reset").and_then(|v| v.as_str()).unwrap_or("");
                let (rh, rm) = parse_reset_hm(rst, now, (rem_h, rem_m));
                println!("HMS: {:.1}/{:.0}M [{}] | Reset: {:02}h {:02}m", used / 1_000_000.0, lim / 1_000_000.0, make_bar(used, lim), rh, rm);
            } else {
                println!("HMS: N/A | Reset: {:02}h {:02}m", rem_h, rem_m);
            }
            return;
        }
        _ => {}
    }

    // sandbase / sandbase-2
    let mut sb1: BTreeSet<String> = BTreeSet::new();
    let mut sb2: BTreeSet<String> = BTreeSet::new();
    let mut changed = false;

    if let Some(saved) = read_json(HWM_FILE) {
        if saved.get("date").and_then(|v| v.as_str()) == Some(&today) {
            if let Some(arr) = saved.get("sandbase").and_then(|v| v.as_array()) {
                for v in arr { if let Some(s) = v.as_str() { sb1.insert(s.to_string()); } }
            }
            if let Some(arr) = saved.get("sandbase-2").and_then(|v| v.as_array()) {
                for v in arr { if let Some(s) = v.as_str() { sb2.insert(s.to_string()); } }
            }
        } else {
            changed = true;
        }
    } else {
        changed = true;
    }

    if let Some(conn) = open_db_ro() {
        if let Ok(mut stmt) = conn.prepare("SELECT id, data FROM message WHERE time_created >= ?1") {
            if let Ok(rows) = stmt.query_map([start_ms], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))) {
                for (mid, raw) in rows.flatten() {
                    if let Ok(d) = serde_json::from_str::<Value>(&raw) {
                        if d.get("role").and_then(|v| v.as_str()) != Some("assistant") {
                            continue;
                        }
                        let pid = d.get("providerID").and_then(|v| v.as_str()).unwrap_or("");
                        let target = match pid {
                            "sandbase" => &mut sb1,
                            "sandbase-2" => &mut sb2,
                            _ => continue,
                        };
                        if d.get("error").is_some() {
                            if target.remove(&mid) {
                                changed = true;
                            }
                        } else if target.insert(mid) {
                            changed = true;
                        }
                    }
                }
            }
        }
    }

    if changed {
        write_json_atomic(
            HWM_FILE,
            &json!({
                "date": today,
                "sandbase": sb1.iter().cloned().collect::<Vec<_>>(),
                "sandbase-2": sb2.iter().cloned().collect::<Vec<_>>(),
            }),
        );
    }

    let log_count = count_log_streams(&today, &active_pid);
    let db_len = if active_pid == "sandbase-2" { sb2.len() as u64 } else { sb1.len() as u64 };
    let count = db_len.max(log_count);
    let label = if active_pid == "sandbase-2" { "SB2" } else { "SB1" };
    println!("{}: {}/{} [{}] | Reset: {:02}h {:02}m", label, count, LIMIT, make_bar(count.min(LIMIT) as f64, LIMIT as f64), rem_h, rem_m);
}

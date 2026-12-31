// Upgraded Rust OpenAI-compatible retry proxy for Sybil Hub (rustls + ureq).
// Features: fixed 5s retry, FRESH TCP/TLS connection reset every 4 consecutive 429s,
// live retry/streak stats (/health, /stats), SSE streaming, first-token hang guard,
// cancel-on-disconnect, daily-limit passthrough, and auto log rotation.

use std::env;
use std::fs::{self, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const HOST: &str = "127.0.0.1";
const UPSTREAM_HOST: &str = "api.hub.sybil.com";
const PID_FILE: &str = "/tmp/sybil-retry-proxy.pid";
const LOG_FILE: &str = "/tmp/sybil-retry-proxy.log";
const MAX_LOG_BYTES: u64 = 2 * 1024 * 1024; // 2 MB cap
const RESET_EVERY_429: u64 = 4;

struct Stats {
    started: Instant,
    total_requests: AtomicU64,
    ok_requests: AtomicU64,
    retries_429: AtomicU64,
    retries_5xx: AtomicU64,
    fresh_resets: AtomicU64,
    current_streak: AtomicU64,
    daily_limit_hits: AtomicU64,
    client_disconnects: AtomicU64,
    active_requests: AtomicU64,
    retrying_now: AtomicU64,
}

impl Stats {
    fn new() -> Self {
        Self {
            started: Instant::now(),
            total_requests: AtomicU64::new(0),
            ok_requests: AtomicU64::new(0),
            retries_429: AtomicU64::new(0),
            retries_5xx: AtomicU64::new(0),
            fresh_resets: AtomicU64::new(0),
            current_streak: AtomicU64::new(0),
            daily_limit_hits: AtomicU64::new(0),
            client_disconnects: AtomicU64::new(0),
            active_requests: AtomicU64::new(0),
            retrying_now: AtomicU64::new(0),
        }
    }

    fn json(&self) -> String {
        format!(
            "{{\"status\":\"ok\",\"uptime_s\":{},\"total_requests\":{},\"ok_requests\":{},\"retries_429\":{},\"retries_5xx\":{},\"fresh_resets\":{},\"current_streak\":{},\"retrying_now\":{},\"daily_limit_hits\":{},\"client_disconnects\":{},\"active_requests\":{}}}",
            self.started.elapsed().as_secs(),
            self.total_requests.load(Ordering::Relaxed),
            self.ok_requests.load(Ordering::Relaxed),
            self.retries_429.load(Ordering::Relaxed),
            self.retries_5xx.load(Ordering::Relaxed),
            self.fresh_resets.load(Ordering::Relaxed),
            self.current_streak.load(Ordering::Relaxed),
            self.retrying_now.load(Ordering::Relaxed),
            self.daily_limit_hits.load(Ordering::Relaxed),
            self.client_disconnects.load(Ordering::Relaxed),
            self.active_requests.load(Ordering::Relaxed),
        )
    }
}

struct ActiveGuard<'a>(&'a Stats);
impl<'a> Drop for ActiveGuard<'a> {
    fn drop(&mut self) {
        self.0.active_requests.fetch_sub(1, Ordering::Relaxed);
    }
}

fn rotate_log_if_needed() {
    if let Ok(meta) = fs::metadata(LOG_FILE) {
        if meta.len() > MAX_LOG_BYTES {
            let _ = fs::rename(LOG_FILE, format!("{}.old", LOG_FILE));
            if let Ok(mut f) = OpenOptions::new().create(true).write(true).truncate(true).open(LOG_FILE) {
                let _ = writeln!(f, "[log rotated >2MB]");
            }
        }
    }
}

fn log(msg: &str) {
    rotate_log_if_needed();
    let secs = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let day_s = secs % 86400;
    eprintln!("[{:02}:{:02}:{:02}] {}", day_s / 3600, (day_s % 3600) / 60, day_s % 60, msg);
}

fn build_fresh_agent() -> ureq::Agent {
    ureq::AgentBuilder::new()
        .timeout_connect(Duration::from_secs(15))
        .timeout_read(Duration::from_secs(180))
        .timeout_write(Duration::from_secs(60))
        .redirects(0)
        .build()
}

fn is_hop_by_hop(name: &str) -> bool {
    matches!(
        name.to_ascii_lowercase().as_str(),
        "connection" | "keep-alive" | "proxy-authenticate" | "proxy-authorization"
            | "te" | "trailers" | "transfer-encoding" | "upgrade" | "host"
            | "content-length" | "accept-encoding"
    )
}

fn client_disconnected(stream: &TcpStream) -> bool {
    if stream.set_nonblocking(true).is_err() {
        return false;
    }
    let mut b = [0u8; 1];
    let gone = matches!(stream.peek(&mut b), Ok(0));
    let _ = stream.set_nonblocking(false);
    gone
}

fn sleep_check_disconnect(stream: &TcpStream, delay: Duration) -> bool {
    let step = Duration::from_millis(500);
    let mut elapsed = Duration::ZERO;
    while elapsed < delay {
        if client_disconnected(stream) {
            return true;
        }
        let chunk = step.min(delay - elapsed);
        thread::sleep(chunk);
        elapsed += chunk;
    }
    client_disconnected(stream)
}

fn send_json(stream: &mut TcpStream, status: u16, reason: &str, body: &str) {
    let bytes = body.as_bytes();
    let head = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        status, reason, bytes.len()
    );
    let _ = stream.write_all(head.as_bytes());
    let _ = stream.write_all(bytes);
    let _ = stream.flush();
}

fn read_chunked_body<R: BufRead>(reader: &mut R) -> io::Result<Vec<u8>> {
    let mut out = Vec::new();
    let mut line = String::new();
    loop {
        line.clear();
        if reader.read_line(&mut line)? == 0 { break; }
        let size_str = line.trim().split(';').next().unwrap_or("0");
        let size = usize::from_str_radix(size_str, 16)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "bad chunk size"))?;
        if size == 0 {
            line.clear();
            let _ = reader.read_line(&mut line);
            break;
        }
        let start = out.len();
        out.resize(start + size, 0);
        reader.read_exact(&mut out[start..start + size])?;
        let mut crlf = [0u8; 2];
        reader.read_exact(&mut crlf)?;
    }
    Ok(out)
}

fn read_http_request(stream: &TcpStream) -> io::Result<(String, String, Vec<(String, String)>, Vec<u8>)> {
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut req_line = String::new();
    if reader.read_line(&mut req_line)? == 0 {
        return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "empty request"));
    }
    let mut parts = req_line.trim_end().split_whitespace();
    let method = parts.next().unwrap_or("GET").to_string();
    let path = parts.next().unwrap_or("/").to_string();

    let mut headers = Vec::new();
    let mut content_len: usize = 0;
    let mut is_chunked = false;
    loop {
        let mut line = String::new();
        let n = reader.read_line(&mut line)?;
        if n == 0 || line == "\r\n" || line == "\n" { break; }
        if let Some((k, v)) = line.trim_end_matches(&['\r', '\n'][..]).split_once(':') {
            let key = k.trim().to_string();
            let val = v.trim().to_string();
            if key.eq_ignore_ascii_case("content-length") {
                content_len = val.parse().unwrap_or(0);
            } else if key.eq_ignore_ascii_case("transfer-encoding") && val.to_ascii_lowercase().contains("chunked") {
                is_chunked = true;
            }
            headers.push((key, val));
        }
    }

    let body = if is_chunked {
        read_chunked_body(&mut reader)?
    } else if content_len > 0 {
        let mut buf = vec![0u8; content_len];
        reader.read_exact(&mut buf)?;
        buf
    } else {
        Vec::new()
    };

    Ok((method, path, headers, body))
}

fn status_reason(code: u16) -> &'static str {
    match code {
        200 => "OK", 201 => "Created", 204 => "No Content",
        400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden", 404 => "Not Found",
        429 => "Too Many Requests", 500 => "Internal Server Error",
        502 => "Bad Gateway", 503 => "Service Unavailable", 504 => "Gateway Timeout",
        _ => "Status",
    }
}

fn handle_client(mut stream: TcpStream, stats: Arc<Stats>, retry_delay: Duration, max_retries: u32) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(30)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(180)));

    let Ok((method, path, headers, body)) = read_http_request(&stream) else { return; };

    if path == "/health" || path == "/v1/health" {
        send_json(&mut stream, 200, "OK", "{\"status\":\"ok\"}");
        return;
    }
    if path == "/stats" || path == "/v1/stats" {
        send_json(&mut stream, 200, "OK", &stats.json());
        return;
    }

    stats.total_requests.fetch_add(1, Ordering::Relaxed);
    stats.active_requests.fetch_add(1, Ordering::Relaxed);
    let _guard = ActiveGuard(&stats);

    let url = format!("https://{}{}", UPSTREAM_HOST, path);
    let mut agent = build_fresh_agent();
    let mut attempt: u32 = 0;
    let mut streak_429: u64 = 0;
    let mut cycle: u64 = 1;
    let mut marked_retrying = false;

    macro_rules! clear_retrying {
        () => {
            if marked_retrying {
                stats.retrying_now.fetch_sub(1, Ordering::Relaxed);
                marked_retrying = false;
            }
            stats.current_streak.store(0, Ordering::Relaxed);
        };
    }

    loop {
        attempt += 1;
        if client_disconnected(&stream) {
            clear_retrying!();
            stats.client_disconnects.fetch_add(1, Ordering::Relaxed);
            log(&format!("{} {} client disconnected before attempt {}", method, path, attempt));
            return;
        }

        let mut req = agent.request(&method, &url);
        for (k, v) in &headers {
            if !is_hop_by_hop(k) {
                req = req.set(k, v);
            }
        }
        req = req.set("Accept-Encoding", "identity");
        req = req.set("Connection", "close");

        let result = if body.is_empty() && matches!(method.as_str(), "GET" | "HEAD" | "DELETE" | "OPTIONS") {
            req.call()
        } else {
            req.send_bytes(&body)
        };

        let resp = match result {
            Ok(r) => r,
            Err(ureq::Error::Status(_code, r)) => r,
            Err(e) => {
                if attempt >= max_retries {
                    clear_retrying!();
                    let msg = format!("{{\"error\":{{\"message\":\"sybil-retry-proxy failed: {}\"}}}}", e.to_string().replace('"', "'"));
                    send_json(&mut stream, 502, "Bad Gateway", &msg);
                    return;
                }
                if !marked_retrying {
                    stats.retrying_now.fetch_add(1, Ordering::Relaxed);
                    marked_retrying = true;
                }
                log(&format!("{} {} error ({}) attempt {}/{}, fresh reset & retry in {}s", method, path, e, attempt, max_retries, retry_delay.as_secs()));
                agent = build_fresh_agent();
                if sleep_check_disconnect(&stream, retry_delay) {
                    clear_retrying!();
                    stats.client_disconnects.fetch_add(1, Ordering::Relaxed);
                    return;
                }
                continue;
            }
        };

        let status = resp.status();

        if matches!(status, 429 | 502 | 503 | 504) && attempt < max_retries {
            let err_body = resp.into_string().unwrap_or_default();
            if err_body.contains("free_tier_daily_tokens") {
                clear_retrying!();
                stats.daily_limit_hits.fetch_add(1, Ordering::Relaxed);
                log(&format!("{} {} -> HTTP {} daily limit (no retry)", method, path, status));
                send_json(&mut stream, status, status_reason(status), &err_body);
                return;
            }
            if !marked_retrying {
                stats.retrying_now.fetch_add(1, Ordering::Relaxed);
                marked_retrying = true;
            }
            if status == 429 {
                stats.retries_429.fetch_add(1, Ordering::Relaxed);
                streak_429 += 1;
                stats.current_streak.store(streak_429, Ordering::Relaxed);
            } else {
                stats.retries_5xx.fetch_add(1, Ordering::Relaxed);
            }

            // Fresh TLS/TCP reset every 4 consecutive 429s (auto Esc + resend!)
            if status == 429 && streak_429 % RESET_EVERY_429 == 0 {
                cycle += 1;
                stats.fresh_resets.fetch_add(1, Ordering::Relaxed);
                agent = build_fresh_agent();
                log(&format!(
                    "{} {} -> HTTP 429 x{} (attempt {}/{}), FRESH CONNECTION RESET -> cycle #{}",
                    method, path, streak_429, attempt, max_retries, cycle
                ));
            } else {
                let short: String = err_body.replace('\n', " ").chars().take(120).collect();
                log(&format!(
                    "{} {} -> HTTP {} (cycle #{} · retry #{}/{}, {}s) | {}",
                    method, path, status, cycle, streak_429, max_retries, retry_delay.as_secs(), short
                ));
            }

            if sleep_check_disconnect(&stream, retry_delay) {
                clear_retrying!();
                stats.client_disconnects.fetch_add(1, Ordering::Relaxed);
                log(&format!("{} {} client disconnected while retrying", method, path));
                return;
            }
            continue;
        }

        // Read first chunk BEFORE sending headers so a stalled 200 triggers clean retry
        let mut reader = resp.into_reader();
        let mut first_buf = [0u8; 4096];
        let first_n = match reader.read(&mut first_buf) {
            Ok(n) => n,
            Err(e) if attempt < max_retries => {
                agent = build_fresh_agent();
                log(&format!("{} {} stalled before first byte ({}), retrying in {}s", method, path, e, retry_delay.as_secs()));
                if sleep_check_disconnect(&stream, retry_delay) {
                    clear_retrying!();
                    stats.client_disconnects.fetch_add(1, Ordering::Relaxed);
                    return;
                }
                continue;
            }
            Err(_) => {
                clear_retrying!();
                send_json(&mut stream, 502, "Bad Gateway", "{\"error\":{\"message\":\"upstream stalled before first byte\"}}");
                return;
            }
        };

        clear_retrying!();

        let head = format!(
            "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nConnection: close\r\n\r\n",
            status,
            status_reason(status),
            if path.contains("chat/completions") { "text/event-stream" } else { "application/json" }
        );
        if stream.write_all(head.as_bytes()).is_err() {
            stats.client_disconnects.fetch_add(1, Ordering::Relaxed);
            return;
        }
        if first_n > 0 && (stream.write_all(&first_buf[..first_n]).is_err() || stream.flush().is_err()) {
            stats.client_disconnects.fetch_add(1, Ordering::Relaxed);
            return;
        }

        let mut buf = [0u8; 4096];
        loop {
            match reader.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    if stream.write_all(&buf[..n]).is_err() || stream.flush().is_err() {
                        stats.client_disconnects.fetch_add(1, Ordering::Relaxed);
                        log(&format!("{} {} client disconnected mid-stream", method, path));
                        return;
                    }
                }
                Err(ref e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => {
                    log(&format!("{} {} stream read error: {}", method, path, e));
                    break;
                }
            }
        }

        if status < 400 {
            stats.ok_requests.fetch_add(1, Ordering::Relaxed);
        }
        if attempt > 1 {
            log(&format!("{} {} -> HTTP {} succeeded on attempt {} (cycle #{})!", method, path, status, attempt, cycle));
        }
        return;
    }
}

fn main() {
    let port: u16 = env::var("SYBIL_PROXY_PORT").ok().and_then(|s| s.parse().ok()).unwrap_or(8787);
    let retry_secs: f64 = env::var("SYBIL_RETRY_DELAY").ok().and_then(|s| s.parse().ok()).unwrap_or(5.0);
    let max_retries: u32 = env::var("SYBIL_MAX_RETRIES").ok().and_then(|s| s.parse().ok()).unwrap_or(360);
    let retry_delay = Duration::from_secs_f64(retry_secs.max(0.5));

    let _ = fs::write(PID_FILE, std::process::id().to_string());
    let stats = Arc::new(Stats::new());

    let addr = format!("{}:{}", HOST, port);
    let listener = TcpListener::bind(&addr).expect("Failed to bind sybil-retry-proxy port");
    log(&format!(
        "sybil-retry-proxy v2 (Rust) listening on http://{} -> https://{} (retry={}s, fresh-reset=every {}x429, max={})",
        addr, UPSTREAM_HOST, retry_secs, RESET_EVERY_429, max_retries
    ));

    for stream in listener.incoming().flatten() {
        let st = Arc::clone(&stats);
        thread::spawn(move || handle_client(stream, st, retry_delay, max_retries));
    }
}

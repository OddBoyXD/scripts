// Lightweight OpenAI-compatible retry proxy for Sybil Hub (Rust + rustls).
// Features: fixed 5s retry on 429/502/503/504, SSE streaming, cancel-on-disconnect,
// daily-limit passthrough, and /health + /stats endpoints.

use std::env;
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const HOST: &str = "127.0.0.1";
const UPSTREAM_HOST: &str = "api.hub.sybil.com";
const PID_FILE: &str = "/tmp/sybil-retry-proxy.pid";

struct Stats {
    started: Instant,
    total_requests: AtomicU64,
    ok_requests: AtomicU64,
    retries_429: AtomicU64,
    retries_5xx: AtomicU64,
    daily_limit_hits: AtomicU64,
    client_disconnects: AtomicU64,
    active_requests: AtomicU64,
}

impl Stats {
    fn new() -> Self {
        Self {
            started: Instant::now(),
            total_requests: AtomicU64::new(0),
            ok_requests: AtomicU64::new(0),
            retries_429: AtomicU64::new(0),
            retries_5xx: AtomicU64::new(0),
            daily_limit_hits: AtomicU64::new(0),
            client_disconnects: AtomicU64::new(0),
            active_requests: AtomicU64::new(0),
        }
    }

    fn json(&self) -> String {
        format!(
            "{{\"status\":\"ok\",\"uptime_s\":{},\"total_requests\":{},\"ok_requests\":{},\"retries_429\":{},\"retries_5xx\":{},\"daily_limit_hits\":{},\"client_disconnects\":{},\"active_requests\":{}}}",
            self.started.elapsed().as_secs(),
            self.total_requests.load(Ordering::Relaxed),
            self.ok_requests.load(Ordering::Relaxed),
            self.retries_429.load(Ordering::Relaxed),
            self.retries_5xx.load(Ordering::Relaxed),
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

fn log(msg: &str) {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    // Simple UTC-compatible timestamp (HH:MM:SS) without pulling chrono
    let day_s = secs % 86400;
    let h = day_s / 3600;
    let m = (day_s % 3600) / 60;
    let s = day_s % 60;
    eprintln!("[{:02}:{:02}:{:02}] {}", h, m, s, msg);
}

fn is_hop_by_hop(name: &str) -> bool {
    matches!(
        name.to_ascii_lowercase().as_str(),
        "connection"
            | "keep-alive"
            | "proxy-authenticate"
            | "proxy-authorization"
            | "te"
            | "trailers"
            | "transfer-encoding"
            | "upgrade"
            | "host"
            | "content-length"
            | "accept-encoding"
    )
}

fn client_disconnected(stream: &TcpStream) -> bool {
    // Non-blocking peek: returns Ok(0) when peer closed cleanly (EOF)
    let prev = stream.set_nonblocking(true);
    if prev.is_err() {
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
        let n = reader.read_line(&mut line)?;
        if n == 0 {
            break;
        }
        let size_str = line.trim().split(';').next().unwrap_or("0");
        let size = usize::from_str_radix(size_str, 16)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "bad chunk size"))?;
        if size == 0 {
            // Consume trailing CRLF
            line.clear();
            let _ = reader.read_line(&mut line);
            break;
        }
        let start = out.len();
        out.resize(start + size, 0);
        reader.read_exact(&mut out[start..start + size])?;
        // Consume CRLF after chunk data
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
        if n == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        if let Some((k, v)) = line.trim_end_matches(&['\r', '\n'][..]).split_once(':') {
            let key = k.trim().to_string();
            let val = v.trim().to_string();
            if key.eq_ignore_ascii_case("content-length") {
                content_len = val.parse().unwrap_or(0);
            } else if key.eq_ignore_ascii_case("transfer-encoding")
                && val.to_ascii_lowercase().contains("chunked")
            {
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
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        _ => "Status",
    }
}

fn handle_client(
    mut stream: TcpStream,
    agent: Arc<ureq::Agent>,
    stats: Arc<Stats>,
    retry_delay: Duration,
    max_retries: u32,
) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(30)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(180)));

    let Ok((method, path, headers, body)) = read_http_request(&stream) else {
        return;
    };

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
    let mut attempt: u32 = 0;

    loop {
        attempt += 1;
        if client_disconnected(&stream) {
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

        let result = if body.is_empty() && (method == "GET" || method == "HEAD" || method == "DELETE" || method == "OPTIONS") {
            req.call()
        } else {
            req.send_bytes(&body)
        };

        let resp = match result {
            Ok(r) => r,
            Err(ureq::Error::Status(_code, r)) => r,
            Err(e) => {
                if attempt >= max_retries {
                    let msg = format!("{{\"error\":{{\"message\":\"sybil-retry-proxy failed: {}\"}}}}", e.to_string().replace('"', "'"));
                    send_json(&mut stream, 502, "Bad Gateway", &msg);
                    return;
                }
                log(&format!(
                    "{} {} error ({}) attempt {}/{}, retrying in {}s",
                    method, path, e, attempt, max_retries, retry_delay.as_secs()
                ));
                if sleep_check_disconnect(&stream, retry_delay) {
                    stats.client_disconnects.fetch_add(1, Ordering::Relaxed);
                    log(&format!("{} {} client disconnected while retrying", method, path));
                    return;
                }
                continue;
            }
        };

        let status = resp.status();

        if matches!(status, 429 | 502 | 503 | 504) && attempt < max_retries {
            let err_body = resp.into_string().unwrap_or_default();
            if err_body.contains("free_tier_daily_tokens") {
                stats.daily_limit_hits.fetch_add(1, Ordering::Relaxed);
                log(&format!("{} {} -> HTTP {} daily limit (no retry)", method, path, status));
                send_json(&mut stream, status, status_reason(status), &err_body);
                return;
            }
            if status == 429 {
                stats.retries_429.fetch_add(1, Ordering::Relaxed);
            } else {
                stats.retries_5xx.fetch_add(1, Ordering::Relaxed);
            }
            let short: String = err_body.replace('\n', " ").chars().take(140).collect();
            log(&format!(
                "{} {} -> HTTP {} (attempt {}/{}), retrying in {}s | {}",
                method, path, status, attempt, max_retries, retry_delay.as_secs(), short
            ));
            if sleep_check_disconnect(&stream, retry_delay) {
                stats.client_disconnects.fetch_add(1, Ordering::Relaxed);
                log(&format!("{} {} client disconnected while retrying", method, path));
                return;
            }
            continue;
        }

        // Stream response back byte-for-byte (true zero-buffer SSE streaming)
        let mut head = format!("HTTP/1.1 {} {}\r\n", status, status_reason(status));
        let mut has_ct = false;
        let mut has_cl = false;
        for name in resp.headers_names() {
            let low = name.to_ascii_lowercase();
            if matches!(low.as_str(), "connection" | "keep-alive" | "transfer-encoding" | "content-encoding") {
                continue;
            }
            if low == "content-type" {
                has_ct = true;
            } else if low == "content-length" {
                has_cl = true;
            }
            if let Some(val) = resp.header(&name) {
                head.push_str(&format!("{}: {}\r\n", name, val));
            }
        }
        if !has_ct {
            head.push_str("Content-Type: application/json\r\n");
        }
        let _ = has_cl;
        head.push_str("Connection: close\r\n\r\n");

        if stream.write_all(head.as_bytes()).is_err() {
            stats.client_disconnects.fetch_add(1, Ordering::Relaxed);
            return;
        }
        let _ = stream.flush();

        let mut reader = resp.into_reader();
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
                    log(&format!("{} {} upstream stream read error: {}", method, path, e));
                    break;
                }
            }
        }

        if status < 400 {
            stats.ok_requests.fetch_add(1, Ordering::Relaxed);
        }
        if attempt > 1 {
            log(&format!("{} {} -> HTTP {} succeeded on attempt {}!", method, path, status, attempt));
        }
        return;
    }
}

fn main() {
    let port: u16 = env::var("SYBIL_PROXY_PORT")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(8787);
    let retry_secs: f64 = env::var("SYBIL_RETRY_DELAY")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(5.0);
    let max_retries: u32 = env::var("SYBIL_MAX_RETRIES")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(360);
    let retry_delay = Duration::from_secs_f64(retry_secs.max(0.5));

    let _ = fs::write(PID_FILE, std::process::id().to_string());

    let agent = Arc::new(
        ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_secs(15))
            .timeout_read(Duration::from_secs(180))
            .timeout_write(Duration::from_secs(60))
            .redirects(0)
            .build(),
    );
    let stats = Arc::new(Stats::new());

    let addr = format!("{}:{}", HOST, port);
    let listener = TcpListener::bind(&addr).expect("Failed to bind sybil-retry-proxy port");
    log(&format!(
        "sybil-retry-proxy (Rust) listening on http://{} -> https://{} (retry={}s, max={})",
        addr, UPSTREAM_HOST, retry_secs, max_retries
    ));

    for stream in listener.incoming().flatten() {
        let a = Arc::clone(&agent);
        let st = Arc::clone(&stats);
        thread::spawn(move || handle_client(stream, a, st, retry_delay, max_retries));
    }
}

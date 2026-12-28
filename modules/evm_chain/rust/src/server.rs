//! The loopback server: `POST /rpc` (JSON-RPC over HTTP), `GET /ws` (JSON-RPC
//! over a WebSocket, the fast path: 0.6 ms per request on a Pixel 8a against
//! 4.3 for HTTP) and, for the standalone binary only, static files.
//!
//! Under pagurus the page is served by the shell on another port, so every
//! request here is cross-origin: the server answers CORS for the allowed
//! origins only, refuses a request whose `Origin` is not one of them (any web
//! site open in a desktop browser could otherwise drive the node over a
//! WebSocket, which has no CORS), and requires the shell's per-launch token
//! (`authorization: Bearer <token>` or `?token=<token>`, the only way a
//! browser WebSocket can carry it). See docs/adr/0004-loopback-security.md.
//!
//! A minimal HTTP/1.1 server on std's TcpListener, a thread per connection
//! (a page opens a handful), keep-alive, TCP_NODELAY, and each response
//! written in ONE write. Measured first with tiny_http: it writes the head and
//! the body separately without TCP_NODELAY, so every response over one
//! segment (a receipt, a reveal's fill, a page of logs) waited 40 ms for the
//! client's delayed ACK (Nagle), 41.5 ms per receipt against 1 ms for small
//! answers.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;

use crate::rpc::Node;

/// Connections accepted, and alive now (for the stats: a client that does not
/// keep connections alive shows up here).
pub static ACCEPTED: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
pub static ALIVE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Who may talk to the node. An empty token or origin list disables that check
/// (the standalone binary for benches).
#[derive(Clone, Default)]
pub struct Auth {
    pub token: String,
    pub origins: Vec<String>,
}

impl Auth {
    fn origin_ok(&self, origin: Option<&str>) -> bool {
        match origin {
            None => true, // not a browser: the token decides
            Some(o) => self.origins.is_empty() || self.origins.iter().any(|a| a == o),
        }
    }
    fn token_ok(&self, bearer: Option<&str>, target: &str) -> bool {
        if self.token.is_empty() {
            return true;
        }
        if bearer == Some(self.token.as_str()) {
            return true;
        }
        let query = target.split_once('?').map(|(_, q)| q).unwrap_or("");
        query.split('&').any(|kv| kv.strip_prefix("token=") == Some(self.token.as_str()))
    }
    /// The CORS headers for an allowed origin (echoed, never `*` once origins are set).
    fn cors(&self, origin: Option<&str>) -> String {
        match origin {
            Some(o) if self.origin_ok(Some(o)) => format!("access-control-allow-origin: {o}\r\nvary: origin\r\n"),
            _ if self.origins.is_empty() => "access-control-allow-origin: *\r\n".into(),
            _ => String::new(),
        }
    }
}

pub struct Running {
    pub port: u16,
    stop: Arc<AtomicBool>,
    accept: Option<JoinHandle<()>>,
    pub node: Arc<Mutex<Node>>,
    static_dir: Option<PathBuf>,
    auth: Auth,
}

impl Running {
    /// Listens again, on the same port, if the system took the socket away: iOS
    /// may, from an app it suspended. The world stays open.
    pub fn ensure_listening(&mut self) -> Result<(), String> {
        let address = std::net::SocketAddr::from(([127, 0, 0, 1], self.port));
        if TcpStream::connect_timeout(&address, Duration::from_secs(1)).is_ok() {
            return Ok(());
        }
        let listener = TcpListener::bind(address).map_err(|e| format!("bind {address}: {e}"))?;
        // The thread of the lost socket may wait on it for ever (seen on iOS):
        // it is left to itself, and has its own flag, never lowered again.
        std::mem::replace(&mut self.stop, Arc::new(AtomicBool::new(false))).store(true, Ordering::SeqCst);
        self.accept = Some(accept(listener, self.node.clone(), self.stop.clone(), self.static_dir.clone(), self.auth.clone()));
        Ok(())
    }

    pub fn stop(mut self) {
        self.stop.store(true, Ordering::SeqCst);
        // wake the accept loop
        // (a thread whose socket the system took cannot be woken: not waited for)
        let woken = TcpStream::connect(("127.0.0.1", self.port)).is_ok();
        if let Some(t) = self.accept.take().filter(|_| woken) {
            let _ = t.join();
        }
        // dropping the chain closes the world's database
        if let Ok(mut n) = self.node.lock() {
            n.chain = None;
        }
    }
}

fn content_type(path: &str) -> &'static str {
    match path.rsplit('.').next().unwrap_or("") {
        "html" => "text/html; charset=utf-8",
        "js" | "mjs" => "text/javascript; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "json" => "application/json",
        "wasm" => "application/wasm",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "ico" => "image/x-icon",
        "webmanifest" => "application/manifest+json",
        _ => "application/octet-stream",
    }
}

fn respond(stream: &mut TcpStream, status: &str, ctype: &str, body: &[u8], extra: &str) -> std::io::Result<()> {
    let mut out = format!(
        "HTTP/1.1 {status}\r\ncontent-type: {ctype}\r\ncontent-length: {}\r\ncache-control: no-store\r\nconnection: keep-alive\r\n{extra}\r\n",
        body.len()
    )
    .into_bytes();
    out.extend_from_slice(body);
    stream.write_all(&out)
}

fn serve(stream: TcpStream, node: Arc<Mutex<Node>>, static_dir: Option<PathBuf>, stop: Arc<AtomicBool>, auth: Auth) {
    let _ = stream.set_nodelay(true);
    // an idle connection's thread ends after a while; the client reconnects
    let _ = stream.set_read_timeout(Some(Duration::from_secs(30)));
    let mut writer = match stream.try_clone() {
        Ok(w) => w,
        Err(_) => return,
    };
    let mut reader = BufReader::new(stream);
    loop {
        if stop.load(Ordering::SeqCst) {
            return;
        }
        let mut line = String::new();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => return,
            Ok(_) => {}
        }
        let mut parts = line.split_whitespace();
        let method = parts.next().unwrap_or("").to_string();
        let target = parts.next().unwrap_or("/").to_string();
        let mut length = 0usize;
        let mut close = false;
        let mut ws_key: Option<String> = None;
        let mut origin: Option<String> = None;
        let mut chunked = false;
        let mut bearer: Option<String> = None;
        loop {
            let mut h = String::new();
            match reader.read_line(&mut h) {
                Ok(0) | Err(_) => return,
                Ok(_) => {}
            }
            let h = h.trim_end();
            if h.is_empty() {
                break;
            }
            if let Some((k, v)) = h.split_once(':') {
                let k = k.trim().to_ascii_lowercase();
                if k == "content-length" {
                    length = v.trim().parse().unwrap_or(0);
                } else if k == "connection" && v.trim().eq_ignore_ascii_case("close") {
                    close = true;
                } else if k == "sec-websocket-key" {
                    ws_key = Some(v.trim().to_string());
                } else if k == "transfer-encoding" && v.trim().eq_ignore_ascii_case("chunked") {
                    chunked = true;
                } else if k == "origin" {
                    origin = Some(v.trim().to_string());
                } else if k == "authorization" {
                    bearer = v.trim().strip_prefix("Bearer ").map(|t| t.trim().to_string());
                }
            }
        }
        let body = if chunked {
            match read_chunked(&mut reader) {
                Some(b) => b,
                None => return,
            }
        } else {
            let mut body = vec![0u8; length];
            if reader.read_exact(&mut body).is_err() {
                return;
            }
            body
        };
        let path = target.split('?').next().unwrap_or("/").to_string();
        let origin = origin.as_deref();
        let cors = auth.cors(origin);
        if !auth.origin_ok(origin) {
            let _ = respond(&mut writer, "403 Forbidden", "text/plain", b"origin not allowed", "connection: close\r\n");
            return;
        }
        if method == "OPTIONS" {
            // a preflight carries no credentials: answer it, the request itself is checked
            let extra = format!("{cors}access-control-allow-headers: content-type, authorization\r\naccess-control-allow-methods: GET, POST, OPTIONS\r\naccess-control-max-age: 600\r\n");
            if respond(&mut writer, "204 No Content", "text/plain", b"", &extra).is_err() || close {
                return;
            }
            continue;
        }
        let rpc_path = path == "/ws" || path == "/rpc" || (path == "/" && method == "POST");
        if rpc_path && !auth.token_ok(bearer.as_deref(), &target) {
            let _ = respond(&mut writer, "401 Unauthorized", "text/plain", b"missing or wrong token", &format!("{cors}connection: close\r\n"));
            return;
        }
        if method == "GET" && path == "/ws" {
            if let Some(key) = ws_key {
                websocket(&mut reader, &mut writer, &key, &node);
            }
            return;
        }
        let r = if method == "POST" && (path == "/rpc" || path == "/") {
            let text = String::from_utf8_lossy(&body);
            let out = waiting(&text).unwrap_or_else(|| node.lock().map(|mut n| n.handle_json(&text)).unwrap_or_else(|_| {
                r#"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"node poisoned"}}"#.into()
            }));
            respond(&mut writer, "200 OK", "application/json", out.as_bytes(), &cors)
        } else if method == "GET" || method == "HEAD" {
            match &static_dir {
                None => respond(&mut writer, "404 Not Found", "text/plain", b"", ""),
                Some(dir) => {
                    let clean = if path.ends_with('/') { format!("{path}index.html") } else { path.clone() };
                    if clean.contains("..") {
                        respond(&mut writer, "400 Bad Request", "text/plain", b"", "")
                    } else {
                        match std::fs::read(dir.join(clean.trim_start_matches('/'))) {
                            Ok(bytes) => respond(&mut writer, "200 OK", content_type(&clean), &bytes, ""),
                            Err(_) => respond(&mut writer, "404 Not Found", "text/plain", b"", ""),
                        }
                    }
                }
            }
        } else {
            respond(&mut writer, "405 Method Not Allowed", "text/plain", b"", "")
        };
        if r.is_err() || close {
            return;
        }
    }
}

/// A `transfer-encoding: chunked` body (what non-browser clients such as
/// Dart's HttpClient send when no length is set). Trailers are skipped.
fn read_chunked(reader: &mut BufReader<TcpStream>) -> Option<Vec<u8>> {
    let mut body = Vec::new();
    loop {
        let mut size_line = String::new();
        reader.read_line(&mut size_line).ok()?;
        let size = usize::from_str_radix(size_line.trim().split(';').next()?.trim(), 16).ok()?;
        if size == 0 {
            loop {
                let mut t = String::new();
                if reader.read_line(&mut t).ok()? == 0 || t.trim().is_empty() {
                    return Some(body);
                }
            }
        }
        if body.len() + size > 64 << 20 {
            return None;
        }
        let start = body.len();
        body.resize(start + size, 0);
        reader.read_exact(&mut body[start..]).ok()?;
        let mut crlf = [0u8; 2];
        reader.read_exact(&mut crlf).ok()?;
    }
}

pub fn start(port: u16, data_dir: PathBuf, static_dir: Option<PathBuf>, auth: Auth) -> Result<Running, String> {
    let listener = TcpListener::bind(("127.0.0.1", port)).map_err(|e| format!("bind 127.0.0.1:{port}: {e}"))?;
    let port = listener.local_addr().map(|a| a.port()).unwrap_or(port);
    let node = Arc::new(Mutex::new(Node::new(data_dir)));
    let stop = Arc::new(AtomicBool::new(false));
    let accept = accept(listener, node.clone(), stop.clone(), static_dir.clone(), auth.clone());
    Ok(Running { port, stop, accept: Some(accept), node, static_dir, auth })
}

fn accept(listener: TcpListener, node: Arc<Mutex<Node>>, stop: Arc<AtomicBool>, static_dir: Option<PathBuf>, auth: Auth) -> JoinHandle<()> {
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            if stop.load(Ordering::SeqCst) {
                break;
            }
            let Ok(stream) = stream else {
                // (a client gone already, or no descriptor left: not a busy loop)
                std::thread::sleep(Duration::from_millis(100));
                continue;
            };
            // (an earlier version kept every connection in a list pruned by
            // getpeername on each accept: with WebKitGTK opening a new
            // connection per request, that was O(connections) per request
            // and every RPC slowed from 0.5 to 1.6 ms over 150 cycles)
            let (node, dir, stop, auth) = (node.clone(), static_dir.clone(), stop.clone(), auth.clone());
            ACCEPTED.fetch_add(1, Ordering::Relaxed);
            ALIVE.fetch_add(1, Ordering::Relaxed);
            std::thread::spawn(move || {
                serve(stream, node, dir, stop, auth);
                ALIVE.fetch_sub(1, Ordering::Relaxed);
            });
        }
    })
}

/// `evmnode_waitForHead [known, timeoutMs]` is answered here, WITHOUT the
/// chain's lock: it blocks this connection's thread until a block above
/// `known` is mined (or the timeout), so an indexer can be woken by the node
/// instead of polling with a rest. Single requests only.
fn waiting(body: &str) -> Option<String> {
    if !body.contains("node_waitForHead") {
        return None;
    }
    let v: serde_json::Value = serde_json::from_str(body).ok()?;
    let m = v.get("method")?.as_str()?;
    if m != "evmnode_waitForHead" && m != "tablenode_waitForHead" {
        return None;
    }
    let p = v.get("params").and_then(|p| p.as_array()).cloned().unwrap_or_default();
    let known = p.first().and_then(|x| crate::hexu::q_u64(x).ok()).unwrap_or(0);
    let timeout = p.get(1).and_then(|x| x.as_u64()).unwrap_or(1000).min(30_000);
    let head = crate::chain::wait_for_head(known, timeout);
    Some(serde_json::json!({"jsonrpc": "2.0", "id": v.get("id").cloned().unwrap_or_default(), "result": format!("0x{head:x}")}).to_string())
}

/// JSON-RPC over a WebSocket at `/ws`: one text frame per request or batch,
/// answered in order. The handshake and RFC 6455 framing, nothing more.
fn websocket(reader: &mut BufReader<TcpStream>, writer: &mut TcpStream, key: &str, node: &Arc<Mutex<Node>>) {
    use base64::Engine;
    let accept = base64::engine::general_purpose::STANDARD.encode(
        sha1_smol::Sha1::from(format!("{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11")).digest().bytes(),
    );
    let head = format!("HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-accept: {accept}\r\n\r\n");
    if writer.write_all(head.as_bytes()).is_err() {
        return;
    }
    // a socket stays open as long as the page does
    let _ = writer.set_read_timeout(None);
    let _ = reader.get_ref().set_read_timeout(None);
    loop {
        let mut h = [0u8; 2];
        if reader.read_exact(&mut h).is_err() {
            return;
        }
        let opcode = h[0] & 0x0f;
        let masked = h[1] & 0x80 != 0;
        let mut len = (h[1] & 0x7f) as u64;
        if len == 126 {
            let mut b = [0u8; 2];
            if reader.read_exact(&mut b).is_err() {
                return;
            }
            len = u16::from_be_bytes(b) as u64;
        } else if len == 127 {
            let mut b = [0u8; 8];
            if reader.read_exact(&mut b).is_err() {
                return;
            }
            len = u64::from_be_bytes(b);
        }
        let mut mask = [0u8; 4];
        if masked && reader.read_exact(&mut mask).is_err() {
            return;
        }
        let mut payload = vec![0u8; len as usize];
        if reader.read_exact(&mut payload).is_err() {
            return;
        }
        if masked {
            for (i, b) in payload.iter_mut().enumerate() {
                *b ^= mask[i % 4];
            }
        }
        let reply: Option<(u8, Vec<u8>)> = match opcode {
            0x1 => {
                let text = String::from_utf8_lossy(&payload);
                let out = waiting(&text).unwrap_or_else(|| node.lock().map(|mut n| n.handle_json(&text)).unwrap_or_default());
                Some((0x1, out.into_bytes()))
            }
            0x8 => return,
            0x9 => Some((0xA, payload)),
            _ => None,
        };
        if let Some((op, data)) = reply {
            let mut frame = vec![0x80 | op];
            let n = data.len();
            if n < 126 {
                frame.push(n as u8);
            } else if n < 65536 {
                frame.push(126);
                frame.extend_from_slice(&(n as u16).to_be_bytes());
            } else {
                frame.push(127);
                frame.extend_from_slice(&(n as u64).to_be_bytes());
            }
            frame.extend_from_slice(&data);
            if writer.write_all(&frame).is_err() {
                return;
            }
        }
    }
}

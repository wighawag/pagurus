//! pagurus's EVM node (from conquest spike 11): revm, JSON-RPC on loopback,
//! incremental storage in SQLite. Usable as a library (the C ABI below, which
//! the evm_chain module's Dart code binds through a build hook's code asset)
//! or as a binary (`src/main.rs`).

pub mod chain;
pub mod hexu;
pub mod rpc;
pub mod server;

use std::ffi::{c_char, CStr, CString};
use std::path::PathBuf;
use std::sync::Mutex;

static RUNNING: Mutex<Option<server::Running>> = Mutex::new(None);
static LAST_ERROR: Mutex<Option<String>> = Mutex::new(None);

fn set_error(e: String) {
    *LAST_ERROR.lock().unwrap() = Some(e);
}

/// Start the server. `config` is JSON: `{"port": 0, "dataDir": "...",
/// "staticDir": "..."|null, "token": "...", "allowedOrigins": ["http://127.0.0.1:N"]}`.
/// Returns the port it bound, or -1 (then `evmnode_last_error`). Calling it
/// twice returns the running port.
#[no_mangle]
pub extern "C" fn evmnode_start(config: *const c_char) -> i32 {
    let result = std::panic::catch_unwind(|| {
        let cfg = unsafe { CStr::from_ptr(config) }.to_string_lossy().to_string();
        let v: serde_json::Value = serde_json::from_str(&cfg).map_err(|e| format!("config: {e}"))?;
        let mut running = RUNNING.lock().unwrap();
        if let Some(r) = running.as_ref() {
            return Ok(r.port as i32);
        }
        let port = v.get("port").and_then(|p| p.as_u64()).unwrap_or(0) as u16;
        let data = PathBuf::from(v.get("dataDir").and_then(|d| d.as_str()).ok_or("dataDir is required")?);
        let stat = v.get("staticDir").and_then(|d| d.as_str()).map(PathBuf::from);
        let token = v.get("token").and_then(|t| t.as_str()).unwrap_or("").to_string();
        let origins = v
            .get("allowedOrigins")
            .and_then(|o| o.as_array())
            .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
            .unwrap_or_default();
        let r = server::start(port, data, stat, server::Auth { token, origins })?;
        let port = r.port as i32;
        *running = Some(r);
        Ok::<i32, String>(port)
    });
    match result {
        Ok(Ok(p)) => p,
        Ok(Err(e)) => {
            set_error(e);
            -1
        }
        Err(_) => {
            set_error("panic while starting".into());
            -1
        }
    }
}

/// The app came back: listen again if the system took the socket meanwhile.
/// Returns 0, or -1 (then `evmnode_last_error`).
#[no_mangle]
pub extern "C" fn evmnode_resume() -> i32 {
    match RUNNING.lock().unwrap().as_mut().map(|r| r.ensure_listening()) {
        Some(Err(e)) => {
            set_error(e);
            -1
        }
        _ => 0,
    }
}

/// Stop the server and close the world (its database is closed cleanly).
#[no_mangle]
pub extern "C" fn evmnode_stop() {
    if let Some(r) = RUNNING.lock().unwrap().take() {
        r.stop();
    }
}

/// One JSON-RPC request handled in-process (no HTTP), for the shell's own
/// calls (the stats screen). The returned string is freed with `evmnode_free`.
#[no_mangle]
pub extern "C" fn evmnode_request(body: *const c_char) -> *mut c_char {
    let body = unsafe { CStr::from_ptr(body) }.to_string_lossy().to_string();
    let out = match RUNNING.lock().unwrap().as_ref() {
        Some(r) => r.node.lock().map(|mut n| n.handle_json(&body)).unwrap_or_default(),
        None => r#"{"jsonrpc":"2.0","id":null,"error":{"code":-32002,"message":"not started"}}"#.to_string(),
    };
    CString::new(out).unwrap_or_default().into_raw()
}

#[no_mangle]
pub extern "C" fn evmnode_last_error() -> *mut c_char {
    let e = LAST_ERROR.lock().unwrap().clone().unwrap_or_default();
    CString::new(e).unwrap_or_default().into_raw()
}

#[no_mangle]
pub extern "C" fn evmnode_free(s: *mut c_char) {
    if !s.is_null() {
        unsafe { drop(CString::from_raw(s)) };
    }
}

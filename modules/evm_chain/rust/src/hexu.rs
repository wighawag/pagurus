//! JSON-RPC hex helpers: quantities (`0x1a`), data (`0x...`), addresses, hashes.

use revm::primitives::{hex, Address, Bytes, B256, U256};
use serde_json::Value;

pub trait Quantity {
    fn to_q(&self) -> String;
}
impl Quantity for u64 {
    fn to_q(&self) -> String {
        format!("0x{:x}", self)
    }
}
impl Quantity for u128 {
    fn to_q(&self) -> String {
        format!("0x{:x}", self)
    }
}
impl Quantity for U256 {
    fn to_q(&self) -> String {
        format!("0x{:x}", self)
    }
}

pub fn q<T: Quantity>(v: T) -> String {
    v.to_q()
}

pub fn h_bytes(b: &[u8]) -> String {
    hex::encode_prefixed(b)
}
pub fn h_addr(a: &Address) -> String {
    hex::encode_prefixed(a.as_slice())
}
pub fn h_b256(h: &B256) -> String {
    hex::encode_prefixed(h.as_slice())
}

pub fn q_u64(v: &Value) -> Result<u64, String> {
    match v {
        Value::Number(n) => n.as_u64().ok_or_else(|| format!("not a u64: {n}")),
        Value::String(s) => {
            let s = s.trim();
            if let Some(h) = s.strip_prefix("0x") {
                if h.is_empty() {
                    return Ok(0);
                }
                u64::from_str_radix(h, 16).map_err(|e| format!("bad quantity {s}: {e}"))
            } else {
                s.parse().map_err(|e| format!("bad quantity {s}: {e}"))
            }
        }
        _ => Err(format!("not a quantity: {v}")),
    }
}

pub fn q_u256(v: &Value) -> Result<U256, String> {
    match v {
        Value::Number(n) => n.as_u64().map(U256::from).ok_or_else(|| format!("not a u256: {n}")),
        Value::String(s) => {
            let s = s.trim();
            if let Some(h) = s.strip_prefix("0x") {
                if h.is_empty() {
                    return Ok(U256::ZERO);
                }
                U256::from_str_radix(h, 16).map_err(|e| format!("bad quantity {s}: {e}"))
            } else {
                U256::from_str_radix(s, 10).map_err(|e| format!("bad quantity {s}: {e}"))
            }
        }
        _ => Err(format!("not a quantity: {v}")),
    }
}

pub fn p_bytes(s: &str) -> Result<Bytes, String> {
    hex::decode(s.trim_start_matches("0x")).map(Bytes::from).map_err(|e| format!("bad hex: {e}"))
}
pub fn p_addr(s: &str) -> Result<Address, String> {
    let b = hex::decode(s.trim_start_matches("0x")).map_err(|e| format!("bad address {s}: {e}"))?;
    if b.len() != 20 {
        return Err(format!("bad address {s}"));
    }
    Ok(Address::from_slice(&b))
}
pub fn p_b256(s: &str) -> Result<B256, String> {
    let b = hex::decode(s.trim_start_matches("0x")).map_err(|e| format!("bad hash {s}: {e}"))?;
    if b.len() != 32 {
        return Err(format!("bad hash {s}"));
    }
    Ok(B256::from_slice(&b))
}

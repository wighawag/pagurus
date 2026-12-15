//! The JSON-RPC subset the page uses (spike 8's harness and TCR's offline
//! world: viem's clients, etherfold's indexer, rocketh's deploy), plus the
//! node's own `evmnode_*` methods (`tablenode_*`, spike 11's names, are aliases): open, close and delete a world, and the
//! numbers for the stats screen.

use std::path::PathBuf;
use std::time::Instant;

use revm::primitives::U256;
use serde_json::{json, Value};

use crate::chain::{err, Chain, RpcErr, WorldConfig, BASE_FEE, GAS_PRICE, PRIORITY_FEE, R};
use crate::hexu::*;

pub struct Node {
    pub data_dir: PathBuf,
    pub chain: Option<Chain>,
    pub world: Option<String>,
    pub requests: u64,
    pub started: Instant,
}

impl Node {
    pub fn new(data_dir: PathBuf) -> Self {
        std::fs::create_dir_all(&data_dir).ok();
        Node { data_dir, chain: None, world: None, requests: 0, started: Instant::now() }
    }

    fn world_path(&self, name: &str) -> R<PathBuf> {
        if name.is_empty() || name.len() > 120 || !name.chars().all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c)) {
            return err(-32602, format!("bad world name {name:?}"));
        }
        Ok(self.data_dir.join(format!("{name}.sqlite")))
    }

    fn chain(&mut self) -> R<&mut Chain> {
        self.chain.as_mut().ok_or(RpcErr { code: -32002, message: "no world is open (evmnode_openWorld)".into(), data: None })
    }

    pub fn handle_json(&mut self, body: &str) -> String {
        let parsed: Result<Value, _> = serde_json::from_str(body);
        let out = match parsed {
            Ok(Value::Array(reqs)) => Value::Array(reqs.iter().map(|r| self.one(r)).collect()),
            Ok(r) => self.one(&r),
            Err(e) => json!({"jsonrpc": "2.0", "id": null, "error": {"code": -32700, "message": format!("parse error: {e}")}}),
        };
        out.to_string()
    }

    fn one(&mut self, req: &Value) -> Value {
        self.requests += 1;
        let id = req.get("id").cloned().unwrap_or(Value::Null);
        let method = req.get("method").and_then(|m| m.as_str()).unwrap_or("");
        let empty = vec![];
        let params = req.get("params").and_then(|p| p.as_array()).unwrap_or(&empty);
        match self.dispatch(method, params) {
            Ok(result) => json!({"jsonrpc": "2.0", "id": id, "result": result}),
            Err(e) => {
                let mut error = json!({"code": e.code, "message": e.message});
                if let Some(d) = e.data {
                    error["data"] = Value::String(d);
                }
                json!({"jsonrpc": "2.0", "id": id, "error": error})
            }
        }
    }

    pub fn dispatch(&mut self, method: &str, p: &[Value]) -> R<Value> {
        let renamed;
        let method = match method.strip_prefix("tablenode_") {
            Some(rest) => {
                renamed = format!("evmnode_{rest}");
                renamed.as_str()
            }
            None => method,
        };
        let bad = |e: String| RpcErr { code: -32602, message: e, data: None };
        let s = |i: usize| -> R<&str> { p.get(i).and_then(|v| v.as_str()).ok_or(RpcErr { code: -32602, message: format!("missing param {i}"), data: None }) };
        match method {
            // ---------------- the node's own
            "evmnode_openWorld" => {
                let o = p.first().cloned().unwrap_or(json!({}));
                let name = o.get("name").and_then(|v| v.as_str()).unwrap_or("world").to_string();
                let path = self.world_path(&name)?;
                let existed = path.exists();
                let cfg = WorldConfig::from_json(&o).map_err(bad)?;
                self.chain = None;
                let chain = Chain::open(&path, Some(cfg))?;
                let out = json!({"name": name, "existed": existed, "openMs": chain.open_ms, "head": chain.head_json(), "chainId": chain.chain_id()});
                self.chain = Some(chain);
                self.world = Some(name);
                Ok(out)
            }
            "evmnode_closeWorld" => {
                self.chain = None;
                self.world = None;
                Ok(Value::Bool(true))
            }
            "evmnode_deleteWorld" => {
                let name = s(0)?.to_string();
                if self.world.as_deref() == Some(name.as_str()) {
                    self.chain = None;
                    self.world = None;
                }
                let path = self.world_path(&name)?;
                for suffix in ["", "-wal", "-shm"] {
                    let _ = std::fs::remove_file(format!("{}{}", path.display(), suffix));
                }
                Ok(Value::Bool(true))
            }
            "evmnode_stats" => Ok(self.stats()),
            "evmnode_checkpoint" => {
                self.chain()?.checkpoint()?;
                Ok(Value::Bool(true))
            }

            // ---------------- chain
            "eth_chainId" => Ok(Value::String(q(self.chain()?.chain_id()))),
            "net_version" => Ok(Value::String(self.chain()?.chain_id().to_string())),
            "web3_clientVersion" => Ok(json!("pagurus-evm-node/0.1.0 (revm 42.0.1)")),
            "eth_syncing" => Ok(Value::Bool(false)),
            "eth_blockNumber" => Ok(Value::String(q(self.chain()?.head_number()))),
            "eth_gasPrice" => Ok(Value::String(q(GAS_PRICE))),
            "eth_maxPriorityFeePerGas" => Ok(Value::String(q(PRIORITY_FEE))),
            "eth_feeHistory" => {
                let c = self.chain()?;
                let count = p.first().map(q_u64).transpose().map_err(bad)?.unwrap_or(1).min(1024).max(1);
                let newest = p.get(1).map(|v| c.resolve_tag(v)).transpose()?.unwrap_or(c.head_number());
                let oldest = newest.saturating_sub(count - 1);
                let n = (newest - oldest + 1) as usize;
                let pct = p.get(2).and_then(|v| v.as_array()).map(|a| a.len()).unwrap_or(0);
                Ok(json!({
                    "oldestBlock": q(oldest),
                    "baseFeePerGas": vec![q(BASE_FEE); n + 1],
                    "gasUsedRatio": vec![0.0; n],
                    "reward": vec![vec![q(PRIORITY_FEE); pct]; n],
                }))
            }
            "eth_getBlockByNumber" => {
                let c = self.chain()?;
                let n = c.resolve_tag(p.first().unwrap_or(&json!("latest")))?;
                Ok(c.block_json(n, p.get(1).and_then(|v| v.as_bool()).unwrap_or(false))?.unwrap_or(Value::Null))
            }
            "eth_getBlockByHash" => {
                let c = self.chain()?;
                let h = p_b256(s(0)?).map_err(bad)?;
                match c.block_number_by_hash(h)? {
                    Some(n) => Ok(c.block_json(n, p.get(1).and_then(|v| v.as_bool()).unwrap_or(false))?.unwrap_or(Value::Null)),
                    None => Ok(Value::Null),
                }
            }
            "eth_getBalance" => {
                let c = self.chain()?;
                let at = c.resolve_state_block(p.get(1))?;
                Ok(Value::String(q(c.account(p_addr(s(0)?).map_err(bad)?, at).balance)))
            }
            "eth_getTransactionCount" => {
                let c = self.chain()?;
                let at = c.resolve_state_block(p.get(1))?;
                Ok(Value::String(q(c.account(p_addr(s(0)?).map_err(bad)?, at).nonce)))
            }
            "eth_getCode" => {
                let c = self.chain()?;
                Ok(Value::String(h_bytes(&c.code(p_addr(s(0)?).map_err(bad)?))))
            }
            "eth_getStorageAt" => {
                let c = self.chain()?;
                let at = c.resolve_state_block(p.get(2))?;
                let v = c.storage_at(p_addr(s(0)?).map_err(bad)?, q_u256(&p[1]).map_err(bad)?, at);
                Ok(Value::String(h_bytes(&v.to_be_bytes::<32>())))
            }
            "eth_call" => {
                let c = self.chain()?;
                let at = c.resolve_state_block(p.get(1))?;
                let (ok, _, out) = c.call(p.first().unwrap_or(&json!({})), at, None)?;
                if ok {
                    Ok(Value::String(h_bytes(&out)))
                } else {
                    Err(RpcErr { code: 3, message: "execution reverted".into(), data: Some(h_bytes(&out)) })
                }
            }
            "eth_estimateGas" => {
                let c = self.chain()?;
                let at = c.resolve_state_block(p.get(1))?;
                Ok(Value::String(q(c.estimate_gas(p.first().unwrap_or(&json!({})), at)?)))
            }
            "eth_fillTransaction" => {
                // geth's shape, as webevm answers it: the filled fields on `tx`, an
                // unsigned `raw` (the node holds no keys; viem signs and re-serialises)
                let c = self.chain()?;
                let r = p.first().cloned().unwrap_or(json!({}));
                let from = r.get("from").and_then(|v| v.as_str()).map(p_addr).transpose().map_err(bad)?.unwrap_or_default();
                let nonce = match r.get("nonce") {
                    Some(n) => q_u64(n).map_err(bad)?,
                    None => c.account(from, None).nonce,
                };
                let gas = match r.get("gas") {
                    Some(g) => q_u64(g).map_err(bad)?,
                    None => c.estimate_gas(&r, None)?,
                };
                let legacy = r.get("gasPrice").is_some() && r.get("maxFeePerGas").is_none();
                let mut tx = json!({
                    "from": format!("0x{}", revm::primitives::hex::encode(from.as_slice())),
                    "to": r.get("to").cloned().unwrap_or(Value::Null),
                    "nonce": q(nonce),
                    "gas": q(gas),
                    "value": r.get("value").cloned().unwrap_or(json!("0x0")),
                    "input": r.get("data").or_else(|| r.get("input")).cloned().unwrap_or(json!("0x")),
                    "type": if legacy { "0x0" } else { "0x2" },
                    "chainId": q(c.chain_id()),
                    "hash": format!("0x{}", "00".repeat(32)),
                    "blockHash": null, "blockNumber": null, "transactionIndex": null,
                    "v": "0x0", "r": format!("0x{}", "00".repeat(32)), "s": format!("0x{}", "00".repeat(32)),
                });
                if legacy {
                    tx["gasPrice"] = r["gasPrice"].clone();
                } else {
                    tx["maxFeePerGas"] = r.get("maxFeePerGas").cloned().unwrap_or(Value::String(q(BASE_FEE as u128 + PRIORITY_FEE)));
                    tx["maxPriorityFeePerGas"] = r.get("maxPriorityFeePerGas").cloned().unwrap_or(Value::String(q(PRIORITY_FEE)));
                }
                Ok(json!({"raw": "0x", "tx": tx}))
            }
            "eth_sendRawTransaction" | "eth_sendRawTransactionSync" | "evm_sendRawTransactionAs" | "evm_sendRawTransactionSyncAs" => {
                let raw = p_bytes(s(0)?).map_err(bad)?;
                let trusted = if method.ends_with("As") { Some(p_addr(s(1)?).map_err(bad)?) } else { None };
                let c = self.chain()?;
                let (hash, receipt) = c.send_raw(&raw, trusted)?;
                if method.contains("Sync") {
                    Ok(receipt)
                } else {
                    Ok(Value::String(h_b256(&hash)))
                }
            }
            "eth_getTransactionReceipt" => {
                let c = self.chain()?;
                Ok(c.receipt(p_b256(s(0)?).map_err(bad)?)?.unwrap_or(Value::Null))
            }
            "eth_getTransactionByHash" => {
                let c = self.chain()?;
                Ok(c.transaction(p_b256(s(0)?).map_err(bad)?)?.unwrap_or(Value::Null))
            }
            "eth_getLogs" => {
                let c = self.chain()?;
                Ok(Value::Array(c.logs(p.first().unwrap_or(&json!({})))?))
            }
            "evm_setNextBlockTimestamp" => {
                let t = q_u64(p.first().unwrap_or(&Value::Null)).map_err(bad)?;
                self.chain()?.set_next_timestamp(t);
                Ok(Value::Null)
            }
            "evm_increaseTime" => {
                let t = q_u64(p.first().unwrap_or(&Value::Null)).map_err(bad)?;
                self.chain()?.increase_time(t as i64);
                Ok(Value::String(q(t)))
            }
            "anvil_setBalance" | "hardhat_setBalance" | "evm_setBalance" => {
                let a = p_addr(s(0)?).map_err(bad)?;
                let b: U256 = q_u256(&p[1]).map_err(bad)?;
                self.chain()?.set_balance(a, b)?;
                Ok(Value::Bool(true))
            }
            "eth_accounts" => Ok(json!([])),
            "eth_sendTransaction" | "eth_sign" | "eth_signTransaction" | "personal_sign" => {
                err(-32601, format!("{method}: this node holds no keys; sign in the page and send raw"))
            }
            _ => err(-32601, format!("method not supported: {method}")),
        }
    }

    pub fn stats(&self) -> Value {
        let (rss, hwm) = rss_kb();
        let mut v = json!({
            "rssKB": rss,
            "peakRssKB": hwm,
            "requests": self.requests,
            "uptimeMs": self.started.elapsed().as_millis() as u64,
            "world": self.world,
            "connectionsAccepted": crate::server::ACCEPTED.load(std::sync::atomic::Ordering::Relaxed),
            "connectionsAlive": crate::server::ALIVE.load(std::sync::atomic::Ordering::Relaxed),
        });
        if let Some(c) = &self.chain {
            let (accounts, slots) = c.state_counts();
            let n = c.mined.max(1) as f64;
            v["head"] = c.head_json();
            v["floor"] = json!(c.floor());
            v["diskBytes"] = json!(c.disk_bytes());
            let (db, wal) = c.file_bytes();
            v["dbBytes"] = json!(db);
            v["walBytes"] = json!(wal);
            v["accounts"] = json!(accounts);
            v["slots"] = json!(slots);
            v["openMs"] = json!(c.open_ms);
            v["mined"] = json!(c.mined);
            v["lastBlockUs"] = json!({"decode": c.last.decode_us, "exec": c.last.exec_us, "persist": c.last.persist_us, "total": c.last.total_us});
            v["meanBlockUs"] = json!({"decode": c.sum.decode_us as f64 / n, "exec": c.sum.exec_us as f64 / n, "persist": c.sum.persist_us as f64 / n, "total": c.sum.total_us as f64 / n});
            v["stateHash"] = json!(h_b256(&c.state_hash()));
            v["sync"] = json!(c.cfg.sync);
        }
        v
    }
}

/// Resident and peak resident memory of this process, from /proc (Linux, Android).
pub fn rss_kb() -> (u64, u64) {
    let s = std::fs::read_to_string("/proc/self/status").unwrap_or_default();
    let field = |name: &str| {
        s.lines()
            .find(|l| l.starts_with(name))
            .and_then(|l| l.split_whitespace().nth(1))
            .and_then(|x| x.parse().ok())
            .unwrap_or(0)
    };
    (field("VmRSS:"), field("VmHWM:"))
}

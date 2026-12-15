//! THE CHAIN: one world, executed by revm, its state in memory and on disk.
//!
//! - State (accounts, storage, code) lives in a revm `CacheDB` held entirely in
//!   memory (a table's state is a few MB), loaded from SQLite at open.
//! - Every mined block is ONE SQLite transaction holding exactly what that
//!   block changed: the accounts and slots it touched, any new code, the block
//!   header, the transaction, its receipt and logs, and the undo record for the
//!   state-history window. Nothing is ever re-written whole: the save per block
//!   costs what the block changed, not what the chain holds.
//! - Blocks, transactions and receipts live on disk only; memory holds the
//!   state and the history window, so it grows with the state, not the history.
//! - SQLite runs in WAL mode. `synchronous=NORMAL` (the default here) makes a
//!   commit survive the PROCESS being killed (the WAL is in the OS before the
//!   commit returns) without an fsync per block; only a power loss can take the
//!   last few blocks. `synchronous=FULL` fsyncs every block.
//! - Automine: one block per transaction, as webevm runs TCR's offline world.
//! - Block time is the app's: pinned to a constant (spike 8's finding: replay
//!   is silently wrong without it), or the wall clock, or set per block with
//!   `evm_setNextBlockTimestamp` / `evm_increaseTime`.

use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::time::Instant;

use alloy_consensus::{
    transaction::SignerRecoverable, Header, Transaction as _, TxEnvelope,
};
use alloy_eips::eip2718::{Decodable2718, Encodable2718};
use revm::{
    context::{
        result::{ExecutionResult, Output},
        BlockEnv, CfgEnv, TxEnv,
    },
    database::{CacheDB, EmptyDB},
    database_interface::{DatabaseCommit, DatabaseRef, WrapDatabaseRef},
    primitives::{
        alloy_primitives::Bloom, hardfork::SpecId, keccak256, Address, Bytes, Log, TxKind, B256, KECCAK_EMPTY, U256,
    },
    state::{AccountInfo, Bytecode},
    Context, ExecuteEvm, MainBuilder, MainContext,
};
use rusqlite::{params, Connection, OptionalExtension};
use serde_json::{json, Value};

use crate::hexu::*;

pub const BASE_FEE: u64 = 1_000_000_000;

/// The head, for whoever waits on a new block (`evmnode_waitForHead`): an
/// indexer woken by the node instead of polling with a rest.
pub static HEAD: std::sync::Mutex<u64> = std::sync::Mutex::new(0);
pub static HEAD_CV: std::sync::Condvar = std::sync::Condvar::new();
fn announce_head(n: u64) {
    *HEAD.lock().unwrap() = n;
    HEAD_CV.notify_all();
}
/// Wait until the head is above `known` or `timeout_ms` passes; the head then.
pub fn wait_for_head(known: u64, timeout_ms: u64) -> u64 {
    let deadline = std::time::Instant::now() + std::time::Duration::from_millis(timeout_ms);
    let mut head = HEAD.lock().unwrap();
    while *head <= known {
        let now = std::time::Instant::now();
        if now >= deadline {
            break;
        }
        head = HEAD_CV.wait_timeout(head, deadline - now).unwrap().0;
    }
    *head
}
pub const GAS_PRICE: u128 = 1_000_000_000;
pub const PRIORITY_FEE: u128 = 1_000_000_000;

#[derive(Clone, Debug)]
pub struct WorldConfig {
    pub chain_id: u64,
    pub genesis_timestamp: u64,
    /// every block gets this timestamp (unless set per block)
    pub pin_time: Option<u64>,
    pub block_gas_limit: u64,
    pub alloc: Vec<(Address, U256)>,
    /// blocks of state history served below the head (webevm's `stateHistory`)
    pub history: u64,
    /// keep only the last N blocks' bodies, receipts and transactions on disk
    pub keep_blocks: Option<u64>,
    /// SQLite `synchronous`: "normal" (process-kill safe) or "full" (power-loss safe)
    pub sync: String,
    /// trust `evm_sendRawTransaction*As`' sender instead of recovering it
    pub trusted: bool,
}

impl WorldConfig {
    pub fn from_json(v: &Value) -> Result<Self, String> {
        let chain_id = v.get("chainId").map(q_u64).transpose()?.unwrap_or(31337);
        let mut alloc = Vec::new();
        if let Some(obj) = v.get("alloc").and_then(|a| a.as_object()) {
            for (k, bal) in obj {
                alloc.push((p_addr(k)?, q_u256(bal)?));
            }
        }
        Ok(Self {
            chain_id,
            genesis_timestamp: v.get("genesisTimestamp").map(q_u64).transpose()?.unwrap_or(1_700_000_000),
            pin_time: v.get("pinTime").filter(|x| !x.is_null()).map(q_u64).transpose()?,
            block_gas_limit: v.get("blockGasLimit").map(q_u64).transpose()?.unwrap_or(30_000_000),
            alloc,
            history: v.get("history").map(q_u64).transpose()?.unwrap_or(64),
            keep_blocks: v.get("keepBlocks").filter(|x| !x.is_null()).map(q_u64).transpose()?,
            sync: v.get("sync").and_then(|x| x.as_str()).unwrap_or("normal").to_string(),
            trusted: v.get("trusted").and_then(|x| x.as_bool()).unwrap_or(false),
        })
    }
}

#[derive(Debug)]
pub struct RpcErr {
    pub code: i64,
    pub message: String,
    pub data: Option<String>,
}
pub type R<T> = Result<T, RpcErr>;
pub fn err<T>(code: i64, message: impl Into<String>) -> R<T> {
    Err(RpcErr { code, message: message.into(), data: None })
}
impl From<rusqlite::Error> for RpcErr {
    fn from(e: rusqlite::Error) -> Self {
        RpcErr { code: -32603, message: format!("storage: {e}"), data: None }
    }
}

#[derive(Clone)]
struct HeadInfo {
    number: u64,
    hash: B256,
    timestamp: u64,
}

/// Prior values of what one block changed: the state-history window.
#[derive(Default, Clone)]
struct Undo {
    accounts: Vec<(Address, Option<AccountInfo>)>,
    slots: Vec<(Address, U256, U256)>,
}


/// Timing of the last mined block, for the stats screen.
#[derive(Default, Clone, Copy)]
pub struct MineTiming {
    pub decode_us: u64,
    pub exec_us: u64,
    pub persist_us: u64,
    pub total_us: u64,
}

pub struct Chain {
    pub cfg: WorldConfig,
    pub path: PathBuf,
    db: Connection,
    state: CacheDB<EmptyDB>,
    head: HeadInfo,
    history: VecDeque<(u64, Undo)>,
    next_timestamp: Option<u64>,
    time_offset: i64,
    floor: u64,
    pub last: MineTiming,
    pub mined: u64,
    pub sum: MineTiming,
    pub open_ms: f64,
}

fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn us(t: Instant) -> u64 {
    t.elapsed().as_micros() as u64
}

/// One execution on `state` (a fresh EVM per call: revm's `Evm` is not `Send`,
/// and building one costs about a microsecond). `relaxed` is `eth_call`'s
/// semantics: no nonce, balance, base fee or EIP-3607 check.
fn run(
    state: &mut CacheDB<EmptyDB>,
    chain_id: u64,
    block: BlockEnv,
    tx: TxEnv,
    relaxed: bool,
) -> Result<revm::context::result::ResultAndState, String> {
    let mut evm = Context::mainnet()
        .with_db(state)
        .modify_cfg_chained(|c: &mut CfgEnv| {
            c.set_spec_and_mainnet_gas_params(SpecId::OSAKA);
            c.chain_id = chain_id;
            c.disable_nonce_check = relaxed;
            c.disable_balance_check = relaxed;
            c.disable_base_fee = relaxed;
            c.disable_block_gas_limit = relaxed;
            c.disable_eip3607 = relaxed;
            // a read may ask for more than EIP-7825's per-transaction cap
            c.tx_gas_limit_cap = if relaxed { Some(u64::MAX) } else { None };
        })
        .with_block(block)
        .build_mainnet();
    evm.transact(tx).map_err(|e| format!("{e:?}"))
}

impl Chain {
    /// Open (or create) the world stored at `path`.
    pub fn open(path: &Path, cfg_in: Option<WorldConfig>) -> R<Self> {
        let t0 = Instant::now();
        let fresh = !path.exists();
        let db = Connection::open(path)?;
        db.pragma_update(None, "journal_mode", "WAL")?;
        db.execute_batch(
            "CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT NOT NULL);
             CREATE TABLE IF NOT EXISTS account(addr BLOB PRIMARY KEY, nonce INTEGER NOT NULL, balance BLOB NOT NULL, code_hash BLOB NOT NULL) WITHOUT ROWID;
             CREATE TABLE IF NOT EXISTS slot(addr BLOB NOT NULL, key BLOB NOT NULL, value BLOB NOT NULL, PRIMARY KEY(addr, key)) WITHOUT ROWID;
             CREATE TABLE IF NOT EXISTS code(hash BLOB PRIMARY KEY, code BLOB NOT NULL) WITHOUT ROWID;
             CREATE TABLE IF NOT EXISTS block(num INTEGER PRIMARY KEY, hash BLOB NOT NULL, header BLOB NOT NULL, logs BLOB NOT NULL, txs BLOB NOT NULL, size INTEGER NOT NULL);
             CREATE INDEX IF NOT EXISTS block_hash ON block(hash);
             CREATE TABLE IF NOT EXISTS tx(hash BLOB PRIMARY KEY, block INTEGER NOT NULL, raw BLOB NOT NULL, meta BLOB NOT NULL) WITHOUT ROWID;
             CREATE INDEX IF NOT EXISTS tx_block ON tx(block);
             CREATE TABLE IF NOT EXISTS undo(block INTEGER PRIMARY KEY, data BLOB NOT NULL);",
        )?;
        let stored: Option<String> =
            db.query_row("SELECT v FROM meta WHERE k='config'", [], |r| r.get(0)).optional()?;
        let cfg = match (stored, cfg_in.clone()) {
            (Some(s), given) => {
                let mut c = WorldConfig::from_json(&serde_json::from_str(&s).unwrap())
                    .map_err(|e| RpcErr { code: -32603, message: e, data: None })?;
                // run-time knobs may change on reopen; the chain's identity may not
                if let Some(g) = given {
                    c.keep_blocks = g.keep_blocks;
                    c.sync = g.sync;
                    c.trusted = g.trusted;
                }
                c
            }
            (None, Some(c)) => c,
            (None, None) => return err(-32602, "no such world, and no config to create it"),
        };
        db.pragma_update(None, "synchronous", if cfg.sync == "full" { "FULL" } else { "NORMAL" })?;
        let mut chain = Chain {
            state: CacheDB::new(EmptyDB::default()),
            path: path.to_path_buf(),
            head: HeadInfo { number: 0, hash: B256::ZERO, timestamp: cfg.genesis_timestamp },
            history: VecDeque::new(),
            next_timestamp: None,
            time_offset: 0,
            floor: 0,
            last: MineTiming::default(),
            sum: MineTiming::default(),
            mined: 0,
            open_ms: 0.0,
            cfg,
            db,
        };
        let has_genesis: bool = chain
            .db
            .query_row("SELECT 1 FROM block WHERE num=0", [], |_| Ok(()))
            .optional()?
            .is_some()
            || chain.db.query_row("SELECT 1 FROM meta WHERE k='head'", [], |_| Ok(())).optional()?.is_some();
        if fresh || !has_genesis {
            chain.genesis()?;
        } else {
            chain.load()?;
        }
        chain.open_ms = t0.elapsed().as_secs_f64() * 1000.0;
        announce_head(chain.head.number);
        Ok(chain)
    }

    fn config_json(&self) -> Value {
        let c = &self.cfg;
        json!({
            "chainId": c.chain_id,
            "genesisTimestamp": c.genesis_timestamp,
            "pinTime": c.pin_time,
            "blockGasLimit": c.block_gas_limit,
            "history": c.history,
            "keepBlocks": c.keep_blocks,
            "sync": c.sync,
            "trusted": c.trusted,
            "alloc": c.alloc.iter().map(|(a, b)| (h_addr(a), Value::String(q(*b)))).collect::<serde_json::Map<_,_>>(),
        })
    }

    fn genesis(&mut self) -> R<()> {
        let config = self.config_json().to_string();
        let tx = self.db.transaction()?;
        tx.execute("INSERT OR REPLACE INTO meta(k,v) VALUES('config', ?1)", [config])?;
        for (addr, bal) in &self.cfg.alloc {
            let info = AccountInfo { balance: *bal, nonce: 0, code_hash: KECCAK_EMPTY, ..Default::default() };
            self.state.insert_account_info(*addr, info);
            tx.execute(
                "INSERT OR REPLACE INTO account(addr,nonce,balance,code_hash) VALUES(?1,?2,?3,?4)",
                params![addr.as_slice(), 0i64, bal.to_be_bytes::<32>().as_slice(), KECCAK_EMPTY.as_slice()],
            )?;
        }
        let header = Header {
            number: 0,
            timestamp: self.cfg.genesis_timestamp,
            gas_limit: self.cfg.block_gas_limit,
            base_fee_per_gas: Some(BASE_FEE),
            ..Default::default()
        };
        let hash = header.hash_slow();
        tx.execute(
            "INSERT OR REPLACE INTO block(num,hash,header,logs,txs,size) VALUES(0,?1,?2,x'',x'',0)",
            params![hash.as_slice(), alloy_rlp::encode(&header)],
        )?;
        tx.execute("INSERT OR REPLACE INTO meta(k,v) VALUES('head','0')", [])?;
        tx.commit()?;
        self.head = HeadInfo { number: 0, hash, timestamp: self.cfg.genesis_timestamp };
        self.state.cache.block_hashes.insert(U256::ZERO, hash);
        Ok(())
    }

    /// Rebuild the in-memory state from disk: O(state), not O(history).
    fn load(&mut self) -> R<()> {
        let head: u64 = self
            .db
            .query_row("SELECT v FROM meta WHERE k='head'", [], |r| r.get::<_, String>(0))?
            .parse()
            .unwrap_or(0);
        self.floor = self
            .db
            .query_row("SELECT v FROM meta WHERE k='floor'", [], |r| r.get::<_, String>(0))
            .optional()?
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        let cache = &mut self.state;
        {
            let mut codes = HashMap::new();
            let mut st = self.db.prepare("SELECT hash, code FROM code")?;
            let mut rows = st.query([])?;
            while let Some(r) = rows.next()? {
                let h: Vec<u8> = r.get(0)?;
                let c: Vec<u8> = r.get(1)?;
                codes.insert(B256::from_slice(&h), Bytecode::new_raw(c.into()));
            }
            let mut st = self.db.prepare("SELECT addr, nonce, balance, code_hash FROM account")?;
            let mut rows = st.query([])?;
            while let Some(r) = rows.next()? {
                let a: Vec<u8> = r.get(0)?;
                let n: i64 = r.get(1)?;
                let b: Vec<u8> = r.get(2)?;
                let ch: Vec<u8> = r.get(3)?;
                let code_hash = B256::from_slice(&ch);
                let info = AccountInfo {
                    balance: U256::from_be_slice(&b),
                    nonce: n as u64,
                    code_hash,
                    code: codes.get(&code_hash).cloned(),
                    ..Default::default()
                };
                cache.insert_account_info(Address::from_slice(&a), info);
            }
            let mut st = self.db.prepare("SELECT addr, key, value FROM slot")?;
            let mut rows = st.query([])?;
            while let Some(r) = rows.next()? {
                let a: Vec<u8> = r.get(0)?;
                let k: Vec<u8> = r.get(1)?;
                let v: Vec<u8> = r.get(2)?;
                let _ = cache.insert_account_storage(
                    Address::from_slice(&a),
                    U256::from_be_slice(&k),
                    U256::from_be_slice(&v),
                );
            }
        }
        // the last 256 block hashes (BLOCKHASH) and the head
        {
            let mut st = self.db.prepare("SELECT num, hash, header FROM block WHERE num > ?1 ORDER BY num")?;
            let mut rows = st.query([head.saturating_sub(256) as i64 - 1])?;
            while let Some(r) = rows.next()? {
                let n: i64 = r.get(0)?;
                let h: Vec<u8> = r.get(1)?;
                let hdr: Vec<u8> = r.get(2)?;
                let hash = B256::from_slice(&h);
                cache.cache.block_hashes.insert(U256::from(n as u64), hash);
                if n as u64 == head {
                    let ts = decode_header(&hdr).timestamp;
                    self.head = HeadInfo { number: head, hash, timestamp: ts };
                }
            }
        }
        // the state-history window
        {
            let mut st = self.db.prepare("SELECT block, data FROM undo ORDER BY block")?;
            let mut rows = st.query([])?;
            while let Some(r) = rows.next()? {
                let n: i64 = r.get(0)?;
                let d: Vec<u8> = r.get(1)?;
                self.history.push_back((n as u64, decode_undo(&d)));
            }
        }
        Ok(())
    }

    pub fn head_number(&self) -> u64 {
        self.head.number
    }
    pub fn chain_id(&self) -> u64 {
        self.cfg.chain_id
    }
    pub fn floor(&self) -> u64 {
        self.floor
    }

    fn next_block_env(&mut self) -> BlockEnv {
        let number = self.head.number + 1;
        let ts = if let Some(t) = self.next_timestamp.take() {
            t
        } else if let Some(p) = self.cfg.pin_time {
            p
        } else {
            ((now_secs() as i64 + self.time_offset) as u64).max(self.head.timestamp)
        };
        BlockEnv {
            number: U256::from(number),
            beneficiary: Address::ZERO,
            timestamp: U256::from(ts),
            gas_limit: self.cfg.block_gas_limit,
            basefee: BASE_FEE,
            difficulty: U256::ZERO,
            prevrandao: Some(keccak256(self.head.hash)),
            blob_excess_gas_and_price: Some(revm::context_interface::block::BlobExcessGasAndPrice::new(0, 1)),
            ..Default::default()
        }
    }

    pub fn set_next_timestamp(&mut self, t: u64) {
        self.next_timestamp = Some(t);
    }
    pub fn increase_time(&mut self, s: i64) {
        self.time_offset += s;
    }

    /// Decode, recover the sender (unless trusted), execute, mine, persist.
    pub fn send_raw(&mut self, raw: &[u8], trusted_from: Option<Address>) -> R<(B256, Value)> {
        let t0 = Instant::now();
        let mut slice = raw;
        let env = TxEnvelope::decode_2718(&mut slice)
            .map_err(|e| RpcErr { code: -32602, message: format!("invalid transaction: {e}"), data: None })?;
        let hash = *env.tx_hash();
        if self.receipt(hash)?.is_some() {
            return err(-32003, "already known");
        }
        let from = match trusted_from {
            Some(f) if self.cfg.trusted => f,
            Some(_) => return err(-32601, "this node is not in trusted sender mode"),
            None => env
                .recover_signer()
                .map_err(|e| RpcErr { code: -32602, message: format!("bad signature: {e}"), data: None })?,
        };
        if let Some(cid) = env.chain_id() {
            if cid != self.cfg.chain_id {
                return err(-32000, format!("chain id {cid}, this node is {}", self.cfg.chain_id));
            }
        }
        let decode_us = us(t0);
        let t1 = Instant::now();
        let txenv = TxEnv {
            tx_type: env.tx_type() as u8,
            caller: from,
            gas_limit: env.gas_limit(),
            gas_price: env.max_fee_per_gas(),
            kind: env.kind(),
            value: env.value(),
            data: env.input().clone(),
            nonce: env.nonce(),
            chain_id: env.chain_id(),
            access_list: env.access_list().cloned().unwrap_or_default(),
            gas_priority_fee: env.max_priority_fee_per_gas(),
            ..Default::default()
        };
        let block = self.next_block_env();
        let res = run(&mut self.state, self.cfg.chain_id, block.clone(), txenv, false).map_err(|e| RpcErr {
            code: -32000,
            message: format!("transaction rejected: {e}"),
            data: None,
        })?;
        // the undo record and the disk delta, read before the commit
        let mut undo = Undo::default();
        let cache = &self.state;
        for (addr, acc) in res.state.iter() {
            if !acc.is_touched() {
                continue;
            }
            let prior = cache.cache.accounts.get(addr);
            undo.accounts.push((*addr, prior.and_then(|p| p.info()).map(|mut i| {
                i.code = None;
                i
            })));
            for (k, s) in acc.changed_storage_slots() {
                undo.slots.push((*addr, *k, s.original_value()));
            }
        }
        let touched: Vec<(Address, bool, bool, Vec<(U256, U256)>)> = res
            .state
            .iter()
            .filter(|(_, a)| a.is_touched())
            .map(|(addr, a)| {
                (
                    *addr,
                    a.is_selfdestructed(),
                    a.is_created(),
                    a.changed_storage_slots().map(|(k, s)| (*k, s.present_value())).collect(),
                )
            })
            .collect();
        let result = res.result;
        self.state.commit(res.state);
        let exec_us = us(t1);

        // ---- the block
        let t2 = Instant::now();
        let number = self.head.number + 1;
        let ts: u64 = block.timestamp.to();
        let (status, gas_used, logs, contract) = match &result {
            ExecutionResult::Success { gas, logs, output, .. } => (
                true,
                gas.tx_gas_used(),
                logs.clone(),
                match output {
                    Output::Create(_, a) => *a,
                    _ => None,
                },
            ),
            ExecutionResult::Revert { gas, .. } => (false, gas.tx_gas_used(), vec![], None),
            ExecutionResult::Halt { gas, .. } => (false, gas.tx_gas_used(), vec![], None),
        };
        let mut bloom = Bloom::default();
        for l in &logs {
            bloom.accrue_log(l);
        }
        let header = Header {
            parent_hash: self.head.hash,
            number,
            timestamp: ts,
            gas_limit: self.cfg.block_gas_limit,
            gas_used,
            base_fee_per_gas: Some(BASE_FEE),
            transactions_root: alloy_consensus::proofs::calculate_transaction_root(&[env.clone()]),
            logs_bloom: bloom,
            mix_hash: keccak256(self.head.hash),
            ..Default::default()
        };
        let bhash = header.hash_slow();
        let receipt = receipt_json(&env, from, hash, number, bhash, ts, status, gas_used, contract, &logs);
        let mut meta = Vec::with_capacity(49);
        meta.extend_from_slice(from.as_slice());
        meta.push(status as u8);
        meta.extend_from_slice(&gas_used.to_be_bytes());
        meta.extend_from_slice(contract.unwrap_or(Address::ZERO).as_slice());

        // ---- persist: one SQLite transaction with what this block changed
        let txn = self.db.transaction()?;
        {
            let cache = &self.state;
            let mut up_acc = txn.prepare_cached(
                "INSERT OR REPLACE INTO account(addr,nonce,balance,code_hash) VALUES(?1,?2,?3,?4)",
            )?;
            let mut up_slot = txn.prepare_cached("INSERT OR REPLACE INTO slot(addr,key,value) VALUES(?1,?2,?3)")?;
            let mut del_slot = txn.prepare_cached("DELETE FROM slot WHERE addr=?1 AND key=?2")?;
            for (addr, destroyed, created, slots) in &touched {
                if *destroyed || *created {
                    txn.prepare_cached("DELETE FROM slot WHERE addr=?1")?.execute( [addr.as_slice()])?;
                }
                if *destroyed {
                    txn.prepare_cached("DELETE FROM account WHERE addr=?1")?.execute( [addr.as_slice()])?;
                    continue;
                }
                if let Some(acc) = cache.cache.accounts.get(addr) {
                    let i = &acc.info;
                    up_acc.execute(params![
                        addr.as_slice(),
                        i.nonce as i64,
                        i.balance.to_be_bytes::<32>().as_slice(),
                        i.code_hash.as_slice()
                    ])?;
                    if *created && i.code_hash != KECCAK_EMPTY {
                        if let Some(code) = cache.cache.contracts.get(&i.code_hash) {
                            txn.prepare_cached("INSERT OR IGNORE INTO code(hash,code) VALUES(?1,?2)")?.execute(
                                params![i.code_hash.as_slice(), code.original_bytes().as_ref()],
                            )?;
                        }
                    }
                }
                for (k, v) in slots {
                    if v.is_zero() {
                        del_slot.execute(params![addr.as_slice(), k.to_be_bytes::<32>().as_slice()])?;
                    } else {
                        up_slot.execute(params![
                            addr.as_slice(),
                            k.to_be_bytes::<32>().as_slice(),
                            v.to_be_bytes::<32>().as_slice()
                        ])?;
                    }
                }
            }
            txn.prepare_cached("INSERT INTO block(num,hash,header,logs,txs,size) VALUES(?1,?2,?3,?4,?5,?6)")?.execute(
                params![number as i64, bhash.as_slice(), alloy_rlp::encode(&header), encode_logs(&logs), hash.as_slice(), raw.len() as i64],
            )?;
            txn.prepare_cached("INSERT INTO tx(hash,block,raw,meta) VALUES(?1,?2,?3,?4)")?.execute(
                params![hash.as_slice(), number as i64, raw, meta],
            )?;
            txn.prepare_cached("INSERT OR REPLACE INTO undo(block,data) VALUES(?1,?2)")?.execute(
                params![number as i64, encode_undo(&undo)],
            )?;
            if number > self.cfg.history {
                txn.prepare_cached("DELETE FROM undo WHERE block <= ?1")?.execute( [(number - self.cfg.history) as i64])?;
            }
            txn.prepare_cached("INSERT OR REPLACE INTO meta(k,v) VALUES('head', ?1)")?.execute( [number.to_string()])?;
            if let Some(keep) = self.cfg.keep_blocks {
                // prune by the hundred, so the delete is amortised
                if number > keep && (number - keep) >= self.floor + 100 {
                    let floor = number - keep;
                    txn.prepare_cached("DELETE FROM tx WHERE block < ?1")?.execute( [floor as i64])?;
                    txn.prepare_cached("DELETE FROM block WHERE num < ?1")?.execute( [floor as i64])?;
                    txn.prepare_cached("INSERT OR REPLACE INTO meta(k,v) VALUES('floor', ?1)")?.execute( [floor.to_string()])?;
                    self.floor = floor;
                }
            }
        }
        txn.commit()?;
        let persist_us = us(t2);

        self.history.push_back((number, undo));
        while self.history.len() as u64 > self.cfg.history {
            self.history.pop_front();
        }
        self.head = HeadInfo { number, hash: bhash, timestamp: ts };
        announce_head(number);
        let bh = &mut self.state.cache.block_hashes;
        bh.insert(U256::from(number), bhash);
        if number > 256 {
            bh.remove(&U256::from(number - 257));
        }
        let total_us = us(t0);
        self.last = MineTiming { decode_us, exec_us, persist_us, total_us };
        self.mined += 1;
        self.sum.decode_us += decode_us;
        self.sum.exec_us += exec_us;
        self.sum.persist_us += persist_us;
        self.sum.total_us += total_us;
        Ok((hash, receipt))
    }

    /// Which block a state read is for: None = the head; Some(k) inside the window.
    pub fn resolve_state_block(&self, tag: Option<&Value>) -> R<Option<u64>> {
        let n = match tag {
            None => return Ok(None),
            Some(v) => self.resolve_tag(v)?,
        };
        if n >= self.head.number {
            return Ok(None);
        }
        let lowest = self.history.front().map(|(b, _)| *b).unwrap_or(u64::MAX);
        // state at block n needs the undo records of blocks n+1 ..= head
        if n + 1 < lowest {
            return err(-32000, format!("historical state not available for block {n} (window starts at {})", lowest.saturating_sub(1)));
        }
        Ok(Some(n))
    }

    pub fn resolve_tag(&self, v: &Value) -> R<u64> {
        match v.as_str() {
            Some("latest") | Some("pending") | Some("safe") | Some("finalized") => Ok(self.head.number),
            Some("earliest") => Ok(0),
            Some(s) => q_u64(&Value::String(s.into())).map_err(|e| RpcErr { code: -32602, message: e, data: None }),
            None => {
                if let Some(o) = v.as_object() {
                    if let Some(n) = o.get("blockNumber") {
                        return self.resolve_tag(n);
                    }
                    if let Some(h) = o.get("blockHash") {
                        let h = p_b256(h.as_str().unwrap_or("")).map_err(|e| RpcErr { code: -32602, message: e, data: None })?;
                        return self.block_number_by_hash(h)?.ok_or(RpcErr { code: -32001, message: "unknown block".into(), data: None });
                    }
                }
                q_u64(v).map_err(|e| RpcErr { code: -32602, message: e, data: None })
            }
        }
    }

    fn overlay(&self, k: u64) -> (HashMap<Address, Option<AccountInfo>>, HashMap<(Address, U256), U256>) {
        let mut accounts = HashMap::new();
        let mut slots = HashMap::new();
        for (b, u) in self.history.iter().rev() {
            if *b <= k {
                break;
            }
            for (a, i) in &u.accounts {
                accounts.insert(*a, i.clone());
            }
            for (a, s, v) in &u.slots {
                slots.insert((*a, *s), *v);
            }
        }
        (accounts, slots)
    }

    /// A pure read: `eth_call` / `eth_estimateGas` run (never committed).
    pub fn call(&mut self, req: &Value, at: Option<u64>, gas_override: Option<u64>) -> R<(bool, u64, Bytes)> {
        let from = req.get("from").and_then(|v| v.as_str()).map(p_addr).transpose().map_err(bad)?.unwrap_or(Address::ZERO);
        let to = req.get("to").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).map(p_addr).transpose().map_err(bad)?;
        let data = req
            .get("data")
            .or_else(|| req.get("input"))
            .and_then(|v| v.as_str())
            .map(p_bytes)
            .transpose()
            .map_err(bad)?
            .unwrap_or_default();
        let value = req.get("value").map(q_u256).transpose().map_err(bad)?.unwrap_or_default();
        let gas = gas_override
            .or(req.get("gas").map(q_u64).transpose().map_err(bad)?)
            .unwrap_or(self.cfg.block_gas_limit);
        let gas_price = req
            .get("gasPrice")
            .or_else(|| req.get("maxFeePerGas"))
            .map(q_u256)
            .transpose()
            .map_err(bad)?
            .map(|v| v.to::<u128>())
            .unwrap_or(0);
        let tx = TxEnv {
            caller: from,
            gas_limit: gas,
            gas_price,
            kind: to.map(TxKind::Call).unwrap_or(TxKind::Create),
            value,
            data,
            nonce: 0,
            chain_id: Some(self.cfg.chain_id),
            ..Default::default()
        };
        let (number, ts) = match at {
            None => (self.head.number, self.head.timestamp),
            Some(k) => (k, self.block_timestamp(k)?.unwrap_or(self.head.timestamp)),
        };
        let block = BlockEnv {
            number: U256::from(number),
            timestamp: U256::from(ts),
            gas_limit: self.cfg.block_gas_limit,
            basefee: BASE_FEE,
            prevrandao: Some(B256::ZERO),
            blob_excess_gas_and_price: Some(revm::context_interface::block::BlobExcessGasAndPrice::new(0, 1)),
            ..Default::default()
        };
        let outcome = if let Some(k) = at {
            let (accounts, slots) = self.overlay(k);
            let hist = HistDb { base: &self.state, accounts, slots };
            let mut evm = Context::mainnet()
                .with_db(WrapDatabaseRef(hist))
                .modify_cfg_chained(|c: &mut CfgEnv| {
                    c.set_spec_and_mainnet_gas_params(SpecId::OSAKA);
                    c.chain_id = self.cfg.chain_id;
                    c.disable_nonce_check = true;
                    c.disable_balance_check = true;
                    c.disable_base_fee = true;
                    c.disable_block_gas_limit = true;
                    c.disable_eip3607 = true;
                    c.tx_gas_limit_cap = Some(u64::MAX);
                })
                .with_block(block)
                .build_mainnet();
            evm.transact(tx).map(|r| r.result).map_err(|e| format!("{e:?}"))
        } else {
            run(&mut self.state, self.cfg.chain_id, block, tx, true).map(|r| r.result).map_err(|e| e)
        };
        match outcome {
            Ok(ExecutionResult::Success { gas, output, .. }) => Ok((true, gas.tx_gas_used(), output.into_data())),
            Ok(ExecutionResult::Revert { gas, output, .. }) => Ok((false, gas.tx_gas_used(), output)),
            Ok(ExecutionResult::Halt { gas, reason, .. }) => {
                let _ = reason;
                Ok((false, gas.tx_gas_used(), Bytes::new()))
            }
            Err(e) => err(-32000, e),
        }
    }

    /// geth's search: the smallest gas limit at which the request succeeds.
    pub fn estimate_gas(&mut self, req: &Value, at: Option<u64>) -> R<u64> {
        let cap = req.get("gas").map(q_u64).transpose().map_err(bad)?.unwrap_or(self.cfg.block_gas_limit).min(16_777_216);
        let (ok, used, out) = self.call(req, at, Some(cap))?;
        if !ok {
            return Err(RpcErr { code: 3, message: "execution reverted".into(), data: Some(h_bytes(&out)) });
        }
        let (mut lo, mut hi) = (used.saturating_sub(1), cap);
        // fast path: a limit of used * 64/63 + a margin usually suffices
        let guess = (used * 64 / 63 + 5_000).min(cap);
        if self.call(req, at, Some(guess))?.0 {
            hi = guess;
        }
        while lo + 1 < hi {
            let mid = (lo + hi) / 2;
            if self.call(req, at, Some(mid))?.0 {
                hi = mid;
            } else {
                lo = mid;
            }
        }
        Ok(hi)
    }

    pub fn account(&self, addr: Address, at: Option<u64>) -> AccountInfo {
        if let Some(k) = at {
            let (accounts, _) = self.overlay(k);
            if let Some(i) = accounts.get(&addr) {
                return i.clone().unwrap_or_default();
            }
        }
        self.state
            .cache
            .accounts
            .get(&addr)
            .and_then(|a| a.info())
            .unwrap_or_default()
    }

    pub fn storage_at(&self, addr: Address, key: U256, at: Option<u64>) -> U256 {
        if let Some(k) = at {
            let (_, slots) = self.overlay(k);
            if let Some(v) = slots.get(&(addr, key)) {
                return *v;
            }
        }
        self.state
            .cache
            .accounts
            .get(&addr)
            .and_then(|a| a.storage.get(&key).copied())
            .unwrap_or_default()
    }

    pub fn code(&self, addr: Address) -> Bytes {
        let db = &self.state;
        db.cache
            .accounts
            .get(&addr)
            .and_then(|a| a.info.code.clone().or_else(|| db.cache.contracts.get(&a.info.code_hash).cloned()))
            .map(|c| c.original_bytes())
            .unwrap_or_default()
    }

    pub fn set_balance(&mut self, addr: Address, bal: U256) -> R<()> {
        let db = &mut self.state;
        let mut info = db.cache.accounts.get(&addr).and_then(|a| a.info()).unwrap_or_default();
        info.balance = bal;
        db.insert_account_info(addr, info.clone());
        self.db.execute(
            "INSERT OR REPLACE INTO account(addr,nonce,balance,code_hash) VALUES(?1,?2,?3,?4)",
            params![addr.as_slice(), info.nonce as i64, bal.to_be_bytes::<32>().as_slice(), info.code_hash.as_slice()],
        )?;
        Ok(())
    }

    fn block_timestamp(&self, n: u64) -> R<Option<u64>> {
        Ok(self.block_row(n)?.map(|b| b.header.timestamp))
    }

    fn block_row(&self, n: u64) -> R<Option<BlockRow>> {
        Ok(self
            .db
            .prepare_cached("SELECT hash, header, logs, txs, size FROM block WHERE num=?1")?
            .query_row([n as i64], |r| {
                Ok(BlockRow {
                    hash: B256::from_slice(&r.get::<_, Vec<u8>>(0)?),
                    header: decode_header(&r.get::<_, Vec<u8>>(1)?),
                    logs: r.get(2)?,
                    txs: r.get::<_, Vec<u8>>(3)?.chunks(32).map(B256::from_slice).collect(),
                    size: r.get::<_, i64>(4)? as u64,
                })
            })
            .optional()?)
    }

    pub fn block_number_by_hash(&self, h: B256) -> R<Option<u64>> {
        Ok(self
            .db
            .query_row("SELECT num FROM block WHERE hash=?1", [h.as_slice()], |r| r.get::<_, i64>(0))
            .optional()?
            .map(|n| n as u64))
    }

    pub fn block_json(&self, n: u64, full: bool) -> R<Option<Value>> {
        let Some(b) = self.block_row(n)? else { return Ok(None) };
        let mut h = header_json(&b.header, b.hash, &b.txs, b.size as usize);
        if full {
            let mut txs = Vec::new();
            for t in &b.txs {
                if let Some(v) = self.transaction(*t)? {
                    txs.push(v);
                }
            }
            h["transactions"] = Value::Array(txs);
        }
        Ok(Some(h))
    }

    fn tx_row(&self, h: B256) -> R<Option<(u64, TxEnvelope, Vec<u8>)>> {
        let row: Option<(i64, Vec<u8>, Vec<u8>)> = self
            .db
            .prepare_cached("SELECT block, raw, meta FROM tx WHERE hash=?1")?
            .query_row([h.as_slice()], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .optional()?;
        Ok(row.map(|(n, raw, meta)| (n as u64, TxEnvelope::decode_2718(&mut raw.as_slice()).expect("stored tx decodes"), meta)))
    }

    pub fn receipt(&self, h: B256) -> R<Option<Value>> {
        let Some((n, env, meta)) = self.tx_row(h)? else { return Ok(None) };
        let Some(b) = self.block_row(n)? else { return Ok(None) };
        let from = Address::from_slice(&meta[0..20]);
        let status = meta[20] == 1;
        let gas_used = u64::from_be_bytes(meta[21..29].try_into().unwrap());
        let c = Address::from_slice(&meta[29..49]);
        let contract = if c == Address::ZERO { None } else { Some(c) };
        Ok(Some(receipt_json(&env, from, h, n, b.hash, b.header.timestamp, status, gas_used, contract, &decode_logs(&b.logs))))
    }

    pub fn transaction(&self, h: B256) -> R<Option<Value>> {
        let Some((n, env, meta)) = self.tx_row(h)? else { return Ok(None) };
        let bhash = self.block_row(n)?.map(|b| b.hash).unwrap_or_default();
        Ok(Some(tx_json(&env, Address::from_slice(&meta[0..20]), h, Some((n, bhash)))))
    }

    /// `eth_getLogs`: a range below the pruning floor is REFUSED, never answered short.
    pub fn logs(&self, filter: &Value) -> R<Vec<Value>> {
        let (from, to) = if let Some(h) = filter.get("blockHash").and_then(|v| v.as_str()) {
            let h = p_b256(h).map_err(bad)?;
            match self.block_number_by_hash(h)? {
                Some(n) => (n, n),
                None => return err(-32001, "unknown block"),
            }
        } else {
            let f = filter.get("fromBlock").map(|v| self.resolve_tag(v)).transpose()?.unwrap_or(self.head.number);
            let t = filter.get("toBlock").map(|v| self.resolve_tag(v)).transpose()?.unwrap_or(self.head.number);
            (f, t.min(self.head.number))
        };
        if from < self.floor && from <= to {
            return err(-32000, format!("blocks below {} were pruned: this node cannot answer from block {from}", self.floor));
        }
        let addrs: Vec<String> = match filter.get("address") {
            Some(Value::String(s)) => vec![s.to_lowercase()],
            Some(Value::Array(a)) => a.iter().filter_map(|x| x.as_str()).map(|s| s.to_lowercase()).collect(),
            _ => vec![],
        };
        let topics: Vec<Option<Vec<String>>> = match filter.get("topics") {
            Some(Value::Array(a)) => a
                .iter()
                .map(|t| match t {
                    Value::Null => None,
                    Value::String(s) => Some(vec![s.to_lowercase()]),
                    Value::Array(xs) => Some(xs.iter().filter_map(|x| x.as_str()).map(|s| s.to_lowercase()).collect()),
                    _ => None,
                })
                .collect(),
            _ => vec![],
        };
        let mut out = Vec::new();
        let mut st = self.db.prepare_cached(
            "SELECT b.num, b.hash, b.header, b.logs, b.txs FROM block b WHERE b.num >= ?1 AND b.num <= ?2 AND length(b.logs) > 0 ORDER BY b.num",
        )?;
        let mut rows = st.query([from as i64, to as i64])?;
        while let Some(r) = rows.next()? {
            let n = r.get::<_, i64>(0)? as u64;
            let bhash = B256::from_slice(&r.get::<_, Vec<u8>>(1)?);
            let ts = decode_header(&r.get::<_, Vec<u8>>(2)?).timestamp;
            let logs = decode_logs(&r.get::<_, Vec<u8>>(3)?);
            let txs: Vec<u8> = r.get(4)?;
            let txh = B256::from_slice(&txs[0..32]);
            for (i, l) in logs.iter().enumerate() {
                let addr = h_addr(&l.address);
                if !addrs.is_empty() && !addrs.iter().any(|a| *a == addr) {
                    continue;
                }
                let lt: Vec<String> = l.topics().iter().map(h_b256).collect();
                let ok = topics.iter().enumerate().all(|(i, want)| match want {
                    None => true,
                    Some(w) => lt.get(i).map(|x| w.iter().any(|y| y == x)).unwrap_or(false),
                });
                if ok {
                    out.push(log_json(l, n, ts, bhash, txh, 0, i as u64));
                }
            }
        }
        Ok(out)
    }

    /// Bytes of the database file and of its WAL, apart.
    pub fn file_bytes(&self) -> (u64, u64) {
        let f = |suffix: &str| std::fs::metadata(format!("{}{}", self.path.display(), suffix)).map(|m| m.len()).unwrap_or(0);
        (f(""), f("-wal"))
    }

    /// Bytes on disk: the database file plus its WAL.
    pub fn disk_bytes(&self) -> u64 {
        let mut total = 0;
        for suffix in ["", "-wal", "-shm"] {
            let p = PathBuf::from(format!("{}{}", self.path.display(), suffix));
            total += std::fs::metadata(&p).map(|m| m.len()).unwrap_or(0);
        }
        total
    }

    pub fn checkpoint(&self) -> R<()> {
        self.db.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")?;
        Ok(())
    }

    /// A hash of the whole state, to compare a world before and after a reload.
    pub fn state_hash(&self) -> B256 {
        let db = &self.state;
        let mut keys: Vec<&Address> = db.cache.accounts.keys().collect();
        keys.sort();
        let mut buf = Vec::new();
        for a in keys {
            let acc = &db.cache.accounts[a];
            let Some(info) = acc.info() else { continue };
            if info.is_empty() && acc.storage.values().all(|v| v.is_zero()) {
                continue;
            }
            buf.extend_from_slice(a.as_slice());
            buf.extend_from_slice(&info.nonce.to_be_bytes());
            buf.extend_from_slice(&info.balance.to_be_bytes::<32>());
            buf.extend_from_slice(info.code_hash.as_slice());
            let mut slots: Vec<(&U256, &U256)> = acc.storage.iter().filter(|(_, v)| !v.is_zero()).collect();
            slots.sort();
            for (k, v) in slots {
                buf.extend_from_slice(&k.to_be_bytes::<32>());
                buf.extend_from_slice(&v.to_be_bytes::<32>());
            }
        }
        keccak256(&buf)
    }

    pub fn state_counts(&self) -> (usize, usize) {
        let db = &self.state;
        let accounts = db.cache.accounts.len();
        let slots = db.cache.accounts.values().map(|a| a.storage.len()).sum();
        (accounts, slots)
    }

    pub fn head_json(&self) -> Value {
        json!({"number": self.head.number, "hash": h_b256(&self.head.hash), "timestamp": self.head.timestamp})
    }
}

fn bad(e: String) -> RpcErr {
    RpcErr { code: -32602, message: e, data: None }
}

/// The state at a block of the history window: the head's state with the undo
/// records of every later block laid over it.
struct HistDb<'a> {
    base: &'a CacheDB<EmptyDB>,
    accounts: HashMap<Address, Option<AccountInfo>>,
    slots: HashMap<(Address, U256), U256>,
}

impl DatabaseRef for HistDb<'_> {
    type Error = <CacheDB<EmptyDB> as DatabaseRef>::Error;
    fn basic_ref(&self, address: Address) -> Result<Option<AccountInfo>, Self::Error> {
        if let Some(i) = self.accounts.get(&address) {
            return Ok(i.clone().map(|mut i| {
                if i.code_hash != KECCAK_EMPTY {
                    i.code = self.base.cache.contracts.get(&i.code_hash).cloned();
                }
                i
            }));
        }
        self.base.basic_ref(address)
    }
    fn code_by_hash_ref(&self, code_hash: B256) -> Result<Bytecode, Self::Error> {
        self.base.code_by_hash_ref(code_hash)
    }
    fn storage_ref(&self, address: Address, index: U256) -> Result<U256, Self::Error> {
        if let Some(v) = self.slots.get(&(address, index)) {
            return Ok(*v);
        }
        self.base.storage_ref(address, index)
    }
    fn block_hash_ref(&self, number: u64) -> Result<B256, Self::Error> {
        self.base.block_hash_ref(number)
    }
}

fn encode_undo(u: &Undo) -> Vec<u8> {
    let mut b = Vec::new();
    b.extend_from_slice(&(u.accounts.len() as u32).to_le_bytes());
    for (a, i) in &u.accounts {
        b.extend_from_slice(a.as_slice());
        match i {
            None => b.push(0),
            Some(i) => {
                b.push(1);
                b.extend_from_slice(&i.nonce.to_le_bytes());
                b.extend_from_slice(&i.balance.to_be_bytes::<32>());
                b.extend_from_slice(i.code_hash.as_slice());
            }
        }
    }
    b.extend_from_slice(&(u.slots.len() as u32).to_le_bytes());
    for (a, k, v) in &u.slots {
        b.extend_from_slice(a.as_slice());
        b.extend_from_slice(&k.to_be_bytes::<32>());
        b.extend_from_slice(&v.to_be_bytes::<32>());
    }
    b
}

fn decode_undo(b: &[u8]) -> Undo {
    let mut u = Undo::default();
    let mut o = 0;
    let rd = |o: &mut usize, n: usize| {
        let s = &b[*o..*o + n];
        *o += n;
        s
    };
    let n = u32::from_le_bytes(rd(&mut o, 4).try_into().unwrap());
    for _ in 0..n {
        let a = Address::from_slice(rd(&mut o, 20));
        let tag = rd(&mut o, 1)[0];
        if tag == 0 {
            u.accounts.push((a, None));
        } else {
            let nonce = u64::from_le_bytes(rd(&mut o, 8).try_into().unwrap());
            let balance = U256::from_be_slice(rd(&mut o, 32));
            let code_hash = B256::from_slice(rd(&mut o, 32));
            u.accounts.push((a, Some(AccountInfo { nonce, balance, code_hash, ..Default::default() })));
        }
    }
    let n = u32::from_le_bytes(rd(&mut o, 4).try_into().unwrap());
    for _ in 0..n {
        let a = Address::from_slice(rd(&mut o, 20));
        let k = U256::from_be_slice(rd(&mut o, 32));
        let v = U256::from_be_slice(rd(&mut o, 32));
        u.slots.push((a, k, v));
    }
    u
}

fn header_json(h: &Header, hash: B256, txs: &[B256], size: usize) -> Value {
    json!({
        "number": q(h.number),
        "hash": h_b256(&hash),
        "parentHash": h_b256(&h.parent_hash),
        "nonce": "0x0000000000000000",
        "sha3Uncles": h_b256(&h.ommers_hash),
        "logsBloom": h_bytes(h.logs_bloom.as_slice()),
        "transactionsRoot": h_b256(&h.transactions_root),
        "stateRoot": h_b256(&h.state_root),
        "receiptsRoot": h_b256(&h.receipts_root),
        "miner": h_addr(&h.beneficiary),
        "difficulty": "0x0",
        "totalDifficulty": "0x0",
        "extraData": "0x",
        "size": q(size as u64 + 540),
        "gasLimit": q(h.gas_limit),
        "gasUsed": q(h.gas_used),
        "timestamp": q(h.timestamp),
        "transactions": txs.iter().map(h_b256).collect::<Vec<_>>(),
        "uncles": [],
        "baseFeePerGas": q(h.base_fee_per_gas.unwrap_or(0)),
        "mixHash": h_b256(&h.mix_hash),
    })
}

fn log_json(l: &Log, number: u64, ts: u64, bhash: B256, txhash: B256, txi: u64, li: u64) -> Value {
    json!({
        "address": h_addr(&l.address),
        "topics": l.topics().iter().map(h_b256).collect::<Vec<_>>(),
        "data": h_bytes(&l.data.data),
        "blockNumber": q(number),
        "blockHash": h_b256(&bhash),
        "blockTimestamp": q(ts),
        "transactionHash": h_b256(&txhash),
        "transactionIndex": q(txi),
        "logIndex": q(li),
        "removed": false,
    })
}

pub fn tx_json(env: &TxEnvelope, from: Address, hash: B256, at: Option<(u64, B256)>) -> Value {
    let to = match env.kind() {
        TxKind::Call(a) => Value::String(h_addr(&a)),
        TxKind::Create => Value::Null,
    };
    let sig = env.signature();
    let mut v = json!({
        "hash": h_b256(&hash),
        "from": h_addr(&from),
        "to": to,
        "nonce": q(env.nonce()),
        "gas": q(env.gas_limit()),
        "value": q(env.value()),
        "input": h_bytes(env.input()),
        "type": q(env.tx_type() as u64),
        "chainId": env.chain_id().map(|c| Value::String(q(c))).unwrap_or(Value::Null),
        "r": q(sig.r()),
        "s": q(sig.s()),
        "v": q(sig.v() as u64),
        "yParity": q(sig.v() as u64),
        "blockNumber": at.map(|(n, _)| Value::String(q(n))).unwrap_or(Value::Null),
        "blockHash": at.map(|(_, h)| Value::String(h_b256(&h))).unwrap_or(Value::Null),
        "transactionIndex": at.map(|_| Value::String("0x0".into())).unwrap_or(Value::Null),
    });
    match env.max_priority_fee_per_gas() {
        Some(tip) => {
            v["maxFeePerGas"] = Value::String(q(env.max_fee_per_gas()));
            v["maxPriorityFeePerGas"] = Value::String(q(tip));
            v["gasPrice"] = Value::String(q((BASE_FEE as u128 + tip).min(env.max_fee_per_gas())));
        }
        None => {
            v["gasPrice"] = Value::String(q(env.max_fee_per_gas()));
        }
    }
    let _ = env.encoded_2718();
    v
}

struct BlockRow {
    hash: B256,
    header: Header,
    logs: Vec<u8>,
    txs: Vec<B256>,
    size: u64,
}

fn decode_header(b: &[u8]) -> Header {
    <Header as alloy_rlp::Decodable>::decode(&mut &b[..]).expect("stored header decodes")
}

/// Logs, compact: per log the address, the topic count, the topics, the data length and the data.
fn encode_logs(logs: &[Log]) -> Vec<u8> {
    let mut b = Vec::new();
    for l in logs {
        b.extend_from_slice(l.address.as_slice());
        b.push(l.topics().len() as u8);
        for t in l.topics() {
            b.extend_from_slice(t.as_slice());
        }
        b.extend_from_slice(&(l.data.data.len() as u32).to_le_bytes());
        b.extend_from_slice(&l.data.data);
    }
    b
}

fn decode_logs(b: &[u8]) -> Vec<Log> {
    let mut out = Vec::new();
    let mut o = 0;
    while o < b.len() {
        let address = Address::from_slice(&b[o..o + 20]);
        o += 20;
        let n = b[o] as usize;
        o += 1;
        let topics: Vec<B256> = (0..n).map(|i| B256::from_slice(&b[o + i * 32..o + i * 32 + 32])).collect();
        o += n * 32;
        let len = u32::from_le_bytes(b[o..o + 4].try_into().unwrap()) as usize;
        o += 4;
        let data = Bytes::copy_from_slice(&b[o..o + len]);
        o += len;
        out.push(Log::new_unchecked(address, topics, data));
    }
    out
}

#[allow(clippy::too_many_arguments)]
fn receipt_json(env: &TxEnvelope, from: Address, hash: B256, number: u64, bhash: B256, ts: u64, status: bool, gas_used: u64, contract: Option<Address>, logs: &[Log]) -> Value {
    let mut bloom = Bloom::default();
    for l in logs {
        bloom.accrue_log(l);
    }
    let effective: u128 = match env.max_priority_fee_per_gas() {
        Some(tip) => (BASE_FEE as u128 + tip).min(env.max_fee_per_gas()),
        None => env.max_fee_per_gas(),
    };
    let to = match env.kind() {
        TxKind::Call(a) => Value::String(h_addr(&a)),
        TxKind::Create => Value::Null,
    };
    json!({
        "transactionHash": h_b256(&hash),
        "transactionIndex": "0x0",
        "blockHash": h_b256(&bhash),
        "blockNumber": q(number),
        "from": h_addr(&from),
        "to": to,
        "cumulativeGasUsed": q(gas_used),
        "gasUsed": q(gas_used),
        "effectiveGasPrice": q(effective),
        "contractAddress": contract.map(|a| Value::String(h_addr(&a))).unwrap_or(Value::Null),
        "logs": logs.iter().enumerate().map(|(i, l)| log_json(l, number, ts, bhash, hash, 0, i as u64)).collect::<Vec<_>>(),
        "logsBloom": h_bytes(bloom.as_slice()),
        "status": if status { "0x1" } else { "0x0" },
        "type": q(env.tx_type() as u64),
        "blobGasUsed": "0x0",
    })
}

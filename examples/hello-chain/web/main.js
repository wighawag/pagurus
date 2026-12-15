// The sample: find the shell, reach the evm-chain module over its WebSocket,
// measure a request, deploy a tiny counter contract and call it. In a plain
// browser it says it needs the shell. Everything it finds is also logged as
// one line (`PAGURUS_HELLO_RESULT {...}`) so an unattended run can read it
// from the app's output.

const facts = document.getElementById('facts');
const logEl = document.getElementById('log');
const again = document.getElementById('again');
const log = (...a) => {
	logEl.textContent += a.join(' ') + '\n';
	console.log(...a);
};
const fact = (k, v) => {
	const tr = document.createElement('tr');
	tr.innerHTML = `<td>${k}</td><td>${v}</td>`;
	facts.append(tr);
};

// the trusted sender (the world is opened with `trusted: true` in pagurus.json,
// so transactions need no real signature: a demo without a wallet library)
const SENDER = '0x00000000000000000000000000000000000000aa';
// a counter: every call adds one to slot 0 and returns it (18 bytes of
// runtime code behind 11 bytes of constructor)
const COUNTER_INIT = '0x601280600b6000396000f3' + '600054600101806000556000526020' + '6000f3';

async function main() {
	const inShell = new URLSearchParams(location.search).has('pagurus') || sessionStorage.getItem('pagurus_token');
	if (!inShell) {
		fact('shell', 'none: open this page in the pagurus app (examples/hello-chain/README.md)');
		return;
	}
	const pg = await import('/__pagurus/client.js');
	const s = pg.shell();
	const m = await pg.manifest();
	const result = {platform: s.platform, bootMs: Number(new URLSearchParams(location.search).get('pagurus_boot_ms'))};
	fact('platform', s.platform);
	fact('app', `${m.app.name} ${m.app.version} (web ${m.app.webVersion})`);
	fact('modules', Object.entries(m.modules).map(([id, x]) => `${id}: ${x.status}`).join(', '));
	fact('shell boot', `${result.bootMs} ms`);

	const chain = await pg.connectJsonRpc(await pg.moduleEndpoint('chain', 'ws'));
	const http = pg.httpJsonRpc(await pg.moduleEndpoint('chain', 'rpc'));
	const chainId = parseInt(await chain.request({method: 'eth_chainId'}), 16);
	const head = parseInt(await chain.request({method: 'eth_blockNumber'}), 16);
	result.chainId = chainId;
	result.headAtStart = head;
	fact('chain', `id ${chainId}, head at start ${head} (persisted: it grows across launches)`);

	result.wsMeanMs = await mean(300, () => chain.request({method: 'eth_chainId'}));
	result.httpMeanMs = await mean(100, () => http.request({method: 'eth_chainId'}));
	fact('eth_chainId', `WebSocket ${result.wsMeanMs.toFixed(2)} ms, HTTP ${result.httpMeanMs.toFixed(2)} ms (mean, sequential)`);

	// deploy the counter, then call it ten times
	const send = async (to, data) => {
		const nonce = await chain.request({method: 'eth_getTransactionCount', params: [SENDER, 'latest']});
		const raw = legacyTx({nonce, gasPrice: 1_000_000_000n, gas: 200_000n, to, value: 0n, data});
		return chain.request({method: 'evm_sendRawTransactionSyncAs', params: [raw, SENDER]});
	};
	const deployed = await send(null, COUNTER_INIT);
	const counter = deployed.contractAddress;
	log('counter deployed at', counter, 'in block', parseInt(deployed.blockNumber, 16));
	result.txMeanMs = await mean(10, async () => {
		const r = await send(counter, '0x');
		if (r.status !== '0x1') throw new Error('increment failed');
	});
	const slot = BigInt(await chain.request({method: 'eth_getStorageAt', params: [counter, '0x0', 'latest']}));
	result.counter = Number(slot);
	fact('transactions', `10 increments, ${result.txMeanMs.toFixed(2)} ms each (nonce read + send, mined and persisted); counter = ${slot}`);
	result.headAtEnd = parseInt(await chain.request({method: 'eth_blockNumber'}), 16);
	result.ok = result.counter === 10 && result.headAtEnd === head + 11;
	fact('result', result.ok ? 'ok' : 'UNEXPECTED');
	console.log('PAGURUS_HELLO_RESULT ' + JSON.stringify(result));
	chain.close();
	again.hidden = false;
}

// a mean over n sequential calls (WebKit rounds performance.now() to the
// millisecond, so one call cannot be timed)
async function mean(n, f) {
	const a = performance.now();
	for (let i = 0; i < n; i++) await f();
	return (performance.now() - a) / n;
}

// --- a legacy transaction, RLP-encoded, with a placeholder signature (the
// node is in trusted-sender mode, so it is not checked)
function legacyTx({nonce, gasPrice, gas, to, value, data}) {
	const fields = [int(nonce), int(gasPrice), int(gas), to ? bytes(to) : new Uint8Array(), int(value), bytes(data), int(27), int(1), int(1)];
	return '0x' + [...rlp(fields)].map((b) => b.toString(16).padStart(2, '0')).join('');
}
function bytes(hex) {
	let h = hex.replace(/^0x/, '');
	if (h.length % 2) h = '0' + h;
	return Uint8Array.from(h.match(/../g) ?? [], (x) => parseInt(x, 16));
}
function int(n) {
	const v = BigInt(n);
	return v === 0n ? new Uint8Array() : bytes(v.toString(16));
}
function concat(...parts) {
	const out = new Uint8Array(parts.reduce((s, p) => s + p.length, 0));
	let o = 0;
	for (const p of parts) {
		out.set(p, o);
		o += p.length;
	}
	return out;
}
function prefix(len, offset) {
	if (len < 56) return Uint8Array.of(offset + len);
	const l = int(len);
	return concat(Uint8Array.of(offset + 55 + l.length), l);
}
function rlp(x) {
	if (x instanceof Uint8Array) return x.length === 1 && x[0] < 0x80 ? x : concat(prefix(x.length, 0x80), x);
	const payload = concat(...x.map(rlp));
	return concat(prefix(payload.length, 0xc0), payload);
}

again.onclick = () => {
	facts.textContent = '';
	logEl.textContent = '';
	again.hidden = true;
	main().catch(fail);
};
const fail = (e) => {
	log('error:', e?.message ?? e);
	console.log('PAGURUS_HELLO_RESULT ' + JSON.stringify({ok: false, error: String(e?.message ?? e)}));
};
main().catch(fail);

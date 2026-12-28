// Added to a web build by run.mjs: says what the page finds in the app, to the
// test's server. Never says the token.
const PORT = 18970;
const page = crypto.getRandomValues(new Uint32Array(1))[0].toString(16);
const send = (event, data = {}) =>
	fetch(`http://127.0.0.1:${PORT}/`, {method: 'POST', mode: 'no-cors', body: JSON.stringify({event, page, ...data})}).catch(() => {});

addEventListener('error', (e) => send('error', {message: String(e.message)}));
addEventListener('unhandledrejection', (e) => send('error', {message: String(e.reason)}));
const log = console.log;
console.log = (...a) => {
	log(...a);
	if (String(a[0]).startsWith('PAGURUS_')) send('console', {message: String(a[0])});
};

// one more at each launch, in each kind of storage
async function counted() {
	const local = Number(localStorage.getItem('pagurus-e2e') ?? 0) + 1;
	localStorage.setItem('pagurus-e2e', local);
	const db = await new Promise((resolve, reject) => {
		const r = indexedDB.open('pagurus-e2e', 1);
		r.onupgradeneeded = () => r.result.createObjectStore('s');
		r.onsuccess = () => resolve(r.result);
		r.onerror = () => reject(r.error);
	});
	const indexed = await new Promise((resolve, reject) => {
		const tx = db.transaction('s', 'readwrite');
		const store = tx.objectStore('s');
		let n;
		store.get('n').onsuccess = (e) => store.put((n = (e.target.result ?? 0) + 1), 'n');
		tx.oncomplete = () => resolve(n);
		tx.onerror = () => reject(tx.error);
	});
	db.close();
	return {local, indexed};
}

const token = new URLSearchParams(location.search).get('pagurus_token');

async function shellAnswers() {
	const r = await fetch('/__pagurus/manifest.json', {headers: {authorization: `Bearer ${token}`}});
	return r.ok ? r.json() : {status: r.status};
}

async function load() {
	const manifest = await shellAnswers();
	const {local, indexed} = await counted();
	const gl = document.createElement('canvas').getContext('webgl2');
	send('load', {
		platform: new URLSearchParams(location.search).get('pagurus'),
		origin: location.origin,
		path: location.pathname,
		title: document.title,
		text: document.body.innerText.slice(0, 300),
		size: [innerWidth, innerHeight, devicePixelRatio],
		local,
		indexed,
		manifest,
		// what a game or a wallet needs of the origin
		can: {
			secureContext: isSecureContext,
			subtle: !!crypto.subtle,
			webgl2: !!gl,
			wasm: typeof WebAssembly === 'object',
			audio: typeof AudioContext === 'function',
			opfs: !!navigator.storage?.getDirectory,
			gamepad: !!navigator.getGamepads,
		},
		agent: navigator.userAgent,
	});
}
// the page goes elsewhere, and drops the query it was started with
load().then(() => document.querySelector('script[data-moves]') && history.pushState({}, '', '/moved?here=1')).catch((e) => send('error', {message: `probe: ${e}`}));

setInterval(() => send('tick'), 500);
document.addEventListener('visibilitychange', async () => {
	if (document.visibilityState !== 'visible') return send('hidden');
	// as a page would that carries on: no reload, the shell still there
	const from = Date.now();
	for (let i = 0; i < 40; i++) {
		const m = await shellAnswers().catch(() => null);
		if (m?.origin) return send('visible', {ms: Date.now() - from, tries: i + 1});
		await new Promise((r) => setTimeout(r, 100));
	}
	send('visible', {ms: Date.now() - from, tries: 0});
});

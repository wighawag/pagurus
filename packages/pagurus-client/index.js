// @pagurus/client: what a web app uses to know whether it runs inside a pagurus
// shell and to reach the shell's modules. No dependencies, works with or
// without a bundler (the shell also serves this file at /__pagurus/client.js).
//
//   import {shell, manifest, moduleEndpoint, connectJsonRpc} from '@pagurus/client';
//   const s = shell();                       // null in a plain browser
//   if (s) {
//     const ws = await moduleEndpoint('chain', 'ws');
//     const provider = await connectJsonRpc(ws); // EIP-1193-shaped {request}
//     await provider.request({method: 'eth_chainId'});
//   }
//
// The shell starts the page with ?pagurus=<platform>&pagurus_token=<token>.
// The token is kept in sessionStorage so a navigation that drops the query
// keeps working, and every module requires it (docs/adr/0004).

const TOKEN_KEY = 'pagurus_token';
const PLATFORM_KEY = 'pagurus_platform';
const APP_LINK_KEY = 'pagurus_app_link';

/** @returns {{platform: string, token: string, origin: string, appLink?: string} | null} */
export function shell() {
	if (typeof location === 'undefined') return null;
	// The shell's page is on loopback. Anywhere else the query is what a link says.
	if (!/^http:\/\/127\.0\.0\.1(:|$)/.test(location.origin)) return null;
	const q = new URLSearchParams(location.search);
	let platform = q.get('pagurus');
	let token = q.get('pagurus_token');
	let appLink = q.get('pagurus_app_link');
	try {
		if (platform && token) {
			sessionStorage.setItem(PLATFORM_KEY, platform);
			sessionStorage.setItem(TOKEN_KEY, token);
			if (appLink) sessionStorage.setItem(APP_LINK_KEY, appLink);
			else sessionStorage.removeItem(APP_LINK_KEY);
		} else {
			platform = sessionStorage.getItem(PLATFORM_KEY);
			token = sessionStorage.getItem(TOKEN_KEY);
			appLink = sessionStorage.getItem(APP_LINK_KEY);
		}
	} catch {
		// storage disabled: the query is all there is
	}
	if (!platform || !token) return null;
	return {platform, token, origin: location.origin, ...(appLink ? {appLink} : {})};
}

let manifestPromise;

/** The shell's manifest: the app and each module's status, endpoints and info. */
export function manifest() {
	const s = shell();
	if (!s) return Promise.reject(new Error('not running in a pagurus shell'));
	manifestPromise ??= fetch('/__pagurus/manifest.json', {
		headers: {authorization: `Bearer ${s.token}`},
	}).then((r) => {
		if (!r.ok) throw new Error(`pagurus manifest: HTTP ${r.status}`);
		return r.json();
	});
	return manifestPromise;
}

/**
 * The URL of a module's endpoint, with the token added where a browser cannot
 * send a header (WebSocket URLs get `?token=`).
 */
export async function moduleEndpoint(moduleId, name) {
	const m = await manifest();
	const mod = m.modules?.[moduleId];
	if (!mod) throw new Error(`pagurus: no module "${moduleId}" in this app`);
	if (mod.status !== 'running') throw new Error(`pagurus: module "${moduleId}" is ${mod.status}${mod.error ? `: ${mod.error}` : ''}`);
	const url = mod.endpoints?.[name];
	if (!url) throw new Error(`pagurus: module "${moduleId}" has no endpoint "${name}"`);
	if (url.startsWith('ws:') || url.startsWith('wss:')) {
		const u = new URL(url);
		u.searchParams.set('token', shell().token);
		return u.toString();
	}
	return url;
}

/** Headers an HTTP module endpoint needs (the bearer token). */
export function authHeaders() {
	const s = shell();
	return s ? {authorization: `Bearer ${s.token}`} : {};
}

/**
 * JSON-RPC 2.0 over a WebSocket, as an EIP-1193-shaped object
 * (`request({method, params})`). Requests are pipelined; replies are matched
 * by id. Resolves once the socket is open.
 */
export function connectJsonRpc(wsUrl) {
	return new Promise((resolve, reject) => {
		const ws = new WebSocket(wsUrl);
		const pending = new Map();
		let nextId = 1;
		let closedError;
		ws.onmessage = (ev) => {
			const msg = JSON.parse(ev.data);
			for (const r of Array.isArray(msg) ? msg : [msg]) {
				const p = pending.get(r.id);
				if (!p) continue;
				pending.delete(r.id);
				if (r.error) {
					const e = new Error(r.error.message);
					e.code = r.error.code;
					e.data = r.error.data;
					p.reject(e);
				} else p.resolve(r.result);
			}
		};
		ws.onclose = () => {
			closedError = new Error('pagurus: JSON-RPC socket closed');
			for (const p of pending.values()) p.reject(closedError);
			pending.clear();
		};
		ws.onerror = () => reject(new Error(`pagurus: cannot open ${wsUrl.replace(/token=[^&]*/, 'token=...')}`));
		ws.onopen = () =>
			resolve({
				request({method, params}) {
					if (closedError) return Promise.reject(closedError);
					const id = nextId++;
					return new Promise((res, rej) => {
						pending.set(id, {resolve: res, reject: rej});
						ws.send(JSON.stringify({jsonrpc: '2.0', id, method, params: params ?? []}));
					});
				},
				close() {
					ws.close();
				},
			});
	});
}

/** JSON-RPC 2.0 over HTTP POST with the token, EIP-1193-shaped. */
export function httpJsonRpc(url) {
	let nextId = 1;
	return {
		async request({method, params}) {
			const r = await fetch(url, {
				method: 'POST',
				headers: {'content-type': 'application/json', ...authHeaders()},
				body: JSON.stringify({jsonrpc: '2.0', id: nextId++, method, params: params ?? []}),
			});
			const msg = await r.json();
			if (msg.error) {
				const e = new Error(msg.error.message);
				e.code = msg.error.code;
				throw e;
			}
			return msg.result;
		},
	};
}

const returnListeners = new Set();
let takingReturns = false;
let lastReturn = 0;

// One request at a time waits at the shell, and only while somebody listens.
// Each one acknowledges what was passed on before it: the shell keeps the rest,
// for the page that comes after a reload.
async function takeReturns() {
	if (takingReturns) return;
	takingReturns = true;
	try {
		while (returnListeners.size > 0) {
			try {
				const r = await fetch(`/__pagurus/return?after=${lastReturn}`, {headers: authHeaders()});
				if (!r.ok) throw new Error(`HTTP ${r.status}`);
				for (const {n, message} of await r.json()) {
					// Nobody listens any more: left at the shell for whoever listens next.
					if (returnListeners.size === 0) break;
					lastReturn = n;
					for (const listener of [...returnListeners]) {
						try {
							listener(message);
						} catch (e) {
							console.error('pagurus: a return listener failed', e);
						}
					}
				}
			} catch {
				await new Promise((resolve) => setTimeout(resolve, 1000));
			}
		}
	} finally {
		takingReturns = false;
	}
}

/**
 * The user's own browser: open a page there, and be told what comes back (a
 * sign-in): what a page of this app's origin open there POSTs, or the app link
 * the app was opened with. Undefined outside a shell.
 */
export function systemBrowser() {
	const s = shell();
	if (!s) return undefined;
	return {
		...(s.appLink ? {returnOrigin: new URL(s.appLink).origin} : {}),
		async open(url) {
			const r = await fetch('/__pagurus/open', {
				method: 'POST',
				headers: {'content-type': 'application/json', ...authHeaders()},
				body: JSON.stringify({url}),
			});
			if (!r.ok) throw new Error(`pagurus: could not open the browser (HTTP ${r.status})`);
		},
		onReturn(listener) {
			returnListeners.add(listener);
			takeReturns();
			return () => {
				returnListeners.delete(listener);
			};
		},
	};
}

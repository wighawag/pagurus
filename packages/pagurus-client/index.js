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

const base64url = (bytes) => btoa(String.fromCharCode(...bytes)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');

function bytesOf(source) {
	if (typeof source === 'string') {
		const raw = atob(source.replace(/-/g, '+').replace(/_/g, '/'));
		return Uint8Array.from(raw, (c) => c.charCodeAt(0));
	}
	return ArrayBuffer.isView(source)
		? new Uint8Array(source.buffer.slice(source.byteOffset, source.byteOffset + source.byteLength))
		: new Uint8Array(source.slice(0));
}

let pushPromise;

/**
 * Push notifications in the app, shaped like a browser's service worker
 * registration (docs/push-interface.md in the pagurus repository). Undefined in
 * a browser. In an app it always answers, with `support.when` `none` and the
 * reason when there is no push.
 */
export function pushRegistration() {
	return (pushPromise ??= shell() ? openPush() : Promise.resolve(undefined));
}

async function openPush() {
	// what the module last said
	let state = {support: {when: 'none'}, permission: 'default', current: null, old: null, now: null};
	const listeners = {click: new Set(), push: new Set(), change: new Set()};
	let socket;
	let url;
	let lastId = 0;
	const calls = new Map();

	const none = (reason, message) => {
		state = {...state, support: {when: 'none', reason, ...(message ? {message} : {})}};
	};
	const send = (message) => {
		if (socket?.readyState !== 1) return false;
		socket.send(JSON.stringify(message));
		return true;
	};
	const listen = () => send({listen: ['click', 'push'].filter((kind) => listeners[kind].size > 0)});

	/**
	 * Tells every listener. A change is dealt with when all are done; a tap or a
	 * message is taken when one was called and did not fail at once (a tap waits
	 * for nobody's page to load, or the module takes it for lost).
	 */
	async function tell(kind, what) {
		if (listeners[kind].size === 0) return false;
		let failed = 0;
		const told = [...listeners[kind]].map(async (listener) => {
			try {
				await listener(what);
			} catch (e) {
				failed++;
				console.error(`pagurus: a ${kind} listener failed`, e);
			}
		});
		if (kind === 'change') {
			await Promise.all(told);
			return failed === 0;
		}
		await new Promise((resolve) => setTimeout(resolve));
		return failed < told.length;
	}

	/** A link of a message is only ever one of this page's origin: the module checks it, and so does the page. */
	const own = (address) => {
		try {
			return address && new URL(address).origin === location.origin ? {url: address} : {};
		} catch {
			return {};
		}
	};

	const known = () => JSON.stringify([state.support, state.permission, state.current]);
	let seen = known();
	let telling = false;
	async function tellChange() {
		if (telling) return;
		const {old, now} = state;
		// what the page has just asked for itself is no news to it
		const changed = known() !== seen && calls.size === 0;
		seen = known();
		if (listeners.change.size === 0 || (!old && !changed)) return;
		telling = true;
		const ok = await tell('change', old ? {oldSubscription: {endpoint: old.endpoint, expirationTime: null, keys: old.keys}} : {});
		telling = false;
		// (`now` is what the page saw: the module knows whether there is more since)
		if (ok && old) send({told: now});
		else if (known() !== seen) tellChange();
	}

	function onMessage(message) {
		if (message.state) {
			state = message.state;
			tellChange();
		} else if (message.click) {
			const {url, ...rest} = message.click;
			tell('click', {...rest, ...own(url)}).then((ok) => send({n: message.n, ok}));
		} else if (message.push) {
			// The page was busy, and by now the system shows it: once is enough.
			// Or the user has just left: the system will.
			if (Date.now() >= message.push.until || globalThis.document?.hidden) return;
			const {url, ...shown} = message.push.notification;
			tell('push', {text: message.push.text, notification: {...shown, ...own(url)}}).then((ok) => send({n: message.n, ok}));
		} else if (calls.has(message.id)) {
			const {resolve, reject} = calls.get(message.id);
			calls.delete(message.id);
			if (message.error) reject(new DOMException(message.error.message, message.error.name));
			else resolve();
		}
	}

	/** Resolves with the module's first state, and connects again whenever the system closes the socket. */
	function connect() {
		return new Promise((resolve, reject) => {
			const ws = new WebSocket(url);
			ws.onmessage = (event) => {
				const message = JSON.parse(event.data);
				if (socket !== ws) {
					socket = ws;
					listen();
				}
				onMessage(message);
				resolve();
			};
			ws.onclose = () => {
				reject(new Error('the push module does not answer'));
				if (socket === ws) socket = undefined;
				for (const {reject} of calls.values()) reject(new DOMException('the push module went away', 'AbortError'));
				calls.clear();
				// (nothing will ever come where there is no push)
				if (state.support.reason !== 'not-on-this-platform') setTimeout(() => connect().catch(() => {}), 1000);
			};
		});
	}

	function call(what) {
		return new Promise((resolve, reject) => {
			const id = ++lastId;
			calls.set(id, {resolve, reject});
			if (!send({id, ...what})) {
				calls.delete(id);
				reject(new DOMException('the push module does not answer', 'AbortError'));
			}
		});
	}

	function subscription() {
		const {current} = state;
		if (!current) return null;
		const {endpoint, keys, key} = current;
		return {
			endpoint,
			expirationTime: null,
			options: {userVisibleOnly: true, applicationServerKey: bytesOf(key).buffer},
			getKey: (name) => (keys[name] ? bytesOf(keys[name]).buffer : null),
			toJSON: () => ({endpoint, expirationTime: null, keys: {...keys}}),
			async unsubscribe() {
				if (state.current?.endpoint !== endpoint) return false;
				await call({do: 'unsubscribe'});
				return true;
			},
		};
	}

	const on = (kind) => (listener) => {
		// (one of its own, so that the same function can listen twice)
		const own = (what) => listener(what);
		listeners[kind].add(own);
		if (kind === 'change') tellChange();
		else if (listeners[kind].size === 1) listen();
		return () => {
			listeners[kind].delete(own);
			if (kind !== 'change' && listeners[kind].size === 0) listen();
		};
	};

	try {
		const {modules} = await manifest();
		const module = Object.values(modules).find((m) => m.package === 'pagurus_push');
		if (!module) none('not-in-this-app', 'the app was built without the push module');
		else if (module.status !== 'running') none('failed', module.error);
		else {
			url = `${module.endpoints.ws}?token=${encodeURIComponent(shell().token)}`;
			await connect();
			seen = known();
		}
	} catch (e) {
		none('failed', e instanceof Error ? e.message : String(e));
	}

	return {
		get support() {
			return state.support;
		},
		get permission() {
			return state.permission;
		},
		pushManager: {
			async subscribe({applicationServerKey} = {}) {
				if (state.support.when === 'none') {
					throw new DOMException(state.support.message ?? 'no push notifications here', 'NotSupportedError');
				}
				let key;
				try {
					key = bytesOf(applicationServerKey);
				} catch {}
				if (key?.length !== 65 || key[0] !== 4) {
					throw new DOMException('applicationServerKey must be a P-256 public key', 'InvalidAccessError');
				}
				await call({do: 'subscribe', key: base64url(key)});
				const got = subscription();
				if (!got) throw new DOMException('the subscription was ended meanwhile', 'AbortError');
				return got;
			},
			async getSubscription() {
				return subscription();
			},
			async permissionState() {
				return state.permission === 'default' ? 'prompt' : state.permission;
			},
		},
		onClick: on('click'),
		onPush: on('push'),
		onChange: on('change'),
	};
}

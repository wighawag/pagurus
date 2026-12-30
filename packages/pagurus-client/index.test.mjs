// node --test packages/pagurus-client/
import {test} from 'node:test';
import assert from 'node:assert/strict';

test('onReturn: acknowledges what it passed on, and nothing it could not', async () => {
	globalThis.location = {search: '?pagurus=linux&pagurus_token=t', origin: 'http://127.0.0.1:1'};
	const asked = [];
	const waiting = [];
	globalThis.fetch = (url) => {
		asked.push(url);
		return new Promise((resolve) => waiting.push((messages) => resolve({ok: true, json: async () => messages})));
	};
	const settle = () => new Promise((r) => setTimeout(r, 10));
	const {systemBrowser} = await import('./index.js');
	const browser = systemBrowser();

	const first = [];
	const stop = browser.onReturn((m) => first.push(m));
	waiting.shift()([{n: 1, message: 'a'}, {n: 2, message: 'b'}]);
	await settle();
	assert.deepEqual(first, ['a', 'b']);

	// the last listener leaves while a request waits: what it brings is for the next one
	stop();
	waiting.shift()([{n: 3, message: 'c'}]);
	await settle();
	const second = [];
	const stopSecond = browser.onReturn((m) => second.push(m));
	await settle();
	assert.deepEqual(asked.map((u) => new URL(u, 'http://x').searchParams.get('after')), ['0', '2', '2']);
	waiting.shift()([{n: 3, message: 'c'}]);
	await settle();
	assert.deepEqual([first, second], [['a', 'b'], ['c']]);
	stopSecond();
	waiting.shift()([]);
});

test('a website is not the shell, whatever a link to it says', async () => {
	const {shell, systemBrowser} = await import('./index.js');
	const search = '?pagurus=linux&pagurus_token=t&pagurus_app_link=nonsense';
	for (const origin of ['https://game.example', 'http://localhost:1', 'http://127.0.0.1.evil.example']) {
		globalThis.location = {search, origin};
		assert.equal(shell(), null);
		assert.equal(systemBrowser(), undefined);
	}
	globalThis.location = {search: '?pagurus=linux&pagurus_token=t', origin: 'http://127.0.0.1:1'};
	assert.equal(shell()?.platform, 'linux');
});

test('push: the page and the module', async () => {
	globalThis.location = {search: '?pagurus=android&pagurus_token=t', origin: 'http://127.0.0.1:1'};
	const module = {package: 'pagurus_push', status: 'running', endpoints: {ws: 'ws://127.0.0.1:2/'}};
	globalThis.fetch = async () => ({ok: true, json: async () => ({modules: {push: module}})});
	const sockets = [];
	globalThis.WebSocket = class {
		readyState = 1;
		sent = [];
		constructor(url) {
			this.url = url;
			sockets.push(this);
			setTimeout(() => this.says({state}));
		}
		send(text) {
			this.sent.push(JSON.parse(text));
		}
		says(message) {
			this.onmessage({data: JSON.stringify(message)});
		}
	};
	const settle = () => new Promise((r) => setTimeout(r, 5));
	const key = Buffer.from([4, ...new Uint8Array(64)]).toString('base64url');
	const keys = {p256dh: key, auth: Buffer.from(new Uint8Array(16)).toString('base64url')};
	const none = {support: {when: 'closed'}, permission: 'default', current: null, old: null, now: null};
	const having = (endpoint, old = null) => ({
		...none, permission: 'granted', current: {endpoint, keys, key}, now: endpoint, old: old && {endpoint: old, keys, key},
	});
	let state = none;

	const {pushRegistration} = await import('./index.js');
	const push = await pushRegistration();
	const [socket] = sockets;
	assert.equal(socket.url, 'ws://127.0.0.1:2/?token=t');
	assert.deepEqual([push.support.when, push.permission, await push.pushManager.permissionState()], ['closed', 'default', 'prompt']);
	assert.equal(await push.pushManager.getSubscription(), null);

	const changes = [];
	let refuse = false;
	push.onChange(async (c) => {
		if (refuse) throw new Error('offline');
		changes.push(c);
	});

	// subscribing: the key as bytes or text, and no news of what the page did itself
	await assert.rejects(push.pushManager.subscribe({applicationServerKey: 'AAAA'}), {name: 'InvalidAccessError'});
	const subscribing = push.pushManager.subscribe({userVisibleOnly: true, applicationServerKey: new Uint8Array(Buffer.from(key, 'base64url'))});
	assert.deepEqual(socket.sent.pop(), {id: 1, do: 'subscribe', key});
	socket.says({state: having('https://push/1')});
	socket.says({id: 1});
	const subscription = await subscribing;
	assert.deepEqual(subscription.toJSON(), {endpoint: 'https://push/1', expirationTime: null, keys});
	assert.equal(subscription.getKey('auth').byteLength, 16);
	assert.deepEqual(changes, []);

	const again = push.pushManager.subscribe({applicationServerKey: key});
	socket.says({id: 2, error: {name: 'NotAllowedError', message: 'no'}});
	await assert.rejects(again, {name: 'NotAllowedError'});

	// the system changed it: told again until the page has dealt with it
	const error = console.error;
	console.error = () => {};
	refuse = true;
	socket.says({state: having('https://push/2', 'https://push/1')});
	await settle();
	assert.equal(socket.sent.some((m) => 'told' in m), false);
	console.error = error;
	refuse = false;
	socket.says({state: having('https://push/2', 'https://push/1')});
	await settle();
	assert.deepEqual(changes, [{oldSubscription: {endpoint: 'https://push/1', expirationTime: null, keys}}]);
	assert.deepEqual(socket.sent.pop(), {told: 'https://push/2'});
	assert.equal(await subscription.unsubscribe(), false); // it is not the current one

	// a tap and a message: taken, and never an address of another origin
	const got = [];
	const stop = push.onClick((c) => got.push(c));
	push.onPush((m) => got.push(m));
	assert.deepEqual(socket.sent.slice(-2), [{listen: ['click']}, {listen: ['click', 'push']}]);
	socket.says({n: 1, click: {url: 'http://127.0.0.1:1/a?b#c', data: {d: 1}}});
	socket.says({n: 2, click: {url: 'https://evil.example/'}});
	socket.says({n: 3, push: {text: '{}', notification: {title: 'T', url: 'http://127.0.0.1:1.evil.example/'}}});
	await settle();
	assert.deepEqual(got, [{url: 'http://127.0.0.1:1/a?b#c', data: {d: 1}}, {}, {text: '{}', notification: {title: 'T'}}]);
	assert.deepEqual(socket.sent.slice(-3), [{n: 1, ok: true}, {n: 2, ok: true}, {n: 3, ok: true}]);
	stop();
	assert.deepEqual(socket.sent.pop(), {listen: ['push']});

	// taken when the page was told, however long it then takes to get there
	const stopSlow = push.onClick(() => new Promise(() => {}));
	socket.says({n: 4, click: {}});
	await settle();
	assert.deepEqual(socket.sent.pop(), {n: 4, ok: true});
	stopSlow();

	// a message is shown once: by the system when the page fails at once, or comes too late
	console.error = () => {};
	const stopFailing = push.onClick(async () => {
		throw new Error('no');
	});
	socket.says({n: 5, click: {}});
	await settle();
	assert.deepEqual(socket.sent.pop(), {n: 5, ok: false});
	console.error = error;
	stopFailing();
	const before = [got.length, socket.sent.length];
	socket.says({n: 6, push: {text: '{}', until: Date.now() - 1, notification: {title: 'late'}}});
	await settle();
	globalThis.document = {hidden: true};
	socket.says({n: 7, push: {text: '{}', until: Date.now() + 1000, notification: {title: 'left'}}});
	await settle();
	delete globalThis.document;
	assert.deepEqual([got.length, socket.sent.length], before);

	// the socket goes away: a new one, which knows what the page listens to
	state = having('https://push/2');
	socket.readyState = 3;
	socket.onclose();
	await assert.rejects(push.pushManager.subscribe({applicationServerKey: key}), {name: 'AbortError'});
	await new Promise((r) => setTimeout(r, 1050));
	assert.deepEqual(sockets[1].sent, [{listen: ['push']}]);
});

test('push: undefined in a browser, `none` in an app without the module', async () => {
	globalThis.location = {search: '', origin: 'https://game.example'};
	globalThis.sessionStorage = {getItem: () => null, setItem() {}, removeItem() {}};
	assert.equal(await (await import('./index.js?browser')).pushRegistration(), undefined);

	globalThis.location = {search: '?pagurus=linux&pagurus_token=t', origin: 'http://127.0.0.1:1'};
	globalThis.fetch = async () => ({ok: true, json: async () => ({modules: {}})});
	const push = await (await import('./index.js?without')).pushRegistration();
	assert.deepEqual([push.support.when, push.support.reason], ['none', 'not-in-this-app']);
	await assert.rejects(push.pushManager.subscribe({}), {name: 'NotSupportedError'});
	assert.equal(await push.pushManager.getSubscription(), null);
});

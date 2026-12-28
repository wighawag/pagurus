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

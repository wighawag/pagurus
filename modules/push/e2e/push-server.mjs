// The app with the real push server and its client (push-notification-server, a
// checkout of it, built), as a website uses them: the client in the page gets the
// app's registration in the place of a service worker's, for two accounts.
//
//   PUSH_SERVER=<checkout> SERIAL=emulator-5584 node modules/push/e2e/push-server.mjs
//
// After run.mjs, whose first app it needs, with the permission given. No server
// but its own, on a port of this machine; messages go through Google.
import {spawn} from 'node:child_process';
import {createHash, randomBytes} from 'node:crypto';
import {createRequire} from 'node:module';
import {join} from 'node:path';
import assert from 'node:assert/strict';
import {device, sleep, until} from './device.mjs';
import {keys} from '../../../examples/hello-push/keys.mjs';

const APP = 'dev.pagurus.push_e2e';
const DOMAIN = 'hello-push.example.com';
const PORT = 34105;
const checkout = process.env.PUSH_SERVER;
if (!checkout) throw new Error('set PUSH_SERVER to a checkout of push-notification-server, built');
const d = device(process.env.SERIAL);

const inClient = createRequire(join(checkout, 'packages/subscription-client/package.json'));
const esbuild = createRequire(inClient.resolve('vitest')).resolve('vite');
const {build} = createRequire(esbuild)('esbuild');
const {outputFiles: [bundle]} = await build({
	stdin: {
		resolveDir: join(checkout, 'packages/subscription-client'),
		contents: `
			import {writable, get} from 'sveltore';
			import {generatePrivateKey, privateKeyToAccount} from 'viem/accounts';
			import {deriveKeySet} from 'delegated-identity';
			import {createPushNotifications} from './dist/esm/index.js';
			import {pushRegistration} from ${JSON.stringify(join(import.meta.dirname, '../../../packages/pagurus-client/index.js'))};
			window.pushTest = async (vapidPublicKey) => {
				const push = await pushRegistration();
				window.accounts = [0, 1].map(() => {
					const wallet = privateKeyToAccount(generatePrivateKey());
					const store = createPushNotifications({
						serverEndpoint: 'http://127.0.0.1:${PORT}/api',
						vapidPublicKey,
						domain: '${DOMAIN}',
						account: writable({address: wallet.address, keySet: deriveKeySet(generatePrivateKey())}),
						serviceWorker: writable(push),
						supported: () => push.support.when !== 'none',
						permission: () => push.permission,
						signOwnership: (_, message) => wallet.signMessage({message}),
						label: 'The app on Android',
					});
					const account = {address: wallet.address, store};
					store.subscribe((state) => (account.state = state));
					return account;
				});
			};`,
	},
	bundle: true, write: false, format: 'iife', platform: 'browser', target: 'es2022', logLevel: 'error',
});

const token = randomBytes(16).toString('hex');
const {jwk, publicKey} = keys();
const vapid = publicKey.toString('base64url');
const server = spawn('node', [join(checkout, 'platforms/nodejs/dist/cli.js'), '--port', String(PORT)], {
	stdio: ['ignore', 'ignore', 'inherit'],
	env: {
		PATH: process.env.PATH, DB: ':memory:', VAPID_PUBLIC_KEY: vapid, VAPID_PRIVATE_KEY: jwk.d,
		PUSH_TOKENS: `games@${DOMAIN}:${createHash('sha256').update(token).digest('hex')}`,
	},
});
const push = async (address, title) => {
	const r = await fetch(`http://127.0.0.1:${PORT}/api/push`, {
		method: 'POST',
		headers: {'content-type': 'application/json', authorization: `Bearer ${token}`},
		body: JSON.stringify({address, domain: DOMAIN, urgency: 'high', message: {web_push: 8030, notification: {title, navigate: `https://${DOMAIN}/room/3`}}}),
	});
	return {status: r.status, ...(await r.json())};
};
const shown = (title) => until(`"${title}" is shown`, async () => (await d.notifications(APP)).some((n) => n.title === title), 30_000);

let failed = true;
try {
	await until('the server', () => fetch(`http://127.0.0.1:${PORT}/`).then(() => true));
	await d.adb('reverse', `tcp:${PORT}`, `tcp:${PORT}`);
	await d.start(APP);
	let page = await d.page(APP);
	await until('the page is ready', () => page.eval(`document.getElementById('state').textContent`));
	await page.eval(`${bundle.text}; pushTest('${vapid}')`);
	const state = (i) => page.eval(`accounts[${i}].state`);
	const is = (i, status) => until(`account ${i} is ${status}`, async () => {
		const s = await state(i);
		if (s.error) throw new Error(await page.eval(`String(accounts[${i}].state.error)`));
		return s.status === status && !s.busy;
	});
	for (const i of [0, 1]) {
		await until('checked', async () => !['loading', 'no-account'].includes((await state(i)).status));
		await page.eval(`accounts[${i}].store.enable({senders: ['games']})`);
		await is(i, 'on');
	}
	console.log('ok    the push client registers the app for two accounts');
	const [a, b] = await page.eval(`accounts.map((x) => x.address)`);
	assert.deepEqual((await page.eval(`accounts[0].store.list()`)).map((s) => [s.label, s.current]), [['The app on Android', true]]);

	await d.home();
	await sleep(1000);
	await sleep(8000); // (Google's machines learn a new address one after another)
	for (const [address, title] of [[a, 'for account A'], [b, 'for account B']]) {
		const answer = await push(address, title);
		assert.equal(answer.delivered, 1, JSON.stringify(answer));
		await shown(title);
	}
	console.log('ok    the server\'s messages to each account arrive');

	await d.start(APP);
	await page.eval(`accounts[0].store.disable()`);
	await is(0, 'unregistered');
	await d.home();
	assert.equal((await push(a, 'no more')).delivered, 0);
	assert.equal((await push(b, 'still for B')).delivered, 1);
	await shown('still for B');
	console.log('ok    one account off, the other still on');
	failed = false;
	page.close();
} catch (e) {
	console.error('FAIL ', e);
} finally {
	server.kill();
	await d.adb('reverse', '--remove', `tcp:${PORT}`).catch(() => {});
}
process.exit(failed ? 1 : 0);

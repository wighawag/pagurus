// End to end on an Android emulator: examples/hello-push as an app, real messages
// through Google's push service, and the system's own list of notifications.
//
//   nix-shell modules/push/e2e/emulator.nix    (the emulator, adb, Node)
//   avdmanager create avd -n push -k 'system-images;android-35;google_apis;x86_64' && emulator -avd push -port 5584
//   SERIAL=emulator-5584 node modules/push/e2e/run.mjs [--no-build] [--shots <folder>] [name of a step]...
//
// It needs the internet, and no Google account. UNIFIEDPUSH=<ntfy's .apk> adds the
// steps with a push app of the user's own (F-Droid has it; a message goes through ntfy.sh).
// The app is built with `nix-shell shell.nix` when there is no Flutter on PATH.
import {execFileSync, execSync} from 'node:child_process';
import {cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync} from 'node:fs';
import {createCipheriv, createECDH, hkdfSync, randomBytes} from 'node:crypto';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {parseArgs} from 'node:util';
import assert from 'node:assert/strict';
import {device, sleep, until} from './device.mjs';
import {keys} from '../../../examples/hello-push/keys.mjs';
import {send} from '../../../examples/hello-push/webpush.mjs';

const repo = join(import.meta.dirname, '../../..');
const {values, positionals: only} = parseArgs({allowPositionals: true, options: {'no-build': {type: 'boolean'}, shots: {type: 'string'}}});
const d = device(process.env.SERIAL);
const APP = 'dev.pagurus.push_e2e';
const OTHER = 'dev.pagurus.push_e2e_two';
const SITE = 'https://hello-push.example.com';

// --- the apps: one, its next version, and another one

const work = join(repo, '.e2e-push');
const apk = (name) => {
	const dist = join(work, name, 'dist');
	return join(dist, readdirSync(dist).find((f) => f.endsWith('.apk')));
};
function build(name, config) {
	const dir = join(work, name);
	if (values['no-build'] && existsSync(dir)) return;
	rmSync(dir, {recursive: true, force: true});
	mkdirSync(dir, {recursive: true});
	execFileSync('node', [join(repo, 'examples/hello-push/keys.mjs')]);
	cpSync(join(repo, 'examples/hello-push/web'), join(dir, 'web'), {recursive: true});
	writeFileSync(join(dir, 'pagurus.json'), JSON.stringify({
		name: `Push ${name}`, website: SITE, web: {dir: 'web'}, platforms: ['android'], android: {abis: ['x86_64']},
		modules: {push: {package: 'pagurus_push', path: join(repo, 'modules/push'), config: {channelName: 'Messages'}}},
		...config,
	}));
	const command = `'${join(repo, 'bin/pagurus')}' build android`;
	let flutter = true;
	try {
		execSync('command -v flutter', {stdio: 'ignore'});
	} catch {
		flutter = false;
	}
	// (its own Android SDK, not the emulator's)
	const {ANDROID_HOME, ANDROID_SDK_ROOT, ...env} = process.env;
	execSync(flutter ? command : `nix-shell '${join(repo, 'shell.nix')}' --run "${command}"`, {cwd: dir, stdio: ['ignore', 'ignore', 'inherit'], env: flutter ? process.env : env});
}
build('one', {id: APP, version: '0.1.0+1'});
build('next', {id: APP, version: '0.2.0+2'});
build('two', {id: OTHER, version: '0.1.0+1'});

// --- what every step uses

let page;
const el = (id) => `document.getElementById('${id}')`;
async function open(app = APP) {
	await d.start(app);
	page?.close();
	page = await d.page(app);
	await until('the page is ready', () => page.eval(`${el('state')}.textContent`));
}
const subscription = async () => JSON.parse(await until('a subscription', () => page.eval(`${el('subscription')}.value`), 45_000));
const log = () => page.eval(`${el('log')}.innerText`);
const press = (id) => page.eval(`${el(id)}.click()`);
const message = (title, more = {}) => JSON.stringify({web_push: 8030, notification: {title, body: `of ${title}`, data: {title, sent: Date.now()}, ...more}});
/** Google's machines do not all know a new address at once: for some seconds, one or another answers 410. */
async function push(to, title, more) {
	const start = Date.now();
	await until(`Google takes "${title}"`, async () => {
		const {status} = await send(to, message(title, more), keys());
		if (status !== 201) console.log(`    ${status} for "${title}"`);
		return status === 201;
	}, 20_000);
	return Date.now() - start;
}
const shown = (title, app = APP) => until(`"${title}" is shown`, async () => (await d.notifications(app)).find((n) => n.title === title), 30_000);
const absent = async (title, app = APP, ms = 6000) => {
	await sleep(ms);
	assert.equal((await d.notifications(app)).find((n) => n.title === title), undefined, `"${title}" must not be shown`);
};
async function shot(name) {
	if (!values.shots) return;
	mkdirSync(values.shots, {recursive: true});
	// (`screencap` can give an old picture on an emulator without a window)
	const folder = mkdtempSync(join(tmpdir(), 'shot-'));
	await d.adb('emu', 'screenrecord', 'screenshot', folder);
	const file = await until('a picture', () => readdirSync(folder)[0]);
	await sleep(500);
	cpSync(join(folder, file), join(values.shots, `${name}.png`));
	rmSync(folder, {recursive: true});
}

/** The old draft's encryption, as push servers still send it: what is needed to read it is in headers. */
async function sendAesgcm(to, text) {
	const {jwk, publicKey} = keys();
	const real = globalThis.fetch;
	let request;
	globalThis.fetch = async (url, init) => ((request = init), {ok: true});
	try {
		await send(to, 'x', {jwk, publicKey});
	} finally {
		globalThis.fetch = real;
	}
	const as = createECDH('prime256v1');
	as.generateKeys();
	const ua = Buffer.from(to.keys.p256dh, 'base64url');
	const salt = randomBytes(16);
	const ikm = Buffer.from(hkdfSync('sha256', as.computeSecret(ua), Buffer.from(to.keys.auth, 'base64url'), Buffer.from('Content-Encoding: auth\0'), 32));
	const len = Buffer.from([0, 65]);
	const context = Buffer.concat([Buffer.from('P-256\0'), len, ua, len, as.getPublicKey()]);
	const derive = (what, n) => Buffer.from(hkdfSync('sha256', ikm, salt, Buffer.concat([Buffer.from(`Content-Encoding: ${what}\0`), context]), n));
	const cipher = createCipheriv('aes-128-gcm', derive('aesgcm', 16), derive('nonce', 12));
	const body = Buffer.concat([cipher.update(Buffer.from([0, 0])), cipher.update(text), cipher.final(), cipher.getAuthTag()]);
	return fetch(to.endpoint, {
		method: 'POST',
		headers: {
			...request.headers,
			'content-encoding': 'aesgcm',
			encryption: `salt=${salt.toString('base64url')}`,
			'crypto-key': `dh=${as.getPublicKey('base64url')};p256ecdsa=${publicKey.toString('base64url')}`,
		},
		body,
	});
}

// --- the steps, in order: each goes on from the one before

const android = Number(await d.sh('getprop ro.build.version.sdk'));
/** In the phone's settings. (Before Android 13 there is no question: they are on until switched off.) */
async function allow(app, yes = true) {
	if (android >= 33) return d.sh(`pm ${yes ? 'grant' : 'revoke'} ${app} android.permission.POST_NOTIFICATIONS`);
	if (yes && app === OTHER) return; // it never was off
	await d.sh(`am start -a android.settings.APP_NOTIFICATION_SETTINGS --es android.provider.extra.APP_PACKAGE ${app}`);
	await d.tapText(/^All .* notifications$/);
	await sleep(1000);
	await d.home();
}
let mine;
let theirs;
const steps = {
	async 'nothing is asked before the page asks'() {
		for (const app of [APP, OTHER]) await d.adb('uninstall', app).catch(() => {});
		await d.adb('install', apk('one'));
		await open();
		await sleep(2000);
		assert.equal(await d.front(), APP);
		assert.match(await page.eval(`${el('state')}.textContent`), android >= 33 ? /off \(permission: default\)/ : /off \(permission: granted\)/);
	},
	async 'a refusal is told, and may be changed once'() {
		if (android < 33) {
			await allow(APP, false);
			await press('on');
			assert.match(await until('an error', () => page.eval(`${el('error')}.textContent`)), /^NotAllowedError/);
			await d.home();
			await allow(APP);
			await open();
			return until('granted', () => page.eval(`${el('state')}.textContent.includes('permission: granted')`));
		}
		await press('on');
		await d.tapText(/^Don.t allow$/);
		assert.match(await until('an error', () => page.eval(`${el('error')}.textContent`)), /^NotAllowedError/);
		assert.match(await page.eval(`${el('state')}.textContent`), /permission: default/);
		await press('on');
		await d.tapText(/^Don.t allow$/);
		await until('denied', () => page.eval(`${el('state')}.textContent.includes('permission: denied')`));
		// put back in the phone's settings: the page is told when the app is in front again
		await d.home();
		await allow(APP);
		await open();
		await until('granted', () => page.eval(`${el('state')}.textContent.includes('permission: granted')`));
	},
	async 'allowed, switched off in the settings, refused: denied'() {
		if (android < 33) return;
		await d.adb('uninstall', APP); // nothing remembered
		await d.adb('install', apk('one'));
		await allow(APP);
		await open();
		await allow(APP, false); // (this ends the app)
		await d.sh(`pm set-permission-flags ${APP} android.permission.POST_NOTIFICATIONS user-set`); // as the settings do
		await open();
		await press('on');
		await d.tapText(/^Don.t allow$/);
		await until('denied', () => page.eval(`${el('state')}.textContent.includes('permission: denied')`));
		await d.home();
		await allow(APP);
		await open();
	},
	async 'subscribes'() {
		await press('on');
		mine = await subscription();
		assert.match(mine.endpoint, /^https:\/\/fcm\.googleapis\.com\//);
	},
	async 'in front: the page shows it, the system does not'() {
		await push(mine, 'front');
		await until('the page has it', async () => (await log()).includes('In front: "front"'));
		await absent('front', APP, 3000);
	},
	async 'in front, the page too busy: the system shows it, and the page does not after'() {
		page.eval(`{const end = Date.now() + 6000; while (Date.now() < end);}`).catch(() => {});
		await sleep(500);
		await push(mine, 'busy');
		await shown('busy');
		await sleep(6000);
		assert.doesNotMatch(await log(), /"busy"/);
		await d.tapNotification('busy');
		await until('the tap', async () => (await log()).includes('Tapped: "busy"'));
	},
	async 'the permission taken away and given back: the same address, and what came between is gone'() {
		if (android < 33) return;
		await d.home();
		await allow(APP, false);
		await push(mine, 'not allowed');
		await open();
		assert.equal(await page.eval(`${el('subscription')}.value`), '');
		await d.home();
		await allow(APP);
		await open();
		assert.deepEqual(await subscription(), mine);
		await absent('not allowed', APP, 3000);
		assert.doesNotMatch(await log(), /not allowed/);
	},
	async 'in the background: the system shows it, with the app\'s icon, colour and channel'() {
		await d.home();
		await sleep(1000);
		await push(mine, 'background', {timestamp: Date.now()});
		const n = await shown('background');
		assert.deepEqual([n.text, n.channel, n.color, n.icon, n.silent], ['of background', 'pagurus_push', '0xff0f4c5c', 'BITMAP', false]);
	},
	async 'a tag replaces, silent is silent'() {
		await push(mine, 'turn 1', {tag: 'game'});
		await shown('turn 1');
		await push(mine, 'turn 2', {tag: 'game', silent: true});
		assert.equal((await shown('turn 2')).silent, true);
		assert.equal((await d.notifications(APP)).filter((n) => n.tag === 'tag:game').length, 1);
	},
	async 'the old encryption shows nothing'() {
		const answer = await sendAesgcm(mine, message('aesgcm'));
		assert.equal(answer.status, 201);
		const before = (await d.notifications(APP)).length;
		await sleep(6000);
		assert.equal((await d.notifications(APP)).length, before);
		assert.match(await d.sh('logcat -d -s pagurus-push'), /cannot be decrypted was dropped/);
	},
	async 'a tap leads to the page, in the app that runs'() {
		await push(mine, 'room', {navigate: `${SITE}/room/7?a=1#z`});
		await shown('room');
		await d.tapNotification('room');
		await until('at the page', () => page.eval(`location.pathname + location.search + location.hash === '/room/7?a=1#z'`));
		assert.equal(await d.front(), APP);
		assert.match(await log(), /Tapped: "room".*leads to \/room\/7/);
		await sleep(500);
		assert.deepEqual((await d.notifications(APP)).map((n) => n.title).sort(), ['background', 'turn 2'], 'only the one that was tapped is gone');
	},
	async 'a tap to another site only opens the app'() {
		await d.home();
		await push(mine, 'evil', {navigate: 'https://evil.example/'});
		await shown('evil');
		await d.tapNotification('evil');
		await until('the tap', async () => (await log()).includes('Tapped: "evil"'));
		assert.equal(await page.eval(`location.origin + location.pathname`), new URL(await page.eval('location.href')).origin + '/room/7');
		assert.equal(await d.front(), APP);
	},
	async 'closed: shown without opening the app, and a tap opens it at the page'() {
		await d.kill(APP);
		const at = Date.now();
		await push(mine, 'closed', {navigate: `${SITE}/room/8`});
		await shown('closed');
		console.log(`    shown ${Date.now() - at} ms after it was sent`);
		assert.doesNotMatch(await d.sh(`dumpsys activity activities | grep -c 'topResumedActivity.*${APP}' || true`), /^[1-9]/);
		await d.sh('cmd statusbar expand-notifications');
		await sleep(1500);
		await shot('closed');
		await d.tapNotification('closed');
		page.close();
		page = await d.page(APP);
		await until('at the page', () => page.eval(`location.pathname === '/room/8'`));
		await sleep(1000);
		assert.equal((await log()).split('Tapped: "closed"').length, 2, 'told once');
		assert.deepEqual(await subscription(), mine);
	},
	async 'each one tapped, the newest first, and nothing of their group is left'() {
		await d.home();
		for (const title of ['turn 2', 'background']) await d.tapNotification(title);
		await until('none is left', async () => (await d.notifications(APP, true)).length === 0);
	},
	async 'the phone asleep'() {
		await d.kill(APP);
		await d.sh('dumpsys battery unplug; input keyevent SLEEP; dumpsys deviceidle force-idle');
		await push(mine, 'asleep');
		await shown('asleep');
		await d.sh('dumpsys deviceidle unforce; dumpsys battery reset; input keyevent WAKEUP; input keyevent 82');
	},
	async 'the phone restarted, the app not opened since'() {
		await d.reboot();
		await push(mine, 'restarted');
		await shown('restarted');
	},
	async 'the app updated, not opened since'() {
		await d.adb('install', '-r', apk('next'));
		await push(mine, 'updated', {navigate: `${SITE}/room/9`});
		await shown('updated');
		await d.tapNotification('updated');
		page.close();
		page = await d.page(APP);
		await until('at the page', () => page.eval(`location.pathname === '/room/9'`));
		assert.deepEqual(await subscription(), mine);
	},
	async 'force-stopped: nothing until it is opened again (Android\'s rule)'() {
		await d.sh(`am force-stop ${APP}`);
		await push(mine, 'stopped');
		await absent('stopped');
		await open();
		await push(mine, 'opened again');
		await until('the page has it', async () => (await log()).includes('"opened again"'));
	},
	async 'the push service changes the address: the page is told, and it works'() {
		await d.adb('root').catch(() => {}); // (its answer can be lost: adb starts again)
		await sleep(3000);
		await d.adb('wait-for-device');
		await open();
		const token = await d.sh(`sqlite3 /data/data/${APP}/databases/unifiedpush-connector "select * from tokens"`);
		const uuid = /[0-9a-f]{8}-[0-9a-f-]{27}/.exec(token)?.[0];
		assert.ok(uuid, `no token in ${token}`);
		const before = (await log()).split('The system changed the address').length - 1;
		await d.sh(`am broadcast -a org.unifiedpush.android.connector.NEW_ENDPOINT -p ${APP} --es token ${uuid} --es endpoint https://push.example/changed`);
		const times = async () => (await log()).split('The system changed the address').length - 1;
		await until('told', async () => (await times()) === before + 1);
		assert.equal((await subscription()).endpoint, 'https://push.example/changed');
		await sleep(6000); // (the WebView writes the page's storage down late)
		// the next start asks again, once there is a network, and gets what Google really has
		await d.kill(APP);
		await d.sh('svc wifi disable; svc data disable');
		await open();
		await sleep(3000);
		await d.sh('svc wifi enable; svc data enable');
		await until('the real one', async () => (await subscription()).endpoint === mine.endpoint, 90_000);
		await until('told again', async () => (await times()) === before + 2);
	},
	async 'two apps on one phone'() {
		await d.adb('install', apk('two'));
		await allow(OTHER);
		await open(OTHER);
		await press('on');
		theirs = await subscription();
		assert.notEqual(theirs.endpoint, mine.endpoint);
		await d.home();
		await push(mine, 'for one');
		await push(theirs, 'for two');
		await shown('for one', APP);
		await shown('for two', OTHER);
		assert.equal((await d.notifications(OTHER)).length, 1);
		assert.equal((await d.notifications(APP)).filter((n) => n.title === 'for two').length, 0);
	},
	async 'many are one group'() {
		for (let i = 1; i <= 5; i++) await push(theirs, `many ${i}`);
		await shown('many 5', OTHER);
		assert.equal((await d.notifications(OTHER, true)).length, (await d.notifications(OTHER)).length + 1);
		await d.sh('cmd statusbar expand-notifications');
		await sleep(1500);
		await shot('many');
		await d.sh('cmd statusbar collapse');
	},
	async 'unsubscribed: the push service says so'() {
		await open(OTHER);
		await press('off');
		await until('off', () => page.eval(`${el('subscription')}.value === ''`));
		await until('gone', async () => [404, 410].includes((await send(theirs, message('off'), keys())).status), 30_000);
		await press('on');
		const again = await subscription();
		assert.notEqual(again.endpoint, theirs.endpoint);
		theirs = again;
		await push(theirs, 'on again');
		await until('the page has it', async () => (await log()).includes('"on again"'));
	},
	async 'uninstalled: the push service says so'() {
		page.close();
		page = undefined;
		await d.adb('uninstall', OTHER);
		await until('gone', async () => [404, 410].includes((await send(theirs, message('off'), keys())).status), 60_000);
	},
	...(process.env.UNIFIEDPUSH ? {
		async 'the user\'s own push app comes first'() {
			await d.adb('install', process.env.UNIFIEDPUSH);
			await d.sh('dumpsys deviceidle whitelist +io.heckel.ntfy'); // (what it asks its user for)
			await d.sh('monkey -p io.heckel.ntfy -c android.intent.category.LAUNCHER 1');
			await sleep(4000);
			await d.adb('install', apk('two'));
			await allow(OTHER);
			await open(OTHER);
			await press('on');
			theirs = await subscription();
			assert.match(theirs.endpoint, /^https:\/\/ntfy\.sh\//);
			await d.kill(OTHER);
			// (ntfy.sh answers 507 until its app has connected for the new address)
			await until('ntfy takes a message', async () => (await send(theirs, message('by ntfy'), keys())).ok, 60_000);
			await shown('by ntfy', OTHER);
		},
		async 'it is removed while the app is closed: the next start with a network goes on with Google, and the page is told'() {
			await d.adb('uninstall', 'io.heckel.ntfy');
			await d.sh('svc wifi disable; svc data disable');
			await open(OTHER);
			await sleep(15_000);
			assert.doesNotMatch(await log(), /The system changed the address/);
			await d.kill(OTHER);
			await d.sh('svc wifi enable; svc data enable');
			await sleep(8000);
			await open(OTHER);
			await until('told', async () => (await log()).includes('The system changed the address'), 45_000);
			const next = await subscription();
			assert.match(next.endpoint, /^https:\/\/fcm\.googleapis\.com\//);
			await push(next, 'by Google');
			await until('the page has it', async () => (await log()).includes('"by Google"'));
			await d.adb('uninstall', OTHER);
		},
	} : {}),
};

for (const name of only) assert.ok(steps[name], `no step "${name}"`);
if (only.length && !only.includes('subscribes')) {
	// goes on with the app as the last run left it
	await open();
	mine = await subscription();
}
let failed = false;
for (const [name, step] of Object.entries(steps)) {
	if (only.length && !only.includes(name)) continue;
	const start = Date.now();
	try {
		await step();
		console.log(`ok    ${name} (${((Date.now() - start) / 1000).toFixed(0)} s)`);
	} catch (e) {
		console.log(`FAIL  ${name}\n${e.stack}`);
		failed = true;
		await shot('failed').catch(() => {});
		break;
	}
}
assert.doesNotMatch(await d.sh('logcat -d -b crash'), new RegExp(`Process: ${APP}`), 'the app crashed');
page?.close();
process.exit(failed ? 1 : 0);

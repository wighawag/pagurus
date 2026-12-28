// End to end on Linux: the packaged app under Xvfb, a separate Chromium as the
// user's default browser, the wallet host, and the website whose account the
// app asks for. Needs ETHERPLAY_CONNECT, PLAYWRIGHT_CORE (package directory)
// and CHROMIUM; run after `pagurus build linux`.
import {spawn} from 'node:child_process';
import {createRequire} from 'node:module';
import {createServer} from 'node:http';
import {readFileSync, mkdtempSync, mkdirSync, writeFileSync, rmSync, readdirSync, existsSync} from 'node:fs';
import {join} from 'node:path';
import {tmpdir} from 'node:os';
import assert from 'node:assert/strict';

const here = import.meta.dirname;
const {ETHERPLAY_CONNECT, PLAYWRIGHT_CORE, CHROMIUM} = process.env;
const {chromium} = createRequire(PLAYWRIGHT_CORE + '/')('playwright-core');
const tmp = mkdtempSync(join(tmpdir(), 'hello-sign-in-'));
const children = [];
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const APP = 'http://127.0.0.1:18987';
const WEBSITE = 'http://localhost:5199';
const HOST = 'http://localhost:50103';

const site = (port, root) =>
	new Promise((resolve) => {
		const s = createServer((q, r) => {
			const p = new URL(q.url, 'http://x').pathname;
			const f = join(root, p === '/' ? 'index.html' : p);
			if (!existsSync(f)) return r.writeHead(404).end();
			r.writeHead(200, {'content-type': f.endsWith('.js') ? 'text/javascript' : 'text/html'}).end(readFileSync(f));
		}).listen(port, 'localhost', () => resolve(s));
	});
const servers = [await site(5199, join(here, 'web'))];
mkdirSync(join(tmp, 'evil'));
writeFileSync(join(tmp, 'evil/index.html'), '<script>window.got=[];addEventListener("message",e=>got.push(e.data))</script>');
servers.push(await site(5198, join(tmp, 'evil')));

let context;
let log = '';
const timeout = (what, p) => {
	let timer;
	const late = new Promise((_, reject) => (timer = setTimeout(() => reject(new Error(`timeout: ${what}\n${log.slice(-3000)}`)), 40000)));
	return Promise.race([p, late]).finally(() => clearTimeout(timer));
};
try {
	// production rules: loopback is refused unless the website's entry names it
	writeFileSync(join(tmp, 'config.json'), JSON.stringify({allowLoopbackRequesters: false, crossOriginAllowlist: {[WEBSITE]: [APP]}}));
	children.push(
		spawn('node', [join(ETHERPLAY_CONNECT, 'packages/etherplay-dev-wallet-host/bin/dev-wallet-host.js'), '--port', '50103', '--config', join(tmp, 'config.json')], {stdio: 'ignore'}),
	);

	for (let i = 0; !(await fetch(HOST).catch(() => null)); i++) {
		if (i > 100) throw new Error('the wallet host did not start');
		await sleep(100);
	}

	context = await chromium.launchPersistentContext(join(tmp, 'profile'), {executablePath: CHROMIUM, args: ['--remote-debugging-port=9333']});
	context.setDefaultTimeout(20000);
	const tabs = [];
	const waiting = [];
	const onTab = (p) => (waiting.length ? waiting.shift()(p) : tabs.push(p));
	const nextTab = () => (tabs.length ? Promise.resolve(tabs.shift()) : new Promise((r) => waiting.push(r)));

	// 1. the website, with its ordinary popup
	const web = await context.newPage();
	await web.goto(WEBSITE);
	context.on('page', onTab);
	const onWebsite = web.evaluate(() => window.report('website'));
	await (await timeout('the website popup', nextTab())).click('#account-0');
	const website = await onWebsite;
	assert.equal(website.step, 'SignedIn');
	console.log('website  ', website.account, website.signer);

	// 2. the app; its default browser opens a tab in the Chromium above
	mkdirSync(join(tmp, 'config'));
	mkdirSync(join(tmp, 'data/applications'), {recursive: true});
	const opener = join(tmp, 'open-tab.sh');
	writeFileSync(opener, `#!/bin/sh\necho "$1" >> ${tmp}/opened\nexec "${process.execPath}" -e 'fetch("http://127.0.0.1:9333/json/new?"+encodeURIComponent(process.argv[1]),{method:"PUT"})' "$1"\n`, {mode: 0o755});
	writeFileSync(join(tmp, 'data/applications/test-browser.desktop'), `[Desktop Entry]\nType=Application\nName=Test\nExec=${opener} %u\nMimeType=x-scheme-handler/http;x-scheme-handler/https;\n`);
	writeFileSync(join(tmp, 'config/mimeapps.list'), '[Default Applications]\nx-scheme-handler/http=test-browser.desktop\nx-scheme-handler/https=test-browser.desktop\n');
	const bundle = join(here, 'dist', readdirSync(join(here, 'dist')).find((d) => d.endsWith('-linux-x64')));
	const app = spawn('xvfb-run', ['-a', join(bundle, process.env.APP_BINARY ?? 'hello_sign_in')], {
		env: {...process.env, XDG_CONFIG_HOME: join(tmp, 'config'), XDG_DATA_HOME: join(tmp, 'data'), XDG_CACHE_HOME: join(tmp, 'cache')},
		detached: true,
	});
	children.push(app);
	const reports = [];
	const reportWaiters = [];
	const onOut = () => {
		let rest = '';
		return (d) => {
			log += d;
			const lines = (rest + d).split('\n');
			rest = lines.pop();
			lines.forEach(onLine);
		};
	};
	const onLine = (line) => {
		const i = line.indexOf('E2E {');
		if (i >= 0) {
			const r = JSON.parse(line.slice(i + 4));
			reportWaiters.length ? reportWaiters.shift()(r) : reports.push(r);
		}
	};
	app.stdout.on('data', onOut());
	app.stderr.on('data', onOut());
	const nextReport = (what) => timeout(what, reports.length ? Promise.resolve(reports.shift()) : new Promise((r) => reportWaiters.push(r)));

	const first = await timeout('the browser tab', nextTab());
	assert.equal(await first.evaluate(() => window.opener), null);
	await first.click('#account-0');
	await first.click('#origin-accept');
	const inApp = await nextReport('approved');
	console.log('app      ', inApp.account, inApp.signer);
	await first.waitForFunction(() => /go back to the app/.test(document.body.textContent));
	assert.equal(new URL(first.url()).origin, APP);
	assert.equal(new URL(first.url()).hash, '');
	assert.equal(inApp.step, 'SignedIn');
	assert.deepEqual([inApp.account, inApp.signer], [website.account, website.signer]);

	const second = await timeout('the second tab', nextTab());
	await second.click('#account-0');
	await second.click('#origin-deny');
	const refused = await nextReport('refused');
	console.log('refused  ', JSON.stringify(refused));
	assert.equal(refused.step, 'Idle');

	// the link, taken to a browser that is not the default one
	const unused = await timeout('the unused tab', nextTab());
	const link = await nextReport('link');
	assert.equal(link.url, readFileSync(join(tmp, 'opened'), 'utf8').trim().split('\n').at(-1));
	const otherBrowser = await chromium.launch({executablePath: CHROMIUM});
	try {
		const other = await otherBrowser.newPage();
		await other.goto(link.url);
		await other.click('#account-0');
		await other.click('#origin-accept');
		const elsewhere = await nextReport('approved in another browser');
		console.log('elsewhere', elsewhere.account, elsewhere.signer);
		assert.deepEqual([elsewhere.step, elsewhere.account, elsewhere.signer], ['SignedIn', website.account, website.signer]);
		await other.waitForFunction(() => /go back to the app/.test(document.body.textContent));
	} finally {
		await otherBrowser.close();
	}
	await unused.close();

	const third = await timeout('the third tab', nextTab());
	const cancelled = await nextReport('cancelled');
	console.log('cancelled', JSON.stringify(cancelled));
	assert.equal(cancelled.step, 'Idle');
	assert.equal((await nextReport('end')).label, 'end');
	// finishing in the browser after the app gave up signs nobody in
	await third.click('#account-0');
	await third.click('#origin-accept');
	await sleep(1500);
	assert.equal(reports.length, 0);

	// 3. a website claiming to be the app, with its own key, gets nothing
	for (const features of ['', 'noopener']) {
		const evil = await context.newPage();
		await sleep(200);
		tabs.length = 0;
		await evil.goto('http://localhost:5198');
		await evil.evaluate(
			async ([host, app, website, features]) => {
				const k = await crypto.subtle.generateKey({name: 'ECDH', namedCurve: 'P-256'}, true, ['deriveKey']);
				const u = new URL(host + '/login/');
				const q = {type: 'mnemonic', 'account-type': 'ethereum', id: '1', origin: app, signingOrigin: website, 'system-browser': 'loopback'};
				q['domain-redirect-public-key'] = btoa(JSON.stringify(await crypto.subtle.exportKey('jwk', k.publicKey)));
				for (const n in q) u.searchParams.set(n, q[n]);
				window.w = window.open(u, '_blank', features);
			},
			[HOST, APP, WEBSITE, features],
		);
		const tab = await timeout('the evil tab', nextTab());
		await tab.click('#account-0');
		await tab.click('#origin-accept');
		// An opener is answered directly, addressed to the app's origin, which the browser does not deliver
		// to this one. Without it the answer goes to the app, which did not ask and ignores it.
		if (features === 'noopener') {
			await tab.waitForFunction(() => /go back to the app/.test(document.body.textContent));
			assert.equal(new URL(tab.url()).origin, APP);
		}
		await sleep(1500);
		const got = await evil.evaluate(() => JSON.stringify(window.got));
		console.log(`evil (${features || 'opener'})`, got);
		assert.equal(got, '[]');
		assert.equal(reports.length, 0);
	}
	console.log('PASS');
} finally {
	await context?.close().catch(() => {});
	for (const c of children) {
		try {
			process.kill(c.spawnargs[0] === 'xvfb-run' ? -c.pid : c.pid);
		} catch {}
	}
	for (const s of servers) s.close();
	await sleep(500);
	rmSync(tmp, {recursive: true, force: true});
}

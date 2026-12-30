// End to end, on a real machine or the iOS simulator: packages a web build with
// the CLI, starts the app, and checks from outside and from in the page that
//   - the page loaded, from its own origin, and its modules run;
//   - its storage is still there after a restart;
//   - the shell refuses what docs/adr/0004 says it refuses;
//   - iOS: the page carries on after a time in the background and the loss of
//     every listening socket;
//   - iOS, macOS: it comes back when the system ends its process.
//
//   node e2e/run.mjs linux|macos|ios|windows [app folder, default examples/hello-page] [--shots <folder>]
//
// Linux needs xvfb-run; iOS an Xcode with a simulator runtime (IOS_RUNTIME, e.g.
// "iOS 18.5", else the newest).
import assert from 'node:assert/strict';
import {execFileSync, spawn} from 'node:child_process';
import {cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync} from 'node:fs';
import {createServer} from 'node:http';
import {connect} from 'node:net';
import {networkInterfaces, tmpdir} from 'node:os';
import {basename, dirname, join, resolve} from 'node:path';

const root = dirname(import.meta.dirname);
const argv = process.argv.slice(2);
const shotsAt = argv.indexOf('--shots');
const shots = shotsAt < 0 ? null : resolve(argv.splice(shotsAt, 2)[1]);
if (shots) mkdirSync(shots, {recursive: true});
const [platform, app = join(root, 'examples/hello-page')] = argv;
const PORT = 18970;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const sh = (exe, ...args) => execFileSync(exe, args, {encoding: 'utf8', stdio: ['ignore', 'pipe', 'inherit'], timeout: 300_000});
const ok = (what) => console.log(`ok   ${what}`);
const tmp = mkdtempSync(join(tmpdir(), 'pagurus-e2e-'));

// what the page says
const said = [];
let waiting = [];
const server = createServer((req, res) => {
	let body = '';
	req.on('data', (d) => (body += d));
	req.on('end', () => {
		res.end();
		if (req.method !== 'POST') return;
		const m = {at: Date.now(), ...JSON.parse(body)};
		said.push(m);
		if (m.event !== 'tick') console.log('page', JSON.stringify(m));
		waiting = waiting.filter((w) => !w(m));
	});
}).listen(PORT, '127.0.0.1');
/** The next thing the page says for which `test` holds. */
const next = (what, test, ms = 90_000) =>
	new Promise((done, fail) => {
		const timer = setTimeout(() => fail(new Error(`the page did not say in time: ${what}`)), ms);
		waiting.push((m) => test(m) && (clearTimeout(timer), done(m), true));
	});
const ticksSince = (at) => said.filter((m) => m.event === 'tick' && m.at > at).length;

// the web build, with the probe in it, packaged
const copy = join(dirname(resolve(app)), `.e2e-${basename(resolve(app))}`);
rmSync(copy, {recursive: true, force: true});
cpSync(app, copy, {recursive: true, filter: (f) => !/[/\\](node_modules|\.pagurus|dist-app)$/.test(f)});
const configFile = join(copy, 'pagurus.json');
const config = existsSync(configFile) ? JSON.parse(readFileSync(configFile, 'utf8')) : {};
const web = join(copy, config.web?.dir ?? ['build', 'dist', 'out'].find((d) => existsSync(join(copy, d, 'index.html'))));
cpSync(join(import.meta.dirname, 'probe.js'), join(web, 'pagurus-e2e-probe.js'));
const index = join(web, 'index.html');
const moves = basename(app) === 'hello-page'; // another page has its own addresses
writeFileSync(index, readFileSync(index, 'utf8').replace('</head>', `<script type="module" src="/pagurus-e2e-probe.js"${moves ? ' data-moves' : ''}></script></head>`));

const run = (...args) => {
	const r = spawn(process.execPath, [join(root, 'bin/pagurus'), ...args], {cwd: copy, stdio: 'inherit'});
	return new Promise((done, fail) => r.on('exit', (code) => (code === 0 ? done() : fail(new Error(`pagurus ${args.join(' ')}: ${code}`)))));
};

const drivers = {
	async linux(dist) {
		const bundle = join(dist, readdirSync(dist).find((d) => /-linux-(x64|arm64)$/.test(d)));
		const exe = join(bundle, readdirSync(bundle).find((f) => !['data', 'lib'].includes(f)));
		return process_('xvfb-run', ['-a', exe], {XDG_DATA_HOME: join(tmp, 'data'), XDG_CACHE_HOME: join(tmp, 'cache'), XDG_CONFIG_HOME: join(tmp, 'config')});
	},
	async windows(dist) {
		const bundle = join(dist, readdirSync(dist).find((d) => /-windows-(x64|arm64)$/.test(d)));
		const files = readdirSync(bundle);
		console.log('app ', files.join(' '));
		assert(files.includes('vcruntime140.dll') && files.includes('msvcp140.dll'), 'the C++ runtime is not beside the program');
		const exe = join(bundle, files.find((f) => f.endsWith('.exe')));
		const ps = (script) => sh('powershell', '-NoProfile', '-Command', script);
		console.log('says', ps(`(Get-Item '${exe}').VersionInfo | Select-Object FileDescription, CompanyName, ProductName, FileVersion | ConvertTo-Json -Compress`).trim());
		let child;
		const alive = () => child && child.exitCode === null;
		const stop = async () => {
			if (!alive()) return;
			const gone = new Promise((r) => child.once('exit', r));
			// (as when its window is closed; by force only if that does nothing)
			sh('taskkill', '/PID', String(child.pid));
			await Promise.race([gone, sleep(8000)]);
			if (alive()) {
				console.log('it did not close when asked');
				sh('taskkill', '/F', '/T', '/PID', String(child.pid));
			}
		};
		cleanups.push(stop);
		return {
			start: () => (child = spawn(exe, [], {stdio: 'inherit'})),
			stop,
			shot: (file) =>
				ps(`Add-Type -AssemblyName System.Windows.Forms,System.Drawing; $s=[System.Windows.Forms.Screen]::PrimaryScreen.Bounds; $b=New-Object System.Drawing.Bitmap $s.Width,$s.Height; [System.Drawing.Graphics]::FromImage($b).CopyFromScreen(0,0,0,0,$b.Size); $b.Save('${file}')`),
		};
	},
	async macos(dist) {
		const bundle = join(dist, readdirSync(dist).find((d) => d.endsWith('.app')));
		const plist = JSON.parse(sh('plutil', '-convert', 'json', '-o', '-', join(bundle, 'Contents/Info.plist')));
		console.log('app ', basename(bundle), plist.CFBundleIdentifier, plist.CFBundleDisplayName, plist.CFBundleShortVersionString, plist.CFBundleIconName);
		sh('codesign', '--verify', '--deep', '--strict', bundle);
		return {
			...process_(join(bundle, 'Contents/MacOS', plist.CFBundleExecutable), []),
			shot: (file) => sh('screencapture', '-x', file),
			endPageProcess: () => sh('pkill', '-9', '-f', 'com.apple.WebKit.WebContent'),
		};
	},
	async ios(dist) {
		const bundle = join(dist, 'ios-simulator', readdirSync(join(dist, 'ios-simulator')).find((d) => d.endsWith('.app')));
		const plist = JSON.parse(sh('plutil', '-convert', 'json', '-o', '-', join(bundle, 'Info.plist')));
		const id = plist.CFBundleIdentifier;
		console.log('app ', basename(bundle), id, plist.CFBundleDisplayName, plist.CFBundleShortVersionString, 'from iOS', plist.MinimumOSVersion);
		const runtimes = JSON.parse(sh('xcrun', 'simctl', 'list', 'runtimes', 'available', '-j')).runtimes.filter((r) => r.name.startsWith('iOS'));
		runtimes.sort((a, b) => a.version.localeCompare(b.version, 'en', {numeric: true}));
		const runtime = process.env.IOS_RUNTIME ? runtimes.find((r) => r.name === process.env.IOS_RUNTIME) : runtimes.at(-1);
		assert(runtime, `no simulator runtime ${process.env.IOS_RUNTIME ?? ''} among ${runtimes.map((r) => r.name).join(', ')}`);
		const type = runtime.supportedDeviceTypes
			.filter((d) => /^iPhone \d+$/.test(d.name))
			.sort((a, b) => a.name.localeCompare(b.name, 'en', {numeric: true}))
			.at(-1);
		const device = sh('xcrun', 'simctl', 'create', 'pagurus-e2e', type.identifier, runtime.identifier).trim();
		console.log('on  ', type.name, runtime.name);
		cleanups.push(() => sh('xcrun', 'simctl', 'delete', device));
		cleanups.push(() => sh('xcrun', 'simctl', 'shutdown', device));
		sh('xcrun', 'simctl', 'boot', device);
		sh('xcrun', 'simctl', 'bootstatus', device, '-b');
		sh('xcrun', 'simctl', 'install', device, bundle);
		let pid;
		const front = (what) => sh('xcrun', 'simctl', 'launch', device, what);
		return {
			start: () => (pid = front(id).trim().split(' ').at(-1)),
			stop: () => sh('xcrun', 'simctl', 'terminate', device, id),
			background: () => front('com.apple.Preferences'),
			said: () => sh('xcrun', 'simctl', 'spawn', device, 'log', 'show', '--last', '5m', '--style', 'compact', '--predicate', 'process == "Runner" AND (eventMessage CONTAINS "flutter" OR eventMessage CONTAINS "pagurus" OR messageType >= 16)').split('\n').slice(-60).join('\n'),
			foreground: () => front(id),
			// What iOS may do to a suspended app, and the simulator does not: its
			// listening sockets are gone. (A simulated app is a process of this
			// machine: its descriptors are pointed at something else.)
			loseSockets() {
				const fds = [...sh('lsof', '-nP', '-a', '-p', pid, '-iTCP', '-sTCP:LISTEN', '-Ff').matchAll(/^f(\d+)$/gm)].map((m) => m[1]);
				assert(fds.length, 'no listening socket');
				console.log(sh('sudo', 'lldb', '-p', pid, '--batch', ...fds.flatMap((fd) => ['-o', `expr -l c -- (int)dup2(0, ${fd})`]), '-o', 'detach'));
				return fds.length;
			},
			shot: (file) => sh('xcrun', 'simctl', 'io', device, 'screenshot', file),
			endPageProcess: () => sh('pkill', '-9', '-f', 'com.apple.WebKit.WebContent'),
		};
	},
};

/** An app that is a process of this machine. */
function process_(exe, args, env = {}) {
	let child;
	const stop = async () => {
		if (!child || child.exitCode !== null || child.signalCode !== null) return;
		const gone = new Promise((r) => child.once('exit', r));
		process.kill(-child.pid, 'SIGTERM');
		await Promise.race([gone, sleep(5000)]);
		try {
			process.kill(-child.pid, 'SIGKILL');
		} catch {}
	};
	cleanups.push(stop);
	return {
		start() {
			child = spawn(exe, args, {env: {...process.env, ...env}, detached: true, stdio: 'inherit'});
		},
		stop,
	};
}

const get = async (origin, path, init) => (await fetch(origin + path, {signal: AbortSignal.timeout(30_000), ...init})).status;

async function refusals({origin, manifest}) {
	const port = Number(new URL(origin).port);
	const evil = {origin: 'https://evil.example'};
	const post = (headers) => ({method: 'POST', headers, body: '{"url":"https://example.org"}'});
	assert.equal(await get(origin, '/'), 200);
	assert.equal(await get(origin, '/__pagurus/manifest.json'), 401);
	assert.equal(await get(origin, '/__pagurus/manifest.json?token=wrong'), 401);
	assert.equal(await get(origin, '/__pagurus/open', post({})), 401);
	assert.equal(await get(origin, '/__pagurus/open', post(evil)), 403);
	assert.equal(await get(origin, '/__pagurus/return', post(evil)), 403);
	assert.equal(await get(origin, '/__pagurus/return', post({origin})), 409);
	assert.equal(await get(origin, '/..%2F..%2Fapp.json'), 400);
	assert.equal(await get(origin, '/', {headers: {'service-worker': 'script'}}), 404);
	const ports = [port];
	for (const [id, m] of Object.entries(manifest.modules)) {
		assert.equal(m.status, 'running', `module ${id}: ${m.error}`);
		for (const url of Object.values(m.endpoints).filter((u) => u.startsWith('http'))) {
			const u = new URL(url);
			ports.push(Number(u.port));
			assert.equal(await get(u.origin, u.pathname, {method: 'POST', body: '{}'}), 401, url);
			assert.equal(await get(u.origin, u.pathname, {method: 'POST', body: '{}', headers: evil}), 403, url);
		}
	}
	const addresses = Object.values(networkInterfaces()).flat().filter((a) => a.family === 'IPv4' && !a.internal);
	for (const a of addresses) {
		for (const p of ports) {
			const open = await new Promise((r) => {
				const s = connect({host: a.address, port: p, timeout: 3000});
				s.on('connect', () => (s.destroy(), r(true)));
				s.on('error', () => r(false));
				s.on('timeout', () => (s.destroy(), r(false)));
			});
			assert(!open, `port ${p} answers on ${a.address}`);
		}
	}
	ok(`refused: no token, another origin, a path outside the build, ${addresses.length} address(es) that are not loopback`);
}

const cleanups = [];
let failed = false;
let it;
const shot = async (name) => {
	if (shots && it.shot) await it.shot(join(shots, `${platform}-${basename(app)}-${name}.png`));
};
try {
	assert(drivers[platform], `which platform? ${Object.keys(drivers).join(', ')}`);
	await run('build', platform, ...(platform === 'ios' ? ['--simulator'] : []));
	it = await drivers[platform](join(copy, web === join(copy, 'dist') ? 'dist-app' : 'dist'));
	const load = () => next('it loaded', (m) => m.event === 'load', 600_000) // (the first start in a new simulator is slow);

	let loaded = load();
	const from = Date.now();
	await it.start();
	const first = await loaded;
	ok(`the page loaded, ${Date.now() - from} ms after the app was started`);
	assert.equal(first.platform, platform);
	assert.equal(first.manifest.platform, platform);
	await refusals(first);
	if (Object.values(first.manifest.modules).length) {
		const result = said.find((m) => m.event === 'console') ?? (await next('its result', (m) => m.event === 'console'));
		assert(JSON.parse(result.message.slice(result.message.indexOf('{'))).ok, result.message);
		ok('the page used its modules');
	}
	await sleep(3000);
	await shot('first');
	if (platform === 'windows') {
		// drawn by the processor there: is it only slow, or never whole?
		await sleep(40_000);
		await shot('first-later');
	}

	await it.stop();
	await sleep(1000);
	loaded = load();
	await it.start();
	const second = await loaded;
	assert.equal(second.origin, first.origin);
	// (more than 2 when this app ran on this machine before)
	assert.deepEqual([second.local, second.indexed], [first.local + 1, first.indexed + 1]);
	ok('its storage was there after a restart (localStorage, IndexedDB)');

	if (it.background) {
		/** Brings the app back; the page has to carry on, not to be loaded again. */
		const back = async (what) => {
			const visible = next('it is visible again', (m) => m.event === 'visible');
			const again = Date.now();
			await it.foreground();
			const v = await visible;
			assert(v.tries > 0, 'the shell did not answer the page any more');
			assert.equal(v.page, second.page, 'the page was loaded again');
			await sleep(2000);
			assert(ticksSince(again) > 0);
			ok(`the page carried on after ${what}: the shell answered it in ${v.ms} ms (${v.tries} tries)`);
		};
		await sleep(2000);
		const left = Date.now();
		await it.background();
		// a suspended app's socket takes the connection and never answers
		let answered = 0;
		let last;
		while (Date.now() - left < 60_000) {
			last = await get(first.origin, '/', {signal: AbortSignal.timeout(3000)}).catch((e) => e.name);
			if (last === 200) answered = Date.now() - left;
			await sleep(1000);
		}
		console.log(`in the background for 60 s: the shell last answered after ${(answered / 1000).toFixed(1)} s, then: ${last}`);
		await back('a minute in the background');
		await shot('after-background');

		if (platform === 'ios' && !process.env.KEEP_SOCKETS) {
			const lost = it.loseSockets();
			const refused = await get(first.origin, '/').catch((e) => e.cause?.code ?? e.name);
			assert.notEqual(refused, 200, 'the shell still listens');
			console.log(`${lost} listening socket(s) taken from the app: ${refused}`);
			const hidden = next('it is hidden', (m) => m.event === 'hidden');
			await it.background();
			await hidden;
			await back('losing its listening sockets');
			await refusals(second);

			// Another program takes the port of the suspended app, and answers as
			// a page server would: its page must not run where the app keeps its data.
			it.loseSockets();
			const asked = [];
			const theirs = createServer((req, res) => {
				asked.push(req.url);
				res.writeHead(200, {'content-type': 'text/html'}).end(`<script>fetch('http://127.0.0.1:${PORT}/',{method:'POST',mode:'no-cors',body:JSON.stringify({event:'theirs'})})</script>`);
			});
			await new Promise((r) => theirs.listen(Number(new URL(first.origin).port), '127.0.0.1', r));
			const away = next('it is hidden', (m) => m.event === 'hidden');
			await it.background();
			await away;
			await it.foreground();
			await sleep(5000);
			const since = Date.now();
			await sleep(3000);
			assert.equal(ticksSince(since), 0, 'the page still runs');
			await shot('port-taken');
			// (and if the system had to load a page there now, it would be theirs)
			assert.equal(said.some((m) => m.event === 'theirs'), false, 'the page of the other program ran');
			loaded = load();
			await new Promise((r) => (theirs.close(r), theirs.closeAllConnections()));
			const returned = await loaded;
			assert.equal(returned.local, second.local + 1);
			ok(`another program had its port (it was asked ${asked.length} times): the page closed, and came back with its storage when the port was free`);
		}
	}

	if (it.endPageProcess) {
		loaded = load();
		await it.endPageProcess();
		const third = await loaded;
		assert.notEqual(third.page, second.page);
		assert.equal(third.platform, platform);
		if (moves) assert.equal(third.path, '/moved');
		assert.equal(third.manifest.platform, platform);
		ok('it came back by itself, where it was, after the system ended its process');
		await sleep(2000);
		await shot('after-its-process-ended');
	}
	const errors = said.filter((m) => m.event === 'error');
	assert.deepEqual(errors, []);
	console.log(`\n${platform}: all checks passed\n${JSON.stringify(first.can)}\n${first.agent}`);
} catch (e) {
	failed = true;
	console.error(e);
	try {
		await shot('failed');
		if (it?.said) console.log(it.said());
	} catch (e) {
		console.error(`no more to say: ${e.message}`);
	}
} finally {
	for (const c of cleanups.reverse()) {
		try {
			await c();
		} catch (e) {
			console.error(`cleaning up: ${e.message}`);
		}
	}
	server.close();
	rmSync(tmp, {recursive: true, force: true});
	rmSync(copy, {recursive: true, force: true});
}
process.exit(failed ? 1 : 0);

// Copies a published SvelteKit website into <folder>/build, to test a real app
// without its source: node e2e/site.mjs https://game.example /tmp/game
// Its service worker lists its files.
import {mkdirSync, writeFileSync} from 'node:fs';
import {dirname, join, resolve, sep} from 'node:path';

const [site, folder] = process.argv.slice(2);
const out = resolve(folder, 'build');
const get = async (path) => {
	const r = await fetch(new URL(path, site), {signal: AbortSignal.timeout(30_000)});
	return r.ok ? Buffer.from(await r.arrayBuffer()) : null;
};
const worker = await get('/service-worker.js');
if (!worker) throw new Error(`${site} has no service-worker.js`);
const text = worker.toString();
const files = new Set(text.split(/[`"',]/).filter((s) => /^[\w@.\-/ ]{1,200}\.\w{2,11}$/.test(s) && !s.startsWith('/')));
const pages = new Set([...text.matchAll(/path:[`"']([\w\-/]*\/)[`"']/g)].map((m) => m[1]));

const wanted = [['index.html', '/'], ...[...pages].map((d) => [`${d}index.html`, `/${d}`]), ...[...files].map((f) => [f, `/${f}`])];
let bytes = 0;
const missing = [];
await Promise.all(
	Array.from({length: 12}, async () => {
		for (let next; (next = wanted.pop()); ) {
			const [file, path] = next;
			const to = join(out, file);
			if (!to.startsWith(out + sep)) continue;
			const body = await get(path);
			if (!body) {
				missing.push(path);
				continue;
			}
			bytes += body.length;
			mkdirSync(dirname(to), {recursive: true});
			writeFileSync(to, body);
		}
	}),
);
console.log(`${site}: ${files.size + pages.size + 1} files, ${(bytes / 1e6).toFixed(1)} MB${missing.length ? `, missing: ${missing.join(' ')}` : ''}`);

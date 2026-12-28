// Bundles the page with @etherplay/connect from a checkout (ETHERPLAY_CONNECT)
// until a release has `systemBrowser`.
import {createRequire} from 'node:module';
import {cpSync, mkdirSync, rmSync} from 'node:fs';
import {join} from 'node:path';

const checkout = process.env.ETHERPLAY_CONNECT;
if (!checkout) throw new Error('set ETHERPLAY_CONNECT to an etherplay-connect checkout with its packages built');
const vite = await import(createRequire(join(checkout, 'web/package.json')).resolve('vite').replace('index.cjs', 'dist/node/index.js'));
const here = import.meta.dirname;
rmSync(join(here, 'web'), {recursive: true, force: true});
mkdirSync(join(here, 'web'), {recursive: true});
await vite.build({
	configFile: false,
	root: join(here, 'src'),
	logLevel: 'warn',
	define: {
		__WEBSITE__: JSON.stringify(process.env.WEBSITE ?? 'http://localhost:5199'),
		__WALLET_HOST__: JSON.stringify(process.env.WALLET_HOST ?? 'http://localhost:50103'),
	},
	resolve: {
		alias: {
			'@etherplay/connect': join(checkout, 'packages/etherplay-connect'),
			'@pagurus/client': join(here, '../../packages/pagurus-client/index.js'),
		},
	},
	build: {target: 'esnext', outDir: join(here, 'web'), emptyOutDir: true},
});
// what the browser is sent back to; the same file a website using the bridge hosts
cpSync(join(checkout, 'web/public/_etherplay_accounts.html'), join(here, 'web/_etherplay_accounts.html'));

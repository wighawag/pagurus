// Sends a notification to the app, as a server would, with no server:
//   node send.mjs subscription.json "Hello" [--to /room/7] [--tag a] [--silent] [--ttl 86400]
// The file holds what "Copy the address" in the app gives; `-` reads it from the input.
import {readFileSync} from 'node:fs';
import {parseArgs} from 'node:util';
import {keys} from './keys.mjs';
import {send} from './webpush.mjs';

const {values, positionals} = parseArgs({
	allowPositionals: true,
	options: {to: {type: 'string', default: '/'}, tag: {type: 'string'}, silent: {type: 'boolean'}, ttl: {type: 'string', default: '86400'}},
});
const [file, title = 'Hello'] = positionals;
if (!file) throw new Error('usage: node send.mjs subscription.json "Hello" [--to /room/7] [--tag a] [--silent] [--ttl 86400]');
const subscription = JSON.parse(readFileSync(file === '-' ? 0 : file, 'utf8'));
const sent = new Date();
const answer = await send(subscription, JSON.stringify({
	web_push: 8030,
	notification: {
		title,
		body: `Sent at ${sent.toLocaleTimeString('en-GB')}`,
		navigate: new URL(values.to, 'https://hello-push.example.com').href,
		tag: values.tag,
		silent: values.silent,
		data: {title, sent: sent.getTime()},
	},
}), keys(), {ttl: Number(values.ttl)});
console.log(`${sent.toISOString()} ${answer.status} ${answer.statusText}`, answer.ok ? '' : (await answer.text()).slice(0, 300));
if (answer.status === 404 || answer.status === 410) console.log('This subscription is gone: the app was uninstalled, or has another one now.');
process.exitCode = answer.ok ? 0 : 1;

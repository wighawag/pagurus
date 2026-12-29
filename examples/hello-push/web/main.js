import {pushRegistration} from '/__pagurus/client.js';
import {applicationServerKey} from './key.js';

const $ = (id) => document.getElementById(id);
const time = (ms) => new Date(ms).toLocaleTimeString('en-GB');
const push = await pushRegistration();

// What came, kept: it is read in the morning.
const log = JSON.parse(localStorage.getItem('log') ?? '[]');
function add(line) {
	log.unshift({at: Date.now(), line});
	localStorage.setItem('log', JSON.stringify(log.slice(0, 100)));
	showLog();
}
function showLog() {
	$('log').replaceChildren(...log.map(({at, line}) => {
		const li = document.createElement('li');
		const when = document.createElement('small');
		when.textContent = ` (${new Date(at).toLocaleString('en-GB')})`;
		li.append(line, when); // as text: it is what somebody sent
		return li;
	}));
}
const came = (title, data, at) => {
	const sent = Number(data?.sent);
	return `"${title}", ${sent ? `sent ${time(sent)}, ` : ''}came ${time(at)}${sent ? `, ${((at - sent) / 1000).toFixed(1)} s later` : ''}`;
};

async function show() {
	const subscription = await push?.pushManager.getSubscription();
	const {when, message} = push?.support ?? {when: 'none', message: 'this is a browser, not the app'};
	$('state').textContent = when === 'none' ? `No notifications here: ${message}` : subscription ? 'Notifications are on' : `Notifications are off (permission: ${push.permission})`;
	$('page').textContent = `Page: ${location.pathname}`;
	$('on').hidden = when === 'none' || !!subscription;
	$('off').hidden = $('copy').hidden = $('where').hidden = !subscription;
	$('subscription').value = subscription ? JSON.stringify(subscription) : '';
}

async function run(action) {
	$('error').textContent = '';
	try {
		await action();
	} catch (e) {
		$('error').textContent = `${e.name}: ${e.message}`;
	}
	await show();
}
$('on').onclick = () => run(() => push.pushManager.subscribe({userVisibleOnly: true, applicationServerKey}));
$('off').onclick = () => run(async () => (await push.pushManager.getSubscription())?.unsubscribe());
$('copy').onclick = () => run(async () => {
	$('subscription').select();
	await navigator.clipboard.writeText($('subscription').value);
	$('copy').textContent = 'Copied';
});

push?.onClick(({url, data, timestamp}) => {
	if (url) history.pushState(null, '', url);
	add(`Tapped: ${came(data?.title ?? 'a notification', data, timestamp)}${url ? `, leads to ${new URL(url).pathname}` : ''}`);
	show();
});
push?.onPush(({notification: {title, body, data}}) => {
	$('card').hidden = false;
	$('card').textContent = `${title}: ${body ?? ''}`;
	setTimeout(() => ($('card').hidden = true), 8000);
	add(`In front: ${came(title, data, Date.now())}`);
});
push?.onChange(({oldSubscription}) => {
	// here a real app registers the new one with its server
	if (oldSubscription) add('The system changed the address: copy it again');
	show();
});
showLog();
await show();
// for e2e/run.mjs, which looks for it on the console
console.log('PAGURUS_PUSH ' + JSON.stringify({ok: !!push && !['failed', 'not-in-this-app'].includes(push.support.reason), support: push?.support}));

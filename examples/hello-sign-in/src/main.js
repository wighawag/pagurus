// The same page as a website and as a packaged app: in the shell it signs in
// through the user's browser, and asks for the WEBSITE's account.
import {createConnection} from '@etherplay/connect';
import {shell, systemBrowser} from '@pagurus/client';

const WEBSITE = __WEBSITE__;
const connection = createConnection({
	walletHost: __WALLET_HOST__,
	chainInfo: {
		id: 31337,
		name: 'local',
		rpcUrls: {default: {http: ['http://localhost:8545']}},
		nativeCurrency: {name: 'Ether', symbol: 'ETH', decimals: 18},
	},
	autoConnect: false,
	signingOrigin: WEBSITE,
	systemBrowser: systemBrowser(),
});

const show = (s) => (document.getElementById('state').textContent = s);
const copy = document.getElementById('copy');
let state;
connection.subscribe((s) => {
	state = s;
	copy.hidden = !s.signInUrl;
	copy.textContent = 'copy the link for another browser';
	show(`${s.step} ${s.account?.address ?? ''} ${s.account?.signer?.address ?? ''} ${s.error?.message ?? ''}`);
});
const signIn = () => connection.connect({type: 'mnemonic', mnemonic: undefined, index: undefined}, {doNotStoreLocally: true});
document.getElementById('google').onclick = () =>
	connection.connect({type: 'oauth', provider: {id: 'google'}, usePopup: false}, {doNotStoreLocally: true});
// For a wallet that is in another browser of this device: the answer comes back the same way.
copy.onclick = async () => {
	try {
		await navigator.clipboard.writeText(state.signInUrl);
		copy.textContent = 'copied';
	} catch (e) {
		copy.textContent = `could not copy: ${e.message}`;
	}
};
document.getElementById('sign-in').onclick = signIn;
document.getElementById('cancel').onclick = () => connection.cancel();

// For the end to end tests. On Linux the page drives itself, since e2e.mjs can
// click in the browser and not in the WebView. Addresses only: an account holds private keys.
window.connection = connection;
window.report = async (label) => {
	await signIn();
	const r = {label, step: state.step, account: state.account?.address, signer: state.account?.signer?.address, error: state.error?.cause?.type ?? state.error?.message};
	console.log(`E2E ${JSON.stringify(r)}`);
	return r;
};
if (shell()?.platform === 'linux') {
	await window.report('approved');
	connection.disconnect?.();
	await window.report('refused in the browser');
	const elsewhere = window.report('approved in another browser');
	let link;
	const stop = connection.subscribe((s) => {
		if (!s.signInUrl || s.signInUrl === link) return;
		link = s.signInUrl;
		console.log(`E2E ${JSON.stringify({label: 'link', url: link})}`);
	});
	await elsewhere;
	stop();
	connection.disconnect?.();
	setTimeout(() => connection.cancel(), 3000);
	await window.report('cancelled in the app');
	console.log('E2E {"label":"end"}');
}

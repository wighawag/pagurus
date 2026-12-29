// The key pair of this example's own "server" (send.mjs): made once, kept in
// keys.local.json, its public half given to the page. An app that was built with
// one pair only takes messages sent with it.
import {existsSync, readFileSync, writeFileSync} from 'node:fs';
import {generateKeyPairSync} from 'node:crypto';
import {join} from 'node:path';

const file = join(import.meta.dirname, 'keys.local.json');
export function keys() {
	if (!existsSync(file)) {
		const {privateKey} = generateKeyPairSync('ec', {namedCurve: 'P-256'});
		writeFileSync(file, JSON.stringify(privateKey.export({format: 'jwk'})), {mode: 0o600});
	}
	const jwk = JSON.parse(readFileSync(file, 'utf8'));
	const publicKey = Buffer.concat([Buffer.from([4]), Buffer.from(jwk.x, 'base64url'), Buffer.from(jwk.y, 'base64url')]);
	return {jwk, publicKey};
}

if (import.meta.main) {
	writeFileSync(join(import.meta.dirname, 'web/key.js'), `export const applicationServerKey = '${keys().publicKey.toString('base64url')}';\n`);
}

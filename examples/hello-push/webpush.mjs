// A Web Push message as a server sends it, with node:crypto alone: encrypted for
// the subscription (RFC 8291, `aes128gcm` of RFC 8188), signed with the server's
// key (RFC 8292).
import {createCipheriv, createECDH, createPrivateKey, hkdfSync, randomBytes, sign} from 'node:crypto';

const b64 = (data) => Buffer.from(data).toString('base64url');

/** `as` and `salt`: only for the RFC's own example, which fixes them. */
export function encrypt(text, {p256dh, auth}, as = randomKey(), salt = randomBytes(16)) {
	const to = Buffer.from(p256dh, 'base64url');
	const from = as.getPublicKey();
	const secret = hkdfSync('sha256', as.computeSecret(to), Buffer.from(auth, 'base64url'), Buffer.concat([Buffer.from('WebPush: info\0'), to, from]), 32);
	const derive = (info, length) => Buffer.from(hkdfSync('sha256', Buffer.from(secret), salt, Buffer.from(`Content-Encoding: ${info}\0`), length));
	const cipher = createCipheriv('aes-128-gcm', derive('aes128gcm', 16), derive('nonce', 12));
	const size = Buffer.alloc(4);
	size.writeUInt32BE(4096);
	return Buffer.concat([salt, size, Buffer.from([from.length]), from, cipher.update(text), cipher.update(Buffer.from([2])), cipher.final(), cipher.getAuthTag()]);
}

function randomKey() {
	const key = createECDH('prime256v1');
	key.generateKeys();
	return key;
}

export async function send(subscription, text, {jwk, publicKey}, {ttl = 86400, urgency = 'high'} = {}) {
	const claims = [{typ: 'JWT', alg: 'ES256'}, {
		aud: new URL(subscription.endpoint).origin,
		exp: Math.floor(Date.now() / 1000) + 12 * 3600,
		sub: 'https://github.com/wighawag/pagurus',
	}].map((part) => b64(JSON.stringify(part))).join('.');
	const signature = sign('sha256', Buffer.from(claims), {key: createPrivateKey({key: jwk, format: 'jwk'}), dsaEncoding: 'ieee-p1363'});
	return fetch(subscription.endpoint, {
		method: 'POST',
		headers: {
			authorization: `vapid t=${claims}.${b64(signature)}, k=${b64(publicKey)}`,
			'content-encoding': 'aes128gcm',
			'content-type': 'application/octet-stream',
			ttl: String(ttl),
			urgency,
		},
		body: encrypt(text, subscription.keys),
	});
}

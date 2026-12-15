#!/usr/bin/env node
// Registers an iPhone or iPad on the Apple Developer account so development profiles
// include it. Uses the App Store Connect API key from .env (same as ship.sh).
//
//   node asc-register-device.mjs [udid] [name]
//
// Default: the iPhone 15 Pro. Idempotent: prints the existing record if the
// UDID is already registered.
import { createSign, createPrivateKey } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';

try { process.loadEnvFile(new URL(".env", import.meta.url)); } catch {}

const UDID = process.argv[2];
if (!UDID) { console.error('usage: node asc-register-device.mjs <udid> [name]'); process.exit(2); }
const NAME = process.argv[3] ?? 'iPhone 15 Pro';
const API = 'https://api.appstoreconnect.apple.com/v1';

async function token() {
	const keyId = process.env.APPSTORECONNECT_KEY_ID;
	const issuerId = process.env.APPSTORECONNECT_ISSUER_ID;
	if (!keyId || !issuerId) throw new Error('APPSTORECONNECT_KEY_ID / _ISSUER_ID missing');
	const p8 = await readFile(`${homedir()}/.appstoreconnect/private_keys/AuthKey_${keyId}.p8`, 'utf8');
	const now = Math.floor(Date.now() / 1000);
	const enc = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
	const unsigned = `${enc({ alg: 'ES256', kid: keyId, typ: 'JWT' })}.${enc({ iss: issuerId, iat: now, exp: now + 900, aud: 'appstoreconnect-v1' })}`;
	const sig = createSign('SHA256').update(unsigned).sign({ key: createPrivateKey(p8), dsaEncoding: 'ieee-p1363' });
	return `${unsigned}.${sig.toString('base64url')}`;
}

async function call(method, path, body) {
	const res = await fetch(`${API}${path}`, {
		method,
		headers: { Authorization: `Bearer ${await token()}`, 'Content-Type': 'application/json' },
		body: body ? JSON.stringify(body) : undefined,
	});
	const json = await res.json().catch(() => ({}));
	if (!res.ok) {
		const detail = (json.errors ?? []).map((e) => `${e.title}: ${e.detail}`).join('\n  ');
		throw new Error(`${method} ${path} -> ${res.status}\n  ${detail}`);
	}
	return json;
}

const found = await call('GET', `/devices?filter[udid]=${UDID}&limit=1`);
const existing = found.data?.[0];
if (existing) {
	console.log('already registered:', existing.attributes.name, existing.attributes.udid, existing.attributes.status);
} else {
	const made = await call('POST', '/devices', {
		data: { type: 'devices', attributes: { name: NAME, udid: UDID, platform: 'IOS' } },
	});
	console.log('registered:', made.data.attributes.name, made.data.attributes.udid, made.data.attributes.status);
}

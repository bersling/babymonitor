#!/usr/bin/env node
// Registers Moonwave on the developer account, fills in its App Store listing and submits it.
//
//   node asc-store.mjs status          # bundle id, app record, versions, builds
//   node asc-store.mjs bundle-id       # register com.bersling.babymonitor (before creating the app record)
//   node asc-store.mjs metadata        # description, what's new, keywords, promo text, support URL, copyright
//   node asc-store.mjs app-info        # subtitle, privacy policy URL, categories
//   node asc-store.mjs age-rating      # the questionnaire, all "none"
//   node asc-store.mjs screenshots     # store/screenshots/{iphone,ipad}/*.png
//   node asc-store.mjs review-detail   # contact (from .env) and notes for App Review
//   node asc-store.mjs build           # attach the build with the number in project.yml, once it's processed
//   node asc-store.mjs submit          # send the version to review
//   node asc-store.mjs withdraw        # take it back out of review, to change something
//
// The app record itself, App Privacy, and Pricing and Availability only exist in the web UI.
// Credentials and the review contact come from .env (gitignored): APPSTORECONNECT_KEY_ID,
// APPSTORECONNECT_ISSUER_ID, optional APPSTORECONNECT_P8, ASC_REVIEW_FIRST_NAME, ASC_REVIEW_LAST_NAME,
// ASC_REVIEW_PHONE, ASC_REVIEW_EMAIL.

import { createSign, createPrivateKey, createHash } from 'node:crypto';
import { readFile, readdir } from 'node:fs/promises';
import { homedir } from 'node:os';

try { process.loadEnvFile(new URL('.env', import.meta.url)); } catch {}

const API = 'https://api.appstoreconnect.apple.com/v1';
const BUNDLE_ID = 'com.bersling.babymonitor';
// The version being released is the one in project.yml.
const PROJECT = await readFile(new URL('project.yml', import.meta.url), 'utf8');
const VERSION = PROJECT.match(/MARKETING_VERSION: "(.+)"/)[1];
const BUILD = PROJECT.match(/CURRENT_PROJECT_VERSION: "(.+)"/)[1];
const LOCALE = 'en-US';
const PRIVACY_POLICY_URL = 'https://github.com/bersling/babymonitor/blob/main/PRIVACY.md';

const LISTING = {
	subtitle: 'Babyphone · listen, talk, see',
	description: `Two iPhones or iPads make a baby monitor. One stays in the child's room and listens. The other comes with you and plays what it hears. The two connect to each other directly, over your Wi-Fi or Bluetooth. For the times away from home, turn on the internet connection, encrypted from one device to the other. No account, nothing is recorded.

• Listen all the time, or only when the room gets loud
• Set the noise level yourself; when it is crossed the parent device vibrates and sends a notification
• Hold to talk: your voice comes out of the child's device
• See the volume of the child's device and change it from yours
• Video when you want it, from the front or back camera
• Four ways to connect: Wi-Fi, Bluetooth, direct Wi-Fi without a router, and internet. Turn each on or off and choose the order. The app always shows which one is in use
• Alarm on the parent device when the connection drops
• Battery level of the child's device
• A dark screen or a warm night light in the child's room
• Keeps working with the parent phone locked, and while you listen to music
• Paired and encrypted: only the devices that scanned the child unit's code can listen

Video needs Wi-Fi or direct Wi-Fi. Bluetooth and internet carry sound only.

Getting started: install Moonwave on both devices. Choose "Child unit" on one and "Parent unit" on the other. The child unit shows a code; scan it once with the parent unit. After that they find each other by themselves.

Moonwave is a convenience, not a medical device or a safety device. It does not replace looking after your child. Keep the child unit plugged in and out of the child's reach.`,
	// Of the current version; the App Store shows it on the update.
	whatsNew: `• When the Wi-Fi fails or keeps the devices apart, Bluetooth takes over nearby.
• Listen and talk from anywhere: turn on "Internet" and the two devices connect over the internet, encrypted from one to the other. It stays off until you do.
• Direct Wi-Fi reaches further than Bluetooth and works without a router. It's off until you turn it on.
• No more whistling when the two devices are close to each other.
• No alarm when you end child mode yourself, just a notification.
• A new Connections screen shows which connection is in use and the pros and cons of each. Drag to choose the order.
• Install the update on both devices.`,
	keywords: 'babyphone,baby,monitor,wifi,wlan,audio,video,camera,crying,sleep,toddler,nursery,intercom,parents',
	promotionalText: 'Two phones, no account: hear the nursery from anywhere in the house, or on the go, and talk back.',
	supportUrl: 'https://github.com/bersling/babymonitor',
	copyright: '2026 Daniel Niederberger',
	categories: { primary: 'LIFESTYLE', secondary: 'UTILITIES' },
};

const REVIEW_NOTES = `Moonwave needs two devices (iPhone or iPad, any mix). There is no account. On the same Wi-Fi network the devices find each other with Bonjour and connect directly. Without a shared Wi-Fi they connect over Bluetooth, or over the internet through a small relay we run, if the user turns that on. For the review, please start with both on the same Wi-Fi.

1. Device A: open Moonwave, choose "Child unit", allow the microphone, local network and Bluetooth access. It shows a pairing code (a QR code).
2. Device B: open Moonwave, choose "Parent unit", allow local network and Bluetooth access and notifications. Tap "Scan code", allow the camera and point it at device A's code. Within a few seconds device B shows the child unit's name and plays what device A hears.
   Without a camera: tap "Copy code" on device A and "Paste" on device B (Universal Clipboard, same Apple Account).
3. On device B, turn "Video" on to see device A's camera, and hold the button at the bottom ("Hold to talk") to speak through device A.
   "Volume on the child unit" on device B shows device A's volume, and moving the slider changes it. Turn device A's volume all the way down with its buttons, and device B shows a warning with "Turn up" above "Hold to talk".
4. Lock device B: the sound keeps playing. That is what the audio background mode is for.
5. Quit the app on device A: after about 10 seconds device B sounds a connection-lost alarm. Holding "Hold to stop" on device A instead ends child mode on purpose, so device B only says that it was stopped.
6. New in 1.2: tap the status line on either device to open "Connections". It lists Wi-Fi, Bluetooth, Direct Wi-Fi and Internet with a switch each and shows which one is in use. Wi-Fi and Bluetooth are on at first. To see the internet connection, turn on "Internet" there and drag it to the top: after a few seconds the status line says "Internet". Drag Wi-Fi back to the top afterwards. Video is not available over Bluetooth and internet.

The Bluetooth background modes are for the Bluetooth connection between the two units: the child unit stays reachable and the parent unit keeps playing with the screen locked. The app only connects to the other Moonwave device, not to accessories.

With both devices next to each other the sound is quieter on purpose, so that speaker and microphone don't howl. Device B then says "The child unit is close, so the sound is turned down." In another room it plays at full volume.

Every connection is encrypted with the key from the pairing code, so a device that hasn't scanned the code can't connect, and the relay can't listen. The relay stores nothing. "Pair a parent unit" on device A shows the code again; "New code" there unpairs all parent units.

To change a device's role, hold "Hold to stop" (child) or "Hold to leave parent mode" (parent) for two seconds.`;

function env(name) {
	const value = process.env[name];
	if (!value) throw new Error(`missing ${name} in .env`);
	return value;
}

async function token() {
	const keyId = env('APPSTORECONNECT_KEY_ID');
	const p8Path = process.env.APPSTORECONNECT_P8 ?? `${homedir()}/.appstoreconnect/private_keys/AuthKey_${keyId}.p8`;
	const p8 = await readFile(p8Path, 'utf8');
	const now = Math.floor(Date.now() / 1000);
	const encode = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
	const head = encode({ alg: 'ES256', kid: keyId, typ: 'JWT' });
	const body = encode({ iss: env('APPSTORECONNECT_ISSUER_ID'), iat: now, exp: now + 900, aud: 'appstoreconnect-v1' });
	const signer = createSign('SHA256');
	signer.update(`${head}.${body}`);
	const sig = signer.sign({ key: createPrivateKey(p8), dsaEncoding: 'ieee-p1363' });
	return `${head}.${body}.${sig.toString('base64url')}`;
}

async function call(method, path, body) {
	const res = await fetch(path.startsWith('http') ? path : `${API}${path}`, {
		method,
		headers: { Authorization: `Bearer ${await token()}`, 'Content-Type': 'application/json' },
		body: body ? JSON.stringify(body) : undefined,
	});
	const text = await res.text();
	const json = text ? JSON.parse(text) : {};
	if (!res.ok) {
		const detail = (json.errors ?? []).map((e) => `${e.title}: ${e.detail}`).join('\n  ');
		throw new Error(`${method} ${path} -> ${res.status}\n  ${detail || text}`);
	}
	return json;
}

async function findBundleId() {
	const found = await call('GET', `/bundleIds?filter[identifier]=${BUNDLE_ID}&limit=5`);
	return found.data.find((b) => b.attributes.identifier === BUNDLE_ID);
}

async function findApp() {
	const found = await call('GET', `/apps?filter[bundleId]=${BUNDLE_ID}&limit=1`);
	return found.data[0];
}

async function appId() {
	const app = await findApp();
	if (!app) throw new Error('no app record yet: create it in App Store Connect (see STORE.md)');
	return app.id;
}

async function version() {
	const id = await appId();
	const found = await call('GET', `/apps/${id}/appStoreVersions?filter[platform]=IOS&limit=10`);
	const match = found.data.find((v) => v.attributes.versionString === VERSION);
	if (match) return match;
	const made = await call('POST', '/appStoreVersions', {
		data: {
			type: 'appStoreVersions',
			attributes: { platform: 'IOS', versionString: VERSION },
			relationships: { app: { data: { type: 'apps', id } } },
		},
	});
	console.log('created version', VERSION);
	return made.data;
}

async function localisation(versionId) {
	const list = await call('GET', `/appStoreVersions/${versionId}/appStoreVersionLocalizations?limit=20`);
	const match = list.data.find((l) => l.attributes.locale === LOCALE);
	if (match) return match;
	const made = await call('POST', '/appStoreVersionLocalizations', {
		data: {
			type: 'appStoreVersionLocalizations',
			attributes: { locale: LOCALE },
			relationships: { appStoreVersion: { data: { type: 'appStoreVersions', id: versionId } } },
		},
	});
	return made.data;
}

async function appInfo() {
	const infos = await call('GET', `/apps/${await appId()}/appInfos?limit=5`);
	const editable = infos.data.find((i) => i.attributes.appStoreState === 'PREPARE_FOR_SUBMISSION');
	return editable ?? infos.data[0];
}

async function status() {
	const bundle = await findBundleId();
	console.log('bundle id :', bundle ? `${BUNDLE_ID} registered (${bundle.attributes.name})` : 'not registered');
	const app = await findApp();
	if (!app) { console.log('app       : no record yet'); return; }
	console.log('app       :', app.attributes.name, '| id', app.id);
	const versions = await call('GET', `/apps/${app.id}/appStoreVersions?limit=5`);
	for (const v of versions.data) {
		console.log('version   :', v.attributes.platform, v.attributes.versionString, '|', v.attributes.appStoreState,
			'| release', v.attributes.releaseType ?? '?');
	}
	const builds = await call('GET', `/builds?filter[app]=${app.id}&sort=-uploadedDate&limit=5`);
	for (const b of builds.data) console.log('build     :', b.attributes.version, '|', b.attributes.processingState);
	if (builds.data.length === 0) console.log('build     : none yet');
	const v = versions.data.find((x) => x.attributes.versionString === VERSION);
	if (!v) return;
	const sets = await call('GET', `/appStoreVersionLocalizations/${(await localisation(v.id)).id}/appScreenshotSets?limit=20`);
	for (const set of sets.data) {
		const shots = await call('GET', `/appScreenshotSets/${set.id}/appScreenshots?limit=20`);
		const states = shots.data.map((s) => s.attributes.assetDeliveryState?.state ?? '?');
		const count = Object.entries(Object.groupBy(states, (x) => x)).map(([k, l]) => `${l.length} ${k}`).join(', ');
		console.log('screenshots:', set.attributes.screenshotDisplayType, '|', count || 'none');
	}
}

async function bundleId() {
	const existing = await findBundleId();
	if (existing) { console.log('bundle id already registered'); return; }
	await call('POST', '/bundleIds', {
		data: { type: 'bundleIds', attributes: { identifier: BUNDLE_ID, name: 'Moonwave', platform: 'IOS' } },
	});
	console.log('registered', BUNDLE_ID);
}

async function metadata() {
	const v = await version();
	const l = await localisation(v.id);
	await call('PATCH', `/appStoreVersionLocalizations/${l.id}`, {
		data: {
			type: 'appStoreVersionLocalizations',
			id: l.id,
			attributes: {
				description: LISTING.description,
				whatsNew: LISTING.whatsNew,
				keywords: LISTING.keywords,
				promotionalText: LISTING.promotionalText,
				supportUrl: LISTING.supportUrl,
			},
		},
	});
	await call('PATCH', `/appStoreVersions/${v.id}`, {
		data: { type: 'appStoreVersions', id: v.id, attributes: { copyright: LISTING.copyright, releaseType: 'AFTER_APPROVAL' } },
	});
	console.log('wrote description, what\'s new, keywords, promo text, support URL, copyright');
}

async function appInfoCommand() {
	const info = await appInfo();
	const locs = await call('GET', `/appInfos/${info.id}/appInfoLocalizations?limit=10`);
	const l = locs.data.find((x) => x.attributes.locale === LOCALE) ?? locs.data[0];
	await call('PATCH', `/appInfoLocalizations/${l.id}`, {
		data: {
			type: 'appInfoLocalizations',
			id: l.id,
			attributes: { subtitle: LISTING.subtitle, privacyPolicyUrl: PRIVACY_POLICY_URL },
		},
	});
	await call('PATCH', `/appInfos/${info.id}`, {
		data: {
			type: 'appInfos',
			id: info.id,
			relationships: {
				primaryCategory: { data: { type: 'appCategories', id: LISTING.categories.primary } },
				secondaryCategory: { data: { type: 'appCategories', id: LISTING.categories.secondary } },
			},
		},
	});
	// Code, icon, sounds and the screenshots' demo picture are all made for this app.
	const app = await appId();
	await call('PATCH', `/apps/${app}`, {
		data: { type: 'apps', id: app, attributes: { contentRightsDeclaration: 'DOES_NOT_USE_THIRD_PARTY_CONTENT' } },
	});
	console.log('wrote subtitle, privacy policy URL, categories, content rights');
}

async function ageRating() {
	const info = await appInfo();
	const rel = await call('GET', `/appInfos/${info.id}/ageRatingDeclaration`);
	const id = rel.data?.id;
	if (!id) throw new Error('no age rating declaration');
	const none = Object.fromEntries([
		'alcoholTobaccoOrDrugUseOrReferences', 'contests', 'gamblingSimulated', 'horrorOrFearThemes',
		'matureOrSuggestiveThemes', 'medicalOrTreatmentInformation', 'profanityOrCrudeHumor',
		'sexualContentGraphicAndNudity', 'sexualContentOrNudity', 'violenceCartoonOrFantasy',
		'violenceRealistic', 'violenceRealisticProlongedGraphicOrSadistic', 'gunsOrOtherWeapons',
	].map((k) => [k, 'NONE']));
	const no = Object.fromEntries([
		'gambling', 'unrestrictedWebAccess', 'lootBox', 'advertising', 'messagingAndChat',
		'userGeneratedContent', 'parentalControls', 'ageAssurance', 'healthOrWellnessTopics', 'socialMedia',
	].map((k) => [k, false]));
	await call('PATCH', `/ageRatingDeclarations/${id}`, {
		data: { type: 'ageRatingDeclarations', id, attributes: { ...none, ...no, kidsAgeBand: null } },
	});
	console.log('age rating: nothing objectionable');
}

// iPhone 6.9"/6.7" (1320x2868 or 1290x2796) and iPad 13" (2064x2752 or 2048x2732)
const SCREENSHOT_SETS = { iphone: 'APP_IPHONE_67', ipad: 'APP_IPAD_PRO_3GEN_129' };

async function screenshots() {
	const v = await version();
	const l = await localisation(v.id);
	const sets = await call('GET', `/appStoreVersionLocalizations/${l.id}/appScreenshotSets?limit=20`);
	for (const [folder, displayType] of Object.entries(SCREENSHOT_SETS)) {
		const dir = `store/screenshots/${folder}`;
		const names = (await readdir(dir).catch(() => [])).filter((f) => f.endsWith('.png')).sort();
		if (names.length === 0) { console.log(`${dir}: no screenshots, skipped`); continue; }
		let set = sets.data.find((s) => s.attributes.screenshotDisplayType === displayType);
		if (!set) {
			set = (await call('POST', '/appScreenshotSets', {
				data: {
					type: 'appScreenshotSets',
					attributes: { screenshotDisplayType: displayType },
					relationships: { appStoreVersionLocalization: { data: { type: 'appStoreVersionLocalizations', id: l.id } } },
				},
			})).data;
		}
		// replace whatever is there, so re-running uploads the current files
		const existing = await call('GET', `/appScreenshotSets/${set.id}/appScreenshots?limit=20`);
		for (const s of existing.data) await call('DELETE', `/appScreenshots/${s.id}`);
		for (const name of names) {
			const bytes = await readFile(`${dir}/${name}`);
			const reserved = await call('POST', '/appScreenshots', {
				data: {
					type: 'appScreenshots',
					attributes: { fileName: name, fileSize: bytes.length },
					relationships: { appScreenshotSet: { data: { type: 'appScreenshotSets', id: set.id } } },
				},
			});
			for (const op of reserved.data.attributes.uploadOperations) {
				const headers = Object.fromEntries(op.requestHeaders.map((h) => [h.name, h.value]));
				const put = await fetch(op.url, { method: op.method, headers, body: bytes.subarray(op.offset, op.offset + op.length) });
				if (!put.ok) throw new Error(`upload of ${name} failed: ${put.status}`);
			}
			await call('PATCH', `/appScreenshots/${reserved.data.id}`, {
				data: {
					type: 'appScreenshots',
					id: reserved.data.id,
					attributes: { uploaded: true, sourceFileChecksum: createHash('md5').update(bytes).digest('hex') },
				},
			});
			console.log('uploaded', `${folder}/${name}`);
		}
	}
}

async function reviewDetail() {
	const v = await version();
	const attributes = {
		contactFirstName: env('ASC_REVIEW_FIRST_NAME'),
		contactLastName: env('ASC_REVIEW_LAST_NAME'),
		contactPhone: env('ASC_REVIEW_PHONE'),
		contactEmail: env('ASC_REVIEW_EMAIL'),
		notes: REVIEW_NOTES,
		demoAccountRequired: false,
	};
	const existing = await call('GET', `/appStoreVersions/${v.id}/appStoreReviewDetail`).catch(() => null);
	if (existing?.data?.id) {
		await call('PATCH', `/appStoreReviewDetails/${existing.data.id}`, {
			data: { type: 'appStoreReviewDetails', id: existing.data.id, attributes },
		});
	} else {
		await call('POST', '/appStoreReviewDetails', {
			data: {
				type: 'appStoreReviewDetails',
				attributes,
				relationships: { appStoreVersion: { data: { type: 'appStoreVersions', id: v.id } } },
			},
		});
	}
	console.log('wrote the App Review contact and notes');
}

async function attachBuild() {
	const v = await version();
	const builds = await call('GET', `/builds?filter[app]=${await appId()}&filter[preReleaseVersion.version]=${VERSION}&sort=-uploadedDate&limit=10`);
	const ready = builds.data.find((b) => b.attributes.version === BUILD && b.attributes.processingState === 'VALID');
	if (!ready) { console.log(`build ${BUILD} isn't processed yet; wait and try again`); return; }
	await call('PATCH', `/appStoreVersions/${v.id}/relationships/build`, { data: { type: 'builds', id: ready.id } });
	console.log('attached build', ready.attributes.version);
}

async function submit() {
	const id = await appId();
	const v = await version();
	const made = await call('POST', '/reviewSubmissions', {
		data: {
			type: 'reviewSubmissions',
			attributes: { platform: 'IOS' },
			relationships: { app: { data: { type: 'apps', id } } },
		},
	}).catch(async (error) => {
		// one open submission at a time; reuse it
		const open = await call('GET', `/apps/${id}/reviewSubmissions?filter[state]=READY_FOR_REVIEW,WAITING_FOR_REVIEW,UNRESOLVED_ISSUES&limit=1`);
		if (open.data?.[0]) return { data: open.data[0] };
		throw error;
	});
	await call('POST', '/reviewSubmissionItems', {
		data: {
			type: 'reviewSubmissionItems',
			relationships: {
				reviewSubmission: { data: { type: 'reviewSubmissions', id: made.data.id } },
				appStoreVersion: { data: { type: 'appStoreVersions', id: v.id } },
			},
		},
	});
	await call('PATCH', `/reviewSubmissions/${made.data.id}`, {
		data: { type: 'reviewSubmissions', id: made.data.id, attributes: { submitted: true } },
	});
	console.log('submitted for review');
}

async function withdraw() {
	const open = await call('GET', `/apps/${await appId()}/reviewSubmissions?filter[state]=WAITING_FOR_REVIEW,IN_REVIEW,UNRESOLVED_ISSUES&limit=5`);
	if (open.data.length === 0) { console.log('nothing in review'); return; }
	for (const s of open.data) {
		await call('PATCH', `/reviewSubmissions/${s.id}`, {
			data: { type: 'reviewSubmissions', id: s.id, attributes: { canceled: true } },
		});
		console.log('withdrew the submission that was', s.attributes.state);
	}
}

const commands = {
	status, 'bundle-id': bundleId, metadata, 'app-info': appInfoCommand, 'age-rating': ageRating,
	screenshots, 'review-detail': reviewDetail, build: attachBuild, submit, withdraw,
};
const run = commands[process.argv[2]];
if (!run) {
	console.error(`commands: ${Object.keys(commands).join(' | ')}`);
	process.exit(2);
}
try {
	await run();
} catch (error) {
	console.error(String(error.message ?? error));
	process.exit(1);
}

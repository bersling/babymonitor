# App Store release: Moonwave

Decided 2026-12-15: free, worldwide, iPhone and iPad. Apple-silicon Macs and Vision Pro get the
iPad version through the store, no separate build. App Store name "Moonwave: Wi-Fi Baby Monitor",
home-screen name "Moonwave", bundle id `com.bersling.babymonitor` (registered 2026-12-15).
App record: Apple ID **6847421747**, SKU moonwave,
https://appstoreconnect.apple.com/apps/6847421747/distribution
The GitHub repo becomes public before submission: README is the support page, PRIVACY.md the policy.

## Tools

- `asc-store.mjs`: bundle id, listing, screenshots, age rating, review notes, attach build, submit.
  All listing text lives in it. The review contact comes from `.env`.
- `release.sh`: archive, export (automatic App Store signing through the API key; the Apple
  Distribution certificate is already in the login keychain), upload with altool.
- Proven on red-wedge-timer (`~/IT-Projects/red-wedge-timer/IOS-PORT.md`), which passed review in 2026.

## Steps

1. [x] **Web UI** (done 2026-12-15 by Claude in Chrome): App Store Connect > Apps > + > New App: platform iOS, name
       "Moonwave: Wi-Fi Baby Monitor", language English (U.S.), bundle id com.bersling.babymonitor,
       SKU moonwave, full access. If the name is taken, try another and change `asc-store.mjs` to match.
2. [x] **Web UI** (done 2026-12-15): App Privacy "Data Not Collected", published. Price $0.00, base US.
       Available in 174 countries: all except China mainland, which now wants ICP, AIGC and security
       filings for new apps. Apple-silicon Mac and Vision Pro availability on. Also done through the
       API: subtitle, privacy policy URL, categories (Lifestyle, Utilities), age rating.
3. [x] Pairing and encryption (done 2026-12-15, see below). Tested on two simulators: pair, refuse
       a stale key, new code while connected. Scanning on the real phones worked the first time.
4. [x] Install the new build on both phones (done 2026-12-15, paired by scanning). The night of use
       before release is skipped, Daniel's call on 2026-12-15. The store build is code the phones have not run yet. The new build uses another
       Bonjour type (`_moonwave._tcp`) and TLS, so the old and new builds can't see each other:
       install on both phones at once, then scan the code once.
5. [x] Screenshots (done 2026-12-15): five each in `store/screenshots/iphone` (1320x2868) and
       `store/screenshots/ipad` (2064x2752): listening with video, the lost-connection alarm, the child
       unit, the pairing code, the role picker. The camera picture is a rendered teddy bear, no real
       child. How to redo them: README, "Store screenshots".
6. [x] Make the repo public, so that the privacy policy URL works (done 2026-12-15). The history was
       rewritten first to drop an iPhone UDID from old versions of ship.sh and asc-register-device.mjs.
7. [x] `./release.sh`, wait for processing, then `node asc-store.mjs` with `metadata`, `app-info`,
       `age-rating`, `screenshots`, `review-detail` and `build` (done 2026-12-15: build 1 attached,
       ten screenshots processed, content rights declared, release AFTER_APPROVAL). altool warned that
       from April 2027 uploads need the iOS 27 SDK (Xcode 27); build 1 used the iOS 26.5 SDK.
8. [x] Ask Daniel, then `node asc-store.mjs submit`. If the API only says "not in valid state",
       press "Add for Review" on the version page in the web UI to see what's missing.
       (Submitted 2026-12-15 with build 1, approved and live by 2026-12-17.)

## Updates

1. Bump `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml`, and write `whatsNew` in
   `asc-store.mjs`.
2. `./release.sh`, and wait until `node asc-store.mjs status` shows the new build as VALID.
3. `node asc-store.mjs` with `metadata` (creates the version), `review-detail` and `build`. The
   screenshots carry over from the last version; run `screenshots` only when they change.
4. Ask Daniel, then `node asc-store.mjs submit`. To change something while it waits for review: raise
   `CURRENT_PROJECT_VERSION`, `./release.sh`, wait for VALID, then `withdraw`, `metadata`, `review-detail`, `build`
   and `submit`.

| Version | Build | Submitted | What changed |
|---|---|---|---|
| 1.0 | 1 | 2026-12-15 | first release |
| 1.0.1 | 2 | 2026-12-17 | no more howling with both units in one room |
| 1.1 | 3 | 2026-12-25 | the parent unit shows and sets the child unit's volume |
| 1.2 | 5 | 2026-12-28 | Bluetooth and internet as further connections, a screen to choose them, really no more howling, no alarm when child mode is ended on purpose (build 4 was withdrawn for that) |

Uploads from April 2027 on need Xcode 27 (iOS 27 SDK). Build 5 was made with the iOS 26.5 SDK.

## Pairing and encryption

Built 2026-12-15, details in the README under "How it works". The child unit shows a QR code with a
random 256-bit key. The parent scans it once and stores it per child, in the keychain. The connection
is TLS with that pre-shared key (Network.framework, `sec_protocol_options_add_pre_shared_key`). A
parent without the key can't connect, and nobody else on the network can listen. PRIVACY.md, the
review notes and the description say so.

Bluetooth and the internet connection are encrypted in the app with the same key (`SealedPipe`, README "How it works").

Export compliance: TLS comes from the OS (Network.framework), and so do the algorithms for Bluetooth and the internet
connection (CryptoKit). The app ships none of its own. That's "only Apple's built-in encryption", so
`ITSAppUsesNonExemptEncryption` stays false.

App Privacy stays "Data Not Collected": the relay passes on what it can't read and stores nothing.

## Not copying anyone

The code, icon and sounds are all our own; nothing comes from another app. Keep competitor
names out of the name, subtitle, keywords, description and the repo (guideline 4.1 and trademarks).
Generic feature words (listen, talk, video, noise alert) are fine.

## If Apple rejects

Fix it, bump `CURRENT_PROJECT_VERSION` in project.yml, then `./release.sh`, `node asc-store.mjs build`
and `submit` again.

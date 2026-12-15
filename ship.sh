#!/usr/bin/env bash
# Build Moonwave and install it on the parent iPhone and/or the child device. No App Store, no TestFlight.
#
#   ./ship.sh            # both devices
#   ./ship.sh iphone     # only the parent iPhone
#   ./ship.sh child      # only the child device (CHILD_UDID in .env: the iPad or a spare iPhone)
#   ./ship.sh <udid>     # any other paired device
#   ./ship.sh mac        # this Mac, as /Applications/Moonwave.app (Mac Catalyst)
#   ./ship.sh --build    # build only, no device needed
#
# Signing: App Store Connect API key (IDs in .env, the .p8 in ~/.appstoreconnect/private_keys/),
# same key as switchbot and red-wedge-timer. Install: pymobiledevice3 over USB or Wi-Fi, which
# needs a lockdown pairing per device (see README). Each device must be registered on the
# developer account (asc-register-device.mjs) and have Developer Mode on.
set -euo pipefail
cd "$(dirname "$0")"
if [ -f .env ]; then set -a; . ./.env; set +a; fi

# The Mac runs the same app through Mac Catalyst, signed to run locally: no profile, no device
# registration, no API key.
if [ "${1:-}" = mac ]; then
	DEST=${MAC_APP:-/Applications/Moonwave.app}
	if pgrep -f "$DEST/Contents/MacOS/" >/dev/null; then
		echo "!! Moonwave is running on this Mac and may be monitoring. Quit it first." >&2
		exit 1
	fi
	xcodegen generate --quiet
	xcodebuild -quiet -project BabyMonitor.xcodeproj -scheme BabyMonitor \
		-configuration Debug -destination "generic/platform=macOS,variant=Mac Catalyst" \
		-derivedDataPath build/mac \
		CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
		build
	rm -rf "$DEST"
	cp -R build/mac/Build/Products/Debug-maccatalyst/BabyMonitor.app "$DEST"
	echo "## installed $DEST"
	open "$DEST"
	exit 0
fi

: "${APPSTORECONNECT_KEY_ID:?set it in .env}"
: "${APPSTORECONNECT_ISSUER_ID:?set it in .env}"
ASC_KEY=~/.appstoreconnect/private_keys/"AuthKey_${APPSTORECONNECT_KEY_ID}.p8"

IPHONE=${IPHONE_UDID:-}                             # the parent iPhone, set in .env
CHILD=${CHILD_UDID:-}                               # set in .env once the child device is paired
PMD=(uvx --quiet --from pymobiledevice3 pymobiledevice3)

case "${1:-all}" in
	--build) targets=() ;;
	iphone) targets=("$IPHONE") ;;
	child | ipad) targets=("$CHILD") ;;
	all) targets=("$IPHONE" "$CHILD") ;;
	-*) echo "usage: $0 [iphone|child|all|mac|<udid>|--build]" >&2; exit 2 ;;
	*) targets=("$1") ;;
esac
for t in ${targets[@]+"${targets[@]}"}; do
	[ -n "$t" ] || { echo "IPHONE_UDID or CHILD_UDID is not set in .env. Pair the device first, see README." >&2; exit 1; }
done

# Wi-Fi discovery flaps, so give each device a few tries before giving up.
reachable=()
for udid in ${targets[@]+"${targets[@]}"}; do
	found=false
	for _ in 1 2 3 4 5 6; do
		if "${PMD[@]}" usbmux list 2>/dev/null | grep -q "$udid"; then found=true; break; fi
		/bin/sleep 5
	done
	if [ "$found" = true ]; then
		reachable+=("$udid")
	else
		echo "!! $udid not reachable over USB or Wi-Fi. Same Wi-Fi as the Mac? Unlocked? Else plug it in." >&2
	fi
done
if [ ${#targets[@]} -gt 0 ] && [ ${#reachable[@]} -eq 0 ]; then exit 1; fi

xcodegen generate --quiet
xcodebuild -quiet -project BabyMonitor.xcodeproj -scheme BabyMonitor \
	-configuration Debug -destination "generic/platform=iOS" \
	-derivedDataPath build/dev \
	-allowProvisioningUpdates \
	-authenticationKeyPath "$ASC_KEY" \
	-authenticationKeyID "$APPSTORECONNECT_KEY_ID" \
	-authenticationKeyIssuerID "$APPSTORECONNECT_ISSUER_ID" \
	build

APP=build/dev/Build/Products/Debug-iphoneos/BabyMonitor.app
# An incremental build after a profile refresh can embed the new profile without re-signing.
if ! codesign --verify --deep --strict "$APP" 2>/dev/null; then
	echo "!! stale signature, run again after: rm -rf build/dev" >&2
	exit 1
fi
echo "## built $APP"
[ ${#reachable[@]} -eq 0 ] && exit 0

# Wrap the .app into an .ipa; installation_proxy is happiest with that.
rm -rf build/ipa && mkdir -p build/ipa/Payload
cp -R "$APP" build/ipa/Payload/
(cd build/ipa && zip -qr BabyMonitor.ipa Payload)

status=0
for udid in "${reachable[@]}"; do
	if "${PMD[@]}" apps install --udid "$udid" build/ipa/BabyMonitor.ipa; then
		echo "## installed on $udid"
	else
		echo "!! install on $udid failed" >&2
		status=1
	fi
done
exit $status

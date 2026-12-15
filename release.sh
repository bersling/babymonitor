#!/usr/bin/env bash
# Archive Moonwave, export it for the App Store and upload it to App Store Connect.
#
#   ./release.sh              # archive, export, upload
#   ./release.sh --no-upload  # stop after the .ipa
#
# Bump CURRENT_PROJECT_VERSION in project.yml before every upload: App Store Connect refuses a
# build number twice. Then `node asc-store.mjs build` attaches the processed build. See STORE.md.
set -euo pipefail
cd "$(dirname "$0")"
if [ -f .env ]; then set -a; . ./.env; set +a; fi

: "${APPSTORECONNECT_KEY_ID:?set it in .env}"
: "${APPSTORECONNECT_ISSUER_ID:?set it in .env}"
ASC_KEY=~/.appstoreconnect/private_keys/"AuthKey_${APPSTORECONNECT_KEY_ID}.p8"
AUTH=(-allowProvisioningUpdates
	-authenticationKeyPath "$ASC_KEY"
	-authenticationKeyID "$APPSTORECONNECT_KEY_ID"
	-authenticationKeyIssuerID "$APPSTORECONNECT_ISSUER_ID")
ARCHIVE=build/release/Moonwave.xcarchive

xcodegen generate --quiet
echo "## archiving"
rm -rf build/release
xcodebuild -quiet -project BabyMonitor.xcodeproj -scheme BabyMonitor \
	-configuration Release -destination "generic/platform=iOS" \
	-derivedDataPath build/release/derived -archivePath "$ARCHIVE" "${AUTH[@]}" archive

echo "## exporting"
xcodebuild -quiet -exportArchive -archivePath "$ARCHIVE" \
	-exportOptionsPlist store/ExportOptions.plist -exportPath build/release/export "${AUTH[@]}"
IPA=$(ls build/release/export/*.ipa | head -1)
echo "## built $IPA"

[ "${1:-}" = "--no-upload" ] && exit 0
echo "## uploading"
xcrun altool --upload-app -f "$IPA" -t ios \
	--apiKey "$APPSTORECONNECT_KEY_ID" --apiIssuer "$APPSTORECONNECT_ISSUER_ID"
echo "## uploaded; processing takes a few minutes, then: node asc-store.mjs build"

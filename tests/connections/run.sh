#!/usr/bin/env bash
# Tests how the units connect, on this Mac and without a second device: which route is picked and when it
# changes (Parent/Chain.swift), the encryption (Shared/Pipe.swift), the compressed sound and the pairing code.
# Takes a few seconds.
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p build/connections
sdk=$(xcrun --sdk macosx --show-sdk-path)
swiftc -target arm64-apple-ios17.0-macabi -sdk "$sdk" -Fsystem "$sdk/System/iOSSupport/System/Library/Frameworks" \
	-I "$sdk/System/iOSSupport/usr/lib/swift" -L "$sdk/System/iOSSupport/usr/lib/swift" \
	BabyMonitor/Shared/{Wire,Routes,Pairing,Pipe,Voice,Bluetooth,Relay}.swift BabyMonitor/Parent/Chain.swift \
	tests/connections/main.swift -o build/connections/test
exec build/connections/test

#!/bin/sh
set -eu
src=$(cd "$(dirname "$0")" && pwd -P)
bin_dir=$(cd "$1" && pwd -P)
identity=$2
bundle="$bin_dir/NokoAppleNotifier.app"
test -f "$bin_dir/noko"
test ! -e "$bundle"
test ! -L "$bundle"
umask 022
mkdir "$bundle"
mkdir "$bundle/Contents" "$bundle/Contents/MacOS"
cp "$src/Info.plist" "$bundle/Contents/Info.plist"
xcrun swiftc -Onone "$src/Protocol.swift" "$src/Endpoint.swift" "$src/Native.swift" \
  "$src/Audio.swift" "$src/main.swift" -o "$bundle/Contents/MacOS/NokoAppleNotifier"
codesign --sign "$identity" --identifier com.tacogips.noko-apple.notifier --options runtime \
  --entitlements "$src/entitlements.plist" "$bundle"
codesign --verify --strict "$bundle"
codesign --display --verbose=4 "$bundle"

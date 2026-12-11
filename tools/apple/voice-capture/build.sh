#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
out="$root/target/apple/noko-voice-capture"
mkdir -p "$(dirname "$out")"
swiftc -O "$root/tools/apple/voice-capture/VoiceCapture.swift" -o "$out" -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$root/tools/apple/voice-capture/Info.plist"
codesign --force --sign "${NOKO_APPLE_SIGN_IDENTITY:--}" "$out"
shasum -a 256 "$out" | awk '{print $1}' > "$out.sha256"

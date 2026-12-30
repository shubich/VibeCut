#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
swift build -c release
bin_dir="$(swift build -c release --show-bin-path)"
bundle="$PWD/dist/VibeCut.app"
iconset="$PWD/.build/vibecut-icon/VibeCut.iconset"
swift scripts/draw-app-icon.swift "$iconset"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
iconutil -c icns "$iconset" -o "$bundle/Contents/Resources/VibeCutAppIcon.icns"
rm -f "$bundle/Contents/Resources/VibeCut.icns"
install -m 755 "$bin_dir/VibeCut" "$bundle/Contents/MacOS/VibeCut"
install -m 644 App/Info.plist "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
touch "$bundle"
install -m 644 "$iconset/icon_512x512@2x.png" "$PWD/dist/VibeCut-icon.png"
printf '%s\n' "$bundle"

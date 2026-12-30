#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
swift build -c release
bin_dir="$(swift build -c release --show-bin-path)"
bundle="$PWD/dist/VibeCut.app"
mkdir -p "$bundle/Contents/MacOS"
install -m 755 "$bin_dir/VibeCut" "$bundle/Contents/MacOS/VibeCut"
install -m 644 App/Info.plist "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
printf '%s\n' "$bundle"

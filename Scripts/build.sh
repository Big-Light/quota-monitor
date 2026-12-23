#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist .build
tmp="$(mktemp -d "$PWD/.build/QuotaPackage.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

swift build -c release -Xswiftc -Osize --product QuotaMonitor
binary="$(swift build -c release --show-bin-path)/QuotaMonitor"
app="$tmp/Quota Monitor.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$tmp/QuotaMonitor.iconset"
cp Resources/Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
cp "$binary" "$app/Contents/MacOS/QuotaMonitor"
strip -x "$app/Contents/MacOS/QuotaMonitor"
swift Scripts/Icon.swift "$tmp/QuotaMonitor.iconset"
iconutil -c icns -o "$app/Contents/Resources/QuotaMonitor.icns" "$tmp/QuotaMonitor.iconset"
codesign --force --sign - --timestamp=none --options runtime "$app"
codesign --verify --strict --verbose=2 "$app"

target="$PWD/dist/Quota Monitor.app"
if [[ -e "$target" ]]; then
    [[ ! -L "$target" && "$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist")" == "local.QuotaMonitor" ]] || exit 1
    mv "$target" "$tmp/previous.app"
fi
if ! mv "$app" "$target"; then
    if [[ -d "$tmp/previous.app" ]]; then mv "$tmp/previous.app" "$target"; fi
    exit 1
fi
du -sh "$target"

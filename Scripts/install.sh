#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source_app="$PWD/dist/Quota Monitor.app"
target="$HOME/Applications/Quota Monitor.app"
if [[ ! -d "$source_app" ]]; then ./Scripts/build.sh; fi
codesign --verify --strict "$source_app"
if [[ "$(plutil -extract CFBundleIdentifier raw "$source_app/Contents/Info.plist")" != "local.QuotaMonitor" ]]; then exit 1; fi
mkdir -p "$HOME/Applications"
if [[ -L "$target" ]]; then echo '安装位置为符号链接，已停止。' >&2; exit 1; fi
if [[ -e "$target" ]]; then
    if [[ "$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist")" != "local.QuotaMonitor" ]]; then
        echo '安装位置已有其他应用，已停止。' >&2; exit 1
    fi
    if pgrep -x QuotaMonitor >/dev/null; then echo '请先从菜单栏退出 Quota Monitor。' >&2; exit 1; fi
fi
stage="$(mktemp -d "$HOME/Applications/.quota-install.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto "$source_app" "$stage/Quota Monitor.app"
codesign --verify --strict "$stage/Quota Monitor.app"
if [[ -e "$target" ]]; then mv "$target" "$stage/previous.app"; fi
if ! mv "$stage/Quota Monitor.app" "$target"; then
    if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$target"; fi
    exit 1
fi
open "$target"
echo "已安装并启动 $target"

#!/bin/zsh
# Signs a copy of the scene helper for tests the way bundle.sh signs the shipped one: App Sandbox plus network.client
# (WebKit needs it), no files or devices. Tests pass their own identifier, so they never use the real container.
# usage: sign-scene-helper.sh <built helper> <output path> <identifier> [signing identity, default ad-hoc "-"] [entitlements file]
set -euo pipefail
src=$1; dst=$2; ident=$3; identity=${4:--}
here=${0:A:h}
ents=${5:-$here/../voxclip-scene.entitlements}
mkdir -p "${dst:h}"
tmp="$dst.tmp.$$"
cp -f "$src" "$tmp"
opts=(--force --sign "$identity" --identifier "$ident" --entitlements "$ents")
[[ "$identity" == "-" ]] || opts+=(--options runtime --timestamp)
codesign "${opts[@]}" "$tmp"
mv -f "$tmp" "$dst"
codesign -d --entitlements - "$dst" 2>/dev/null | grep -q app-sandbox

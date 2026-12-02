#!/bin/bash
set -euo pipefail

scripts=$(cd -- "$(dirname -- "$0")" && pwd)
catalog="$scripts/../Resources/HomeArt.xcassets"
art="$scripts/home-studio.svg"

if ! command -v rsvg-convert >/dev/null; then
    printf '%s\n' 'Install librsvg (rsvg-convert) to regenerate the Home illustrations.' >&2
    exit 1
fi

render() {
    local name=$1 view_box=$2 width=$3 height=$4 scale suffix
    for scale in 1 2; do
        suffix=""
        if [[ $scale == 2 ]]; then suffix="@2x"; fi
        sed "s/viewBox=\"0 0 960 640\"/viewBox=\"$view_box\"/" "$art" |
            rsvg-convert --width "$((width * scale))" --height "$((height * scale))" \
                --output "$catalog/$name.imageset/$name$suffix.png"
    done
}

render HomeSource '0 50 960 540' 512 288
render HomePortrait '300 0 360 640' 162 288

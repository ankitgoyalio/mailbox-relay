#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT

render() {
    sips -s format png -Z "$1" mark.svg --out "$2" >/dev/null
}

render 256 github.png
render 120 oauth.png
render 32 favicon.png

mkdir "$temp/app.iconset"
for size in 16 32 128 256 512; do
    render "$size" "$temp/app.iconset/icon_${size}x${size}.png"
    render "$((size * 2))" "$temp/app.iconset/icon_${size}x${size}@2x.png"
done
iconutil -c icns "$temp/app.iconset" -o 'Mailbox Relay.icns'

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT

check_image() {
    local info
    info=$(sips -g pixelWidth -g pixelHeight -g hasAlpha "$1")
    for property in "pixelWidth: $2" "pixelHeight: $2" "hasAlpha: yes"; do
        grep -Fqx "  $property" <<< "$info" || {
            echo "Expected $property in $1" >&2
            exit 1
        }
    done
}

sips -s format png mark.svg --out "$temp/mark.png" >/dev/null
check_image "$temp/mark.png" 1024

check_image github.png 256
check_image oauth.png 120
test "$(wc -c < oauth.png)" -lt 1000000
check_image favicon.png 32

iconutil -c iconset 'Mailbox Relay.icns' -o "$temp/app.iconset"
for size in 16 32 128 256 512; do
    check_image "$temp/app.iconset/icon_${size}x${size}.png" "$size"
    check_image "$temp/app.iconset/icon_${size}x${size}@2x.png" "$((size * 2))"
done

grep -F 'src="brand/github.png"' ../README.md
# The README heading contains literal Markdown backticks.
# shellcheck disable=SC2016
grep -E '^# Mailbox Relay .*`mbrelay`' ../README.md

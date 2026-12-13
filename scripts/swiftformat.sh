#!/bin/bash
set -euo pipefail
version=0.64.8
checksum=0e72c4bbd35c795723fcb1d9baf672eecac1a9569fed1bd8afc2f79f0c0ce67b
tool=swiftformat
if [[ $(swiftformat --version 2>/dev/null || true) != "$version" ]]; then
    dir=".build/checks/swiftformat-$version"
    tool="$dir/swiftformat"
    if [[ ! -x "$tool" ]]; then
        mkdir -p "$dir"
        curl -fsSL --retry 3 --max-time 90 \
            "https://github.com/nicklockwood/SwiftFormat/releases/download/$version/swiftformat.zip" -o "$dir/tool.zip"
        printf '%s  %s\n' "$checksum" "$dir/tool.zip" | shasum -a 256 --check
        unzip -qo "$dir/tool.zip" -d "$dir"
    fi
fi
"$tool" "$@" Package.swift Sources Tests Deployment --config .swiftformat

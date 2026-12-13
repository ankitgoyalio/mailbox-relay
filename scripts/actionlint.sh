#!/bin/bash
set -euo pipefail
version=1.7.12
case "$(uname -sm)" in
    "Darwin arm64") platform=darwin_arm64; checksum=aba9ced2dee8d27fecca3dc7feb1a7f9a52caefa1eb46f3271ea66b6e0e6953f ;;
    "Darwin x86_64") platform=darwin_amd64; checksum=5b44c3bc2255115c9b69e30efc0fecdf498fdb63c5d58e17084fd5f16324c644 ;;
    "Linux x86_64") platform=linux_amd64; checksum=8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8 ;;
    *) echo "Unsupported actionlint platform" >&2; exit 1 ;;
esac
dir=".build/checks/actionlint-$version-$platform"
if [[ ! -x "$dir/actionlint" ]]; then
    mkdir -p "$dir"
    curl -fsSL --retry 3 --max-time 90 \
        "https://github.com/rhysd/actionlint/releases/download/v$version/actionlint_${version}_$platform.tar.gz" -o "$dir/tool.tar.gz"
    printf '%s  %s\n' "$checksum" "$dir/tool.tar.gz" | shasum -a 256 --check
    tar -xzf "$dir/tool.tar.gz" -C "$dir" actionlint
fi
"$dir/actionlint" .github/workflows/*.yml

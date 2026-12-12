#!/bin/bash
set -euo pipefail
case "$1" in
    development) identifier=io.ankitgoyal.mbrelay-dev ;;
    production) identifier=io.ankitgoyal.mbrelay ;;
    *) exit 1 ;;
esac
[[ $3 =~ ^[0-9a-fA-F]{40}$ ]] || exit 1
base=$identifier
for binary in mbrelay mbrelay-keychain "Mailbox Relay.app"; do
    identifier=$base
    if [[ $binary == "Mailbox Relay.app" ]]; then identifier+=.notifications; fi
    if [[ $binary == mbrelay-keychain ]]; then identifier+=.keychain; fi
    if ! codesign --verify --strict -R="identifier \"$identifier\" and certificate leaf = H\"$3\"" \
        "$2/$binary" >/dev/null 2>&1; then
        echo "Unexpected candidate signature for $binary." >&2
        exit 1
    fi
done

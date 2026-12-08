#!/bin/bash
set -euo pipefail
umask 077

if [[ $# != 2 || $(id -u) == 0 ]]; then
    echo "Usage: install-login-service.sh SIGNED_BINARIES_DIRECTORY EXISTING_CONFIG" >&2
    exit 1
fi
if [[ $(stat -f '%Su' /dev/console) != "$(id -un)" ]]; then
    echo "Sign in to the Mac desktop as the account that will run Mailbox Relay." >&2
    exit 1
fi

binaries=$1
source_config=$2
deployment=$(cd "$(dirname "$0")" && pwd)
directory="$HOME/Library/Application Support/MailboxRelay"
tap=local/mailbox-relay-login
formula="$tap/mailbox-relay"

for executable in mailbox-relay mailbox-relay-keychain; do
    codesign --verify --strict "$binaries/$executable"
done
if [[ ! -e "$directory" && ! -L "$directory" ]]; then
    mkdir -m 700 "$directory"
fi

python3 - "$source_config" "$directory/relay.json" <<'PY'
import json
import os
import stat
import sys
from pathlib import Path

with open(sys.argv[1]) as source:
    original = json.load(source)
target = Path(sys.argv[2])
info = target.parent.lstat()
if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
    sys.exit("The login relay directory must be private and owned by the desktop account.")
expected = {
    "primaryEmail": original["primaryEmail"],
    "secondaryEmail": original["secondaryEmail"],
    "runAtLogin": True,
}
if target.exists() or target.is_symlink():
    info = target.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077
            or json.loads(target.read_text()) != expected):
        sys.exit("The existing login relay configuration differs from the selected mailbox pair or is unsafe.")
else:
    with target.open("x") as destination:
        json.dump(expected, destination)
PY

version="0.1.$(date +%s)"
archive="$directory/mailbox-relay-$version.tar.gz"
COPYFILE_DISABLE=1 tar -czf "$archive" -C "$binaries" mailbox-relay mailbox-relay-keychain
archive_uri=$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).as_uri())' "$archive")
digest=$(shasum -a 256 "$archive" | awk '{ print $1 }')

export HOMEBREW_NO_AUTO_UPDATE=1
if ! brew tap | grep -Fxq "$tap"; then
    brew tap-new --no-git "$tap"
fi
formula_path="$(brew --repository "$tap")/Formula/mailbox-relay.rb"
if [[ ! -e "$formula_path" && ! -L "$formula_path" ]]; then
    sed -e "s|__MAILBOX_RELAY_ARCHIVE__|$archive_uri|" \
        -e "s|__MAILBOX_RELAY_VERSION__|$version|" \
        -e "s|__MAILBOX_RELAY_SHA256__|$digest|" \
        "$deployment/mailbox-relay.rb.in" > "$formula_path"
else
    rm "$archive"
fi
brew trust --formula "$formula"
brew install "$formula"
brew test "$formula"
brew services start "$formula"

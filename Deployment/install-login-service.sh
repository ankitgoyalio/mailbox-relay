#!/bin/bash
set -euo pipefail
umask 077

if [[ $# != 3 || $(id -u) == 0 ]]; then
    echo "Usage: install-login-service.sh development|production SIGNED_BINARIES_DIRECTORY EXISTING_CONFIG" >&2
    exit 1
fi
if [[ $(stat -f '%Su' /dev/console) != "$(id -un)" ]]; then
    echo "Sign in to the Mac desktop as the account that will run Mailbox Relay." >&2
    exit 1
fi

environment=$1
case "$environment" in
    development) suffix=-dev; class=MbrelayDev ;;
    production) suffix=; class=Mbrelay ;;
    *) echo "Choose development or production." >&2; exit 1 ;;
esac
binaries=$2
source_config=$3
deployment=$(cd "$(dirname "$0")" && pwd)
directory="$HOME/Library/Application Support/MailboxRelay${suffix:--production}"
name="mbrelay$suffix"
tap="local/$name-login"
formula="$tap/$name"

for executable in mbrelay mbrelay-keychain "Mailbox Relay.app"; do
    codesign --verify --strict "$binaries/$executable"
done
if [[ $("$binaries/mbrelay" --verify-installation) != "$environment" ||
      $("$binaries/mbrelay-keychain" --environment) != "$environment" ]]; then
    echo "All signed components must target $environment." >&2
    exit 1
fi
if [[ ! -e "$directory" && ! -L "$directory" ]]; then
    mkdir -m 700 "$directory"
fi

python3 - "$source_config" "$directory/relay.json" "$environment" <<'PY'
import json
import os
import stat
import sys
from pathlib import Path

target = Path(sys.argv[2])
environment = sys.argv[3]
other = target.parent.parent / ("MailboxRelay-production" if environment == "development" else "MailboxRelay-dev")
legacy = target.parent.parent / "MailboxRelay"
if any(path.resolve() in Path(sys.argv[1]).resolve().parents for path in (legacy, other)):
    sys.exit("Choose a configuration outside other relay installations.")
with open(sys.argv[1]) as source:
    original = json.load(source)
if original.get("environment", environment) != environment:
    sys.exit("Configuration belongs to a different relay environment.")
info = target.parent.lstat()
if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
    sys.exit("The login relay directory must be private and owned by the desktop account.")
expected = {
    "environment": environment,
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
archive="$directory/mbrelay-$version.tar.gz"
COPYFILE_DISABLE=1 tar -czf "$archive" -C "$binaries" mbrelay mbrelay-keychain "Mailbox Relay.app"
archive_uri=$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).as_uri())' "$archive")
digest=$(shasum -a 256 "$archive" | awk '{ print $1 }')

export HOMEBREW_NO_AUTO_UPDATE=1
if ! brew tap | grep -Fxq "$tap"; then
    brew tap-new --no-git "$tap"
fi
formula_path="$(brew --repository "$tap")/Formula/$name.rb"
if [[ ! -e "$formula_path" && ! -L "$formula_path" ]]; then
    sed -e "s|__MAILBOX_RELAY_ARCHIVE__|$archive_uri|" \
        -e "s|__MAILBOX_RELAY_VERSION__|$version|" \
        -e "s|__MAILBOX_RELAY_SHA256__|$digest|" \
        -e "s|__CLASS__|$class|" \
        -e "s|__RESOURCE_SUFFIX__|${suffix:--production}|g" \
        -e "s|__SUFFIX__|$suffix|g" \
        -e "s|__ENVIRONMENT__|$environment|g" \
        "$deployment/mbrelay.rb.in" > "$formula_path"
else
    rm "$archive"
fi
brew trust --formula "$formula"
brew install "$formula"
brew test "$formula"
brew services start "$formula"

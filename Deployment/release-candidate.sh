#!/bin/bash
# Run only on a fresh GitHub-hosted Mac.
set -euo pipefail
umask 077

for input in DESKTOP_CLIENT SIGNING_P12 SIGNING_PASSWORD SIGNING_SHA1 RECIPIENT_CERT; do
    if [[ -z ${!input:-} ]]; then
        echo "Missing protected release input: $input" >&2
        exit 1
    fi
done
[[ ${RUNNER_ENVIRONMENT:-} == github-hosted && ${RUNNER_OS:-} == macOS ]] || exit 1
[[ $SIGNING_SHA1 =~ ^[0-9a-fA-F]{40}$ && $2 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
case "$1" in
    development) suffix=-dev ;;
    production) suffix= ;;
    *) exit 1 ;;
esac

work=$(mktemp -d "$RUNNER_TEMP/mbrelay.XXXXXX")
keychain="$work/signing.keychain-db"
cleanup() {
    security delete-keychain "$keychain" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

# Keep input values out of compiler, Homebrew and CLI environments.
export -n DESKTOP_CLIENT SIGNING_P12 SIGNING_PASSWORD SIGNING_SHA1 RECIPIENT_CERT
printf '%s' "$DESKTOP_CLIENT" > "$work/$1.json"
printf '%s' "$RECIPIENT_CERT" > "$work/recipient.pem"
printf '%s' "$SIGNING_P12" | base64 -D > "$work/signing.p12" 2>/dev/null
unset DESKTOP_CLIENT SIGNING_P12 RECIPIENT_CERT
python3 Deployment/build.py "$1" "$work/$1.json" "$work/bin" --with-helper
rm "$work/$1.json"

password=$(openssl rand -hex 32)
echo "Preparing temporary signing keychain"
{
    security create-keychain -p "$password" "$keychain"
    security unlock-keychain -p "$password" "$keychain"
    security import "$work/signing.p12" -k "$keychain" -P "$SIGNING_PASSWORD" -T /usr/bin/codesign
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain"
} >/dev/null 2>&1
unset SIGNING_PASSWORD password
rm "$work/signing.p12"
for binary in mbrelay mbrelay-keychain "Mailbox Relay.app"; do
    identifier="io.ankitgoyal.mbrelay$suffix"
    if [[ $binary == mbrelay-keychain ]]; then identifier+=.keychain; fi
    if [[ $binary == "Mailbox Relay.app" ]]; then identifier+=.notifications; fi
    codesign --force --options runtime --keychain "$keychain" --sign "$SIGNING_SHA1" \
        --identifier "$identifier" "$work/bin/$binary" >/dev/null 2>&1
done
bash Deployment/verify-signatures.sh "$1" "$work/bin" "$SIGNING_SHA1"
security delete-keychain "$keychain"
[[ $("$work/bin/mbrelay" --verify-installation) == "$1" ]] || exit 1
[[ $("$work/bin/mbrelay-keychain" --environment) == "$1" ]] || exit 1
python3 Deployment/candidate.py package "$1" "$2" "$work/bin" "$work/candidate"

# Disposable runner only. Leave the live configuration absent so sync fails
# closed before any Keychain or Gmail operation.
name="mbrelay$suffix"
tap=local/mbrelay-candidate
formula="$tap/$name"
label="sh.brew.$name"
domain="gui/$(id -u)"
config="$HOME/Library/Application Support/MailboxRelay${suffix:--production}/relay.json"
plist="$HOME/Library/LaunchAgents/$label.plist"
[[ ! -e $config && ! -L $config && ! -e $plist && ! -L $plist ]] || exit 1
launchctl print "$domain" >/dev/null
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1
brew tap-new --no-git "$tap"
formula_path="$(brew --repository "$tap")/Formula/$name.rb"
python3 Deployment/candidate.py formula "$work/candidate" > "$formula_path"
ruby -c "$formula_path"
brew trust --formula "$formula"
brew install "$formula"
brew test "$formula"
prefix=$(brew --prefix "$formula")
bash Deployment/smoke-cli.sh "$1" "$prefix/bin/$name"
for binary in mbrelay mbrelay-keychain; do
    cmp "$work/bin/$binary" "$prefix/libexec/$binary"
done
bash Deployment/verify-signatures.sh "$1" "$prefix/libexec" "$SIGNING_SHA1"
brew services start "$formula"
launchctl print "$domain/$label" >/dev/null
python3 - "$plist" "$label" "$prefix" "$config" <<'PY'
import plistlib
import sys
from pathlib import Path

plist, label, prefix, config = sys.argv[1:]
job = plistlib.loads(Path(plist).read_bytes())
args = job["ProgramArguments"]
if (job["Label"] != label or "Program" in job or args[1:] != ["--config", config, "sync"]
        or not Path(args[0]).samefile(Path(prefix) / "libexec/mbrelay")
        or not job.get("RunAtLoad") or job.get("StartInterval") != 900):
    sys.exit("Unexpected Homebrew login service.")
PY
brew services stop "$formula"
python3 Deployment/candidate.py encrypt "$work/candidate" "$work/recipient.pem" "$RUNNER_TEMP/candidate.cms"
cat "$work/candidate/manifest.json" >> "$GITHUB_STEP_SUMMARY"
shasum -a 256 "$RUNNER_TEMP/candidate.cms" | awk '{print "\nEncrypted SHA-256: " $1}' >> "$GITHUB_STEP_SUMMARY"

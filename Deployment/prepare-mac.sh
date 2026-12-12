#!/bin/bash
# Run by setup after it builds the relay and Keychain helper as the operator.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

[[ ${EUID} -eq 0 && $# -eq 1 ]] || fail 'Run Mailbox Relay setup to prepare this Mac.'
stage=$1
checking=false
if [[ "$stage" == --check ]]; then checking=true; fi
service=_mailboxrelay
relay_dir=/Library/MailboxRelay
daemon_name=io.ankitgoyal.mailbox-relay.plist
state_dir=/private/var/db/mailbox-relay
log_dir=/private/var/log/mailbox-relay
evidence_dir=/private/var/db/mailbox-relay-evidence
lock=/private/var/db/.mailbox-relay-setup.lock

# Only the staging path comes from the operator. System paths, owners and
# directory-service attributes are fixed, and the configuration is copied as data.
if ! "$checking"; then
    [[ -d "$stage" && ! -L "$stage" ]] || fail 'The setup staging directory is missing or unsafe.'
    for name in mailbox-relay mailbox-relay-keychain relay.json "$daemon_name"; do
        [[ -f "$stage/$name" && ! -L "$stage/$name" ]] || fail "Setup is missing $name."
    done
    codesign --verify --strict "$stage/mailbox-relay" "$stage/mailbox-relay-keychain"
    plutil -lint "$stage/$daemon_name" >/dev/null
fi

# Refuse to write through directories that delegate write access or have ACLs.
protected_dir() {
    local path=$1 owner mode permissions
    [[ -d "$path" && ! -L "$path" ]] || fail "Unsafe installation directory $path."
    read -r owner mode < <(stat -f '%u %OLp' "$path")
    permissions=$(LC_ALL=C ls -lde "$path")
    [[ "$owner" == 0 && "$mode" =~ ^[0-7]+$ && $((8#$mode & 022)) -eq 0 && "$permissions" != *$'\n'* ]] ||
        fail "Unsafe installation directory $path."
}

for parent in / /Library /Library/LaunchDaemons /private /private/var /private/var/db /private/var/log; do
    protected_dir "$parent"
done
temporary=
if ! "$checking"; then
    mkdir "$lock" 2>/dev/null || fail 'Another relay installation may be running. Check /private/var/db/.mailbox-relay-setup.lock.'
    trap 'if [[ -n "$temporary" ]]; then rm -f "$temporary"; fi; rmdir "$lock"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
fi

# A pre-existing service account is reusable only if it has the intended
# identity, group, home, shell, and password marker.
attribute() {
    dscl . -read "$1" "$2" 2>/dev/null |
        awk -v key="$2:" '$1 == key || $1 == ("dsAttrTypeNative:" key) { print $2 }'
}

if dscl . -read "/Users/$service" >/dev/null 2>&1; then
    service_uid=$(attribute "/Users/$service" UniqueID)
    service_gid=$(attribute "/Groups/$service" PrimaryGroupID)
    [[ "$service_uid" =~ ^[1-9][0-9]{0,2}$ && "$service_gid" =~ ^[1-9][0-9]{0,2}$ &&
       "$service_uid" -lt 500 && "$service_gid" -lt 500 &&
       $(attribute "/Users/$service" IsHidden) == 1 &&
       $(attribute "/Users/$service" PrimaryGroupID) == "$service_gid" &&
       $(attribute "/Users/$service" UserShell) == /usr/bin/false &&
       $(attribute "/Users/$service" NFSHomeDirectory) == /var/empty &&
       $(attribute "/Users/$service" Password) == '*' ]] ||
        fail 'The existing _mailboxrelay user is not the expected service account.'
else
    if "$checking"; then fail 'The dedicated Mailbox Relay service account is missing.'; fi
    # Reuse a group left by an interrupted installation only if its ID is free
    # among users. Otherwise choose a free local ID for both user and group.
    users=$(dscl . -list /Users UniqueID)
    groups=$(dscl . -list /Groups PrimaryGroupID)
    if dscl . -read "/Groups/$service" >/dev/null 2>&1; then
        service_gid=$(attribute "/Groups/$service" PrimaryGroupID)
        [[ "$service_gid" =~ ^4[0-9][0-9]$ ]] || fail 'The existing _mailboxrelay group has an unexpected ID.'
        if awk -v id="$service_gid" '$2 == id { found = 1 } END { exit !found }' <<<"$users"; then
            fail 'The existing _mailboxrelay group ID is already in use by a different account.'
        fi
    else
        service_gid=
        for ((id=499; id>=450; id--)); do
            if ! awk -v id="$id" '$2 == id { found = 1 } END { exit !found }' <<<"$users"$'\n'"$groups"; then
                service_gid=$id
                break
            fi
        done
        [[ -n "$service_gid" ]] || fail 'No unused ID is available for the Mailbox Relay service account.'
        dscl . -create "/Groups/$service" PrimaryGroupID "$service_gid"
    fi
    dscl . -create "/Users/$service" Password '*'
    dscl . -create "/Users/$service" PrimaryGroupID "$service_gid"
    dscl . -create "/Users/$service" IsHidden 1
    dscl . -create "/Users/$service" NFSHomeDirectory /var/empty
    dscl . -create "/Users/$service" UserShell /usr/bin/false
    dscl . -create "/Users/$service" UniqueID "$service_gid"
    service_uid=$service_gid
fi

[[ $(id -u "$service") == "$service_uid" && $(id -g "$service") == "$service_gid" ]] ||
    fail 'The Mailbox Relay service account could not be verified.'
[[ $(dscl . -list /Users UniqueID | awk -v id="$service_uid" '$2 == id { print $1 }') == "$service" &&
   $(dscl . -list /Users PrimaryGroupID | awk -v id="$service_gid" '$2 == id { print $1 }') == "$service" &&
   $(dscl . -list /Groups PrimaryGroupID | awk -v id="$service_gid" '$2 == id { print $1 }') == "$service" ]] ||
    fail 'The Mailbox Relay service identity or primary group is shared with another local account.'
for key in GroupMembership GroupMembers NestedGroups; do
    [[ -z $(attribute "/Groups/$service" "$key" || true) ]] ||
        fail 'The Mailbox Relay primary group must be private to its service account.'
done
if id -Gn "$service" | tr ' ' '\n' | grep -qx admin; then
    fail 'The Mailbox Relay service account must not be an administrator.'
fi

ensure_directory() {
    local path=$1 owner=$2 group=$3 mode=$4 expected_owner=$5 expected_group=$6 permissions
    [[ ! -L "$path" ]] || fail "Unsafe installation directory $path."
    if [[ ! -e "$path" ]]; then
        if "$checking"; then fail "The installation directory $path is missing."; fi
        install -d -o "$owner" -g "$group" -m "$mode" "$path"
    fi
    permissions=$(LC_ALL=C ls -lde "$path")
    [[ -d "$path" && $(stat -f '%u:%g:%OLp' "$path") == "$expected_owner:$expected_group:$mode" &&
       "$permissions" != *$'\n'* ]] || fail "Unexpected ownership, permissions, or ACL on $path."
}

# Stage the finished file in the protected destination directory, then publish
# it with an atomic no-replace link. Existing files are never edited.
ensure_file() {
    local from=$1 to=$2 owner=$3 group=$4 mode=$5 expected_owner=$6 expected_group=$7 permissions
    [[ ! -L "$to" ]] || fail "Unsafe installation file $to."
    if [[ ! -e "$to" ]]; then
        if "$checking"; then fail "The installation file $to is missing."; fi
        temporary=$(mktemp "${to%/*}/.mailbox-relay.XXXXXXXX")
        install -o "$owner" -g "$group" -m "$mode" "$from" "$temporary"
        ln -h "$temporary" "$to"
        rm "$temporary"
        temporary=
    fi
    permissions=$(LC_ALL=C ls -lde "$to")
    [[ -f "$to" && $(stat -f '%u:%g:%OLp:%l' "$to") == "$expected_owner:$expected_group:$mode:1" &&
       "$permissions" != *$'\n'* ]] || fail "Unexpected ownership, permissions, or ACL on $to."
}

ensure_directory "$relay_dir" root wheel 755 0 0
ensure_directory "$state_dir" "$service" "$service" 700 "$service_uid" "$service_gid"
ensure_directory "$log_dir" root "$service" 750 0 "$service_gid"
ensure_directory "$evidence_dir" root wheel 700 0 0
ensure_file "$stage/mailbox-relay" "$relay_dir/mailbox-relay" root wheel 755 0 0
ensure_file "$stage/mailbox-relay-keychain" "$relay_dir/mailbox-relay-keychain" root wheel 755 0 0
ensure_file "$stage/relay.json" "$relay_dir/relay.json" root wheel 644 0 0
ensure_file "$stage/$daemon_name" "/Library/LaunchDaemons/$daemon_name" root wheel 644 0 0
ensure_file /dev/null "$log_dir/validation.jsonl" "$service" "$service" 600 "$service_uid" "$service_gid"
ensure_file /dev/null "$log_dir/validation.err" "$service" "$service" 600 "$service_uid" "$service_gid"
codesign --verify --strict "$relay_dir/mailbox-relay" "$relay_dir/mailbox-relay-keychain"
plutil -lint "/Library/LaunchDaemons/$daemon_name" >/dev/null

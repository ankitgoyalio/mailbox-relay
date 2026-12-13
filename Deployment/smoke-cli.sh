#!/bin/bash
set -euo pipefail
umask 077
environment=$1
relay=$2
[[ $("$relay" --environment) == "$environment" ]] || exit 1
help=$("$relay" --help </dev/null)
[[ $help == *"Environment: $environment"* && $help == *" setup"* && $help == *" sync now"* && $help != *CLIENT_JSON* ]] || exit 1

# Configured setup must stop before reading the installed configuration.
setup_status=0
setup=$("$relay" setup </dev/null 2>&1) || setup_status=$?
[[ $setup_status == 1 && $setup == *"This build includes one Desktop client for both mailboxes."* ]] || exit 1
[[ $setup == *"Run login enrollment in an interactive terminal"* ]] || exit 1
[[ $setup == *"Environment: $environment"* && $setup != *JSON* && $setup != *.json* ]] || exit 1

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cat > "$scratch/relay.json" <<JSON
{"environment":"$environment","primaryEmail":"primary@example.test","secondaryEmail":"secondary@example.test",
 "fixture":{"baseURL":"http://127.0.0.1:1"}}
JSON
status=$("$relay" --config "$scratch/relay.json" status </dev/null)
[[ $status == *"Checkpoint: none"* && $status == *"Pending updates: 0"* ]] || exit 1

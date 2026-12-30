#!/usr/bin/env bash
set -euo pipefail

# Puts a signing identity where codesign finds it on a CI runner. The release workflow
# imports the real one and CI a throwaway one, so every PR exercises the release's path.
#
#   IDENTITY_P12       base64 PKCS#12 file
#   IDENTITY_PASSWORD  its password

# It changes the keychain search list, which on someone's Mac would outlive the run.
[ -n "${CI:-}" ] || { echo "error: only for CI. Use create-signing-identity.sh locally." >&2; exit 1; }
[ -n "${IDENTITY_P12:-}" ] && [ -n "${IDENTITY_PASSWORD:-}" ] || {
  echo "::error::the signing identity or its password is not set"
  exit 1
}

KEYCHAIN="$RUNNER_TEMP/signing.keychain-db"
KEYCHAIN_PASSWORD="$(openssl rand -hex 24)"
P12="$RUNNER_TEMP/identity.p12"
trap 'rm -f "$P12"' EXIT

printf '%s' "$IDENTITY_P12" | base64 -d > "$P12"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security set-keychain-settings -t 3600 "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security import "$P12" -k "$KEYCHAIN" -P "$IDENTITY_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" > /dev/null

# macOS 26 only finds identities in keychains on this list, even when codesign is given the
# keychain by path. macOS 27 doesn't need it, so leaving it out works locally and fails here.
EXISTING=()
while IFS= read -r line; do
  EXISTING+=("$(sed -E 's/^[[:space:]]*"(.*)"$/\1/' <<<"$line")")
done < <(security list-keychains -d user)
security list-keychains -d user -s "$KEYCHAIN" ${EXISTING[@]+"${EXISTING[@]}"}

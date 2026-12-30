#!/usr/bin/env bash
set -euo pipefail

# Creates the self-signed identity Portmon is signed with, in the login keychain, and
# stores the same one as GitHub Actions secrets so releases match local builds.
#
# macOS ties permissions such as Automation to how an app is signed. An ad-hoc signature
# is different for every build, so each update loses them. One certificate keeps them.
# It is not an Apple Developer ID and does nothing for Gatekeeper.
#
# Run it once. Replacing the identity makes macOS ask for the permissions again.
#
# Risk, accepted for this setup: whoever can use the key can sign something as Portmon and
# inherit its permissions. That's why it isn't shared with any other app. Remove it with:
#   security delete-identity -c "Portmon Signing" ~/Library/Keychains/login.keychain-db

NAME="Portmon Signing"
REPO="buluma/portmon"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
# Newer OpenSSL writes PKCS#12 files `security import` can't read.
OPENSSL=/usr/bin/openssl

if security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
  echo "\"$NAME\" already exists in the login keychain."
  exit 0
fi

gh auth status >/dev/null || { echo "error: sign in with gh first, so the identity isn't created without its copy" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
umask 077
PASSWORD="$("$OPENSSL" rand -hex 24)"

"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 3650 -sha256 \
  -subj "/CN=$NAME" \
  -addext "basicConstraints=critical,CA:FALSE" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
P12_PASSWORD="$PASSWORD" "$OPENSSL" pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -name "$NAME" -out "$TMP/identity.p12" -passout env:P12_PASSWORD

base64 -i "$TMP/identity.p12" | gh secret set SIGNING_IDENTITY_P12 -R "$REPO"
printf '%s' "$PASSWORD" | gh secret set SIGNING_IDENTITY_PASSWORD -R "$REPO"

# -T lets codesign use the key. macOS still asks for the login password on first use.
security import "$TMP/identity.p12" -k "$KEYCHAIN" -P "$PASSWORD" -T /usr/bin/codesign >/dev/null
echo "Created \"$NAME\". scripts/install-local.sh and the release workflow will use it."

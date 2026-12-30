#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="${APP_NAME:-Portmon}"
EXECUTABLE_NAME="${EXECUTABLE_NAME:-portmon}"
SOURCE_APP="$ROOT/dist/$APP_NAME.app"
INSTALL_DIR="${INSTALL_DIR:-$HOME/Applications}"
INSTALLED_APP="$INSTALL_DIR/$APP_NAME.app"
ENABLE_LOGIN="${ENABLE_LOGIN:-1}"

# The identity releases are signed with, so macOS keeps the app's permissions when a local
# build replaces a release or the other way round. Without it the build is ad-hoc signed.
if [ -z "${SIGN_IDENTITY:-}" ] && security find-certificate -c "Portmon Signing" >/dev/null 2>&1; then
    export SIGN_IDENTITY="Portmon Signing"
fi

"$ROOT/scripts/build-app.sh"

mkdir -p "$INSTALL_DIR"

pkill -f "$ROOT/dist/$APP_NAME.app/Contents/MacOS/$EXECUTABLE_NAME" || true
pkill -f "$INSTALLED_APP/Contents/MacOS/$EXECUTABLE_NAME" || true

rm -rf "$INSTALLED_APP"
ditto "$SOURCE_APP" "$INSTALLED_APP"

xattr -dr com.apple.quarantine "$INSTALLED_APP" 2>/dev/null || true
codesign --verify --deep --strict "$INSTALLED_APP"

if [[ "$ENABLE_LOGIN" == "1" ]]; then
    LOGIN_STATUS="$("$INSTALLED_APP/Contents/MacOS/$EXECUTABLE_NAME" --enable-login)"

    if [[ "$LOGIN_STATUS" == "requires-approval" ]]; then
        echo "Open at Login requires approval in System Settings > General > Login Items."
    else
        echo "Open at Login: $LOGIN_STATUS"
    fi
fi

open -n "$INSTALLED_APP"

echo "Installed $INSTALLED_APP"

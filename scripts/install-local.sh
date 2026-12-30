#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="${APP_NAME:-Portmon}"
EXECUTABLE_NAME="${EXECUTABLE_NAME:-portmon}"
SOURCE_APP="$ROOT/dist/$APP_NAME.app"
# Where the DMG tells people to drag it, so a local build replaces the release rather than
# leaving a second copy behind.
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
INSTALLED_APP="$INSTALL_DIR/$APP_NAME.app"
ENABLE_LOGIN="${ENABLE_LOGIN:-1}"

# The identity releases are signed with, so macOS keeps the app's permissions when a local
# build replaces a release or the other way round. Without it the build is ad-hoc signed.
if [ -z "${SIGN_IDENTITY:-}" ] && security find-certificate -c "Portmon Signing" >/dev/null 2>&1; then
    export SIGN_IDENTITY="Portmon Signing"
fi

# Sparkle compares build numbers. A lower one than the latest release makes the app offer to
# replace this build with that release. An equal one doesn't, and still finds the next release.
if [ -z "${VERSION:-}" ] || [ -z "${BUILD_NUMBER:-}" ]; then
    FEED_URL="${SPARKLE_FEED_URL:-https://github.com/buluma/portmon/releases/latest/download/appcast.xml}"
    INSTALLED_PLIST="$INSTALLED_APP/Contents/Info.plist"

    if FEED="$(curl -fsSL --max-time 15 "$FEED_URL")"; then
        feed_value () { xmllint --xpath "string(//item[1]/*[local-name()='$1'])" - <<<"$FEED"; }
        BASE_VERSION="$(feed_value shortVersionString)"
        BASE_BUILD="$(feed_value version)"
    elif [ -f "$INSTALLED_PLIST" ]; then
        echo "warning: couldn't read the update feed, using the installed app's version" >&2
        BASE_VERSION="$(plutil -extract CFBundleShortVersionString raw "$INSTALLED_PLIST")"
        BASE_BUILD="$(plutil -extract CFBundleVersion raw "$INSTALLED_PLIST")"
    else
        BASE_VERSION=""
        BASE_BUILD=""
    fi

    # Both end up in Info.plist, so nothing but a plain version may come from the network.
    if ! [[ "$BASE_VERSION" =~ ^[0-9]+(\.[0-9]+)*(-local)?$ && "$BASE_BUILD" =~ ^[0-9]+$ ]]; then
        echo "error: couldn't find the latest release's version. Set VERSION and BUILD_NUMBER." >&2
        exit 1
    fi

    export VERSION="${VERSION:-${BASE_VERSION%-local}-local}"
    export BUILD_NUMBER="${BUILD_NUMBER:-$BASE_BUILD}"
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

for OTHER_APP in "/Applications/$APP_NAME.app" "$HOME/Applications/$APP_NAME.app"; do
    if [ "$OTHER_APP" != "$INSTALLED_APP" ] && [ -d "$OTHER_APP" ]; then
        echo "note: there is another copy at $OTHER_APP" >&2
    fi
done

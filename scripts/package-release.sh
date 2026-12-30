#!/usr/bin/env bash
set -euo pipefail

# Turns an unsigned build into the files a release publishes: package-release.sh <app.tgz>.
#
# The release workflow runs this on a runner that never built anything. It uses only macOS
# tools and this repository's scripts, because whatever runs here can take both keys: the
# one macOS ties permissions to, and the one installed copies accept updates from. CI runs
# it with throwaway keys, so a tag is never the first time it's tried.
#
#   VERSION, BUILD_NUMBER  the ones the app was built with
#   SIGN_IDENTITY          a codesign identity
#   SPARKLE_PRIVATE_KEY    the exported update key

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCHIVE="${1:?usage: package-release.sh <app.tgz>}"
VERSION="${VERSION:?set VERSION}"
export VERSION BUILD_NUMBER="${BUILD_NUMBER:?set BUILD_NUMBER}"
: "${SIGN_IDENTITY:?set SIGN_IDENTITY}" "${SPARKLE_PRIVATE_KEY:?set SPARKLE_PRIVATE_KEY}"

APP_DIR="$ROOT/dist/Portmon.app"
DMG_NAME="portmon-$VERSION.dmg"

# The build that made this archive isn't trusted. tar refuses paths that climb out of the
# target or go through a symlink, so it can't replace the scripts that hold the keys.
UNPACKED="$(mktemp -d)"
trap 'rm -rf "$UNPACKED"' EXIT
tar -xzf "$ARCHIVE" -C "$UNPACKED"
if [ -L "$UNPACKED/Portmon.app" ] || [ ! -d "$UNPACKED/Portmon.app" ]; then
  echo "error: the archive doesn't contain Portmon.app" >&2
  exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$ROOT/dist"
mv "$UNPACKED/Portmon.app" "$APP_DIR"

"$ROOT/scripts/sign-app.sh" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
SKIP_BUILD=1 APP_NAME=Portmon EXECUTABLE_NAME=portmon "$ROOT/scripts/build-dmg.sh"
"$ROOT/scripts/sign-update.sh"
(cd "$ROOT/dist" && shasum -a 256 "$DMG_NAME" > "$DMG_NAME.sha256")

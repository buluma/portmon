#!/usr/bin/env bash
set -euo pipefail

# Signs a built app bundle and everything inside it: sign-app.sh <Portmon.app>.
#
# Separate from build-app.sh because releases are built on one runner and signed on another.
#
#   SIGN_IDENTITY  defaults to "-", an ad-hoc signature

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="${1:?usage: sign-app.sh <app bundle>}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

# Hardened runtime enforces library validation, which requires every loaded
# framework to share the app's Team ID. Ad-hoc signatures have no Team ID, so
# enabling it on a local build makes the app refuse to load Sparkle at all.
#
# A self-signed app has no Team ID either, but it keeps its permissions across builds, so
# it needs the runtime: without it any local process can inject a library and use them.
# Its entitlements lift library validation only, and keep Automation working.
SIGN_FLAGS=(--force)
APP_SIGN_FLAGS=()
if [ "$SIGN_IDENTITY" != "-" ]; then
  SIGN_FLAGS+=(--options runtime)
  if [[ "$SIGN_IDENTITY" == "Developer ID"* ]]; then
    SIGN_FLAGS+=(--timestamp)
  else
    APP_SIGN_FLAGS+=(--entitlements "$ROOT/Resources/SelfSigned.entitlements")
  fi
fi

sign () {
  codesign "${SIGN_FLAGS[@]}" "${@:2}" --sign "$SIGN_IDENTITY" "$1"
}

# Signed innermost first: the XPC services and helpers are code in their own
# right, and signing the framework before them invalidates its seal.
SPARKLE_FRAMEWORK="$APP_DIR/Contents/Frameworks/Sparkle.framework"
if [ -d "$SPARKLE_FRAMEWORK" ]; then
  SPARKLE_VERSION_DIR="$SPARKLE_FRAMEWORK/Versions/B"
  for xpc in "$SPARKLE_VERSION_DIR/XPCServices/"*.xpc; do
    [ -e "$xpc" ] && sign "$xpc"
  done
  [ -e "$SPARKLE_VERSION_DIR/Updater.app" ] && sign "$SPARKLE_VERSION_DIR/Updater.app"
  [ -e "$SPARKLE_VERSION_DIR/Autoupdate" ] && sign "$SPARKLE_VERSION_DIR/Autoupdate"
  sign "$SPARKLE_FRAMEWORK"
fi

# The app signs last, once everything nested inside it is already signed.
sign "$APP_DIR" ${APP_SIGN_FLAGS[@]+"${APP_SIGN_FLAGS[@]}"}

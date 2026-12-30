#!/usr/bin/env bash
set -euo pipefail

# Signs a built DMG for Sparkle and writes the update feed that offers it.
#
# The feed is uploaded to the GitHub release next to the DMG, and installed copies read
# it from the "latest release" URL. Publishing the release is what ships the update.
#
#   VERSION              e.g. 0.3.7
#   BUILD_NUMBER         the CFBundleVersion the app was built with
#   SPARKLE_PRIVATE_KEY  the exported key, for CI. Without it Sparkle's sign_update reads
#                        the key from the login keychain, account "portmon".
#   DOWNLOAD_URL         override only to test

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="${APP_NAME:-Portmon}"
EXECUTABLE_NAME="${EXECUTABLE_NAME:-portmon}"
VERSION="${VERSION:?set VERSION, e.g. VERSION=0.3.7}"
BUILD_NUMBER="${BUILD_NUMBER:?set BUILD_NUMBER to the one the app was built with}"

DMG_NAME="$EXECUTABLE_NAME-$VERSION.dmg"
DMG_PATH="$ROOT/dist/$DMG_NAME"
APP_DIR="$ROOT/dist/$APP_NAME.app"
APPCAST="$ROOT/dist/appcast.xml"
RELEASE_URL="https://github.com/buluma/portmon/releases/tag/v$VERSION"
DOWNLOAD_URL="${DOWNLOAD_URL:-https://github.com/buluma/portmon/releases/download/v$VERSION/$DMG_NAME}"

# The appcast must name the version inside the app, or Sparkle offers the same update forever.
BUILT_NUMBER="$(plutil -extract CFBundleVersion raw "$APP_DIR/Contents/Info.plist")"
if [ "$BUILT_NUMBER" != "$BUILD_NUMBER" ]; then
  echo "error: the app is build $BUILT_NUMBER, not $BUILD_NUMBER" >&2
  exit 1
fi

if [ -n "${SPARKLE_PRIVATE_KEY:-}" ]; then
  ED_SIGNATURE="$(SPARKLE_PRIVATE_KEY="$SPARKLE_PRIVATE_KEY" xcrun swift "$ROOT/scripts/sign-update.swift" "$DMG_PATH")"
else
  # The path matters: Sparkle also ships an old_dsa_scripts/sign_update, which makes
  # signatures no current copy accepts.
  SIGN_UPDATE="$(find "$ROOT/.build/artifacts" -path "*/Sparkle/bin/sign_update" -type f -print -quit)"
  [ -n "$SIGN_UPDATE" ] || { echo "error: sign_update not found in Sparkle's artifacts" >&2; exit 1; }
  ED_SIGNATURE="$("$SIGN_UPDATE" --account portmon -p "$DMG_PATH")"
fi

# Signing with the wrong key succeeds, and then every installed copy refuses the update.
# So check it the way they will: against the public key inside the app.
PUBLIC_KEY="$(plutil -extract SUPublicEDKey raw "$APP_DIR/Contents/Info.plist")"
xcrun swift "$ROOT/scripts/verify-update.swift" "$DMG_PATH" "$ED_SIGNATURE" "$PUBLIC_KEY"

cat > "$APPCAST" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>$APP_NAME</title>
    <item>
      <title>$VERSION</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$BUILD_NUMBER</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <description><![CDATA[<p><a href="$RELEASE_URL">What's new in $APP_NAME $VERSION</a></p>]]></description>
      <enclosure
        url="$DOWNLOAD_URL"
        length="$(stat -f%z "$DMG_PATH")"
        type="application/octet-stream"
        sparkle:edSignature="$ED_SIGNATURE" />
    </item>
  </channel>
</rss>
XML

xmllint --noout "$APPCAST"
echo "Wrote $APPCAST"

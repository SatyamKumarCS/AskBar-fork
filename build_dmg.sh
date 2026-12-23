#!/usr/bin/env bash
# build_dmg.sh — Build AskBar in Release and package it as a DMG.
# Uses only macOS built-ins (xcodebuild, codesign, hdiutil, notarytool). No Homebrew needed.

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
SCHEME="AskBar"
CONFIG="Release"
BUILD_DIR="$PROJECT_DIR/build"
APP_NAME="AskBar.app"
DMG_NAME="AskBar.dmg"
VOL_NAME="AskBar"
STAGING="$BUILD_DIR/dmg-staging"

echo "▶︎ Cleaning build dir…"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR" "$STAGING"

echo "▶︎ Building $SCHEME ($CONFIG)…"
BUILD_LOG="$BUILD_DIR/xcodebuild.log"
if ! xcodebuild \
  -project "$PROJECT_DIR/AskBar.xcodeproj" \
  -scheme "$SCHEME" \
  -configuration "$CONFIG" \
  -derivedDataPath "$BUILD_DIR/DerivedData" \
  -destination 'platform=macOS,arch=arm64' \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  build > "$BUILD_LOG" 2>&1; then
  echo "✖ Build failed — last 60 log lines:"
  tail -60 "$BUILD_LOG"
  exit 1
fi
tail -5 "$BUILD_LOG"

APP_PATH="$BUILD_DIR/DerivedData/Build/Products/$CONFIG/$APP_NAME"
if [ ! -d "$APP_PATH" ]; then
  echo "✖ Build failed: $APP_PATH not found"
  exit 1
fi

# ── Signing ────────────────────────────────────────────────────────────────
# Best available identity, in this order:
#   1. "Developer ID Application" (Apple Developer Program): hardened-runtime
#      signature, then the DMG is notarized and stapled so it opens on any Mac
#      with a plain double-click. One-time setup:
#        a. Xcode → Settings → Accounts → Manage Certificates → + → Developer ID Application
#        b. xcrun notarytool store-credentials askbar-notary \
#             --apple-id YOUR_APPLE_ID --team-id YOUR_TEAM_ID --password APP_SPECIFIC_PASSWORD
#   2. "AskBar Local Signing" (sudo ./setup-signing.sh): stable local identity
#      so Screen/Mic/Speech permissions survive rebuilds. Not notarized.
#   3. Ad-hoc. Not notarized.
# Overrides: SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" NOTARY_PROFILE=askbar-notary
SIGN_IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application/ {print $2; exit}')}"
NOTARY_PROFILE="${NOTARY_PROFILE:-askbar-notary}"
ENTITLEMENTS="$PROJECT_DIR/AskBar/AskBar.entitlements"
DMG_PATH="$BUILD_DIR/$DMG_NAME"

# Strip extended attributes (Finder info, provenance): codesign rejects them
# with "resource fork, Finder information, or similar detritus not allowed".
xattr -cr "$APP_PATH"

echo "▶︎ Signing the app…"
if [ -n "$SIGN_IDENTITY" ]; then
  MODE="developer_id"
  echo "  Using '$SIGN_IDENTITY' (hardened runtime, will notarize)."
  # Nested code first (bundled frameworks/dylibs, if any), then the app.
  while IFS= read -r -d '' nested; do
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$nested"
  done < <(find "$APP_PATH/Contents" \( -name "*.dylib" -o -name "*.framework" -o -name "*.xpc" \) -print0)
  codesign --force --options runtime --timestamp \
    --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" "$APP_PATH"
else
  SIGN_ID="-"
  if security find-identity -v -p codesigning 2>/dev/null | grep -q "AskBar Local Signing"; then
    MODE="local"
    SIGN_ID="AskBar Local Signing"
    echo "  Using stable identity 'AskBar Local Signing' (permissions persist across rebuilds)."
  else
    MODE="adhoc"
    echo "  No Developer ID or local identity found — signing ad-hoc."
    echo "  Run ./setup-signing.sh once to keep Screen/Mic/Speech permissions across rebuilds."
  fi
  codesign --force --sign "$SIGN_ID" \
    --options runtime \
    --entitlements "$ENTITLEMENTS" \
    "$APP_PATH"
fi
codesign --verify --deep --strict --verbose=2 "$APP_PATH"

echo "▶︎ Copying .app to staging…"
cp -R "$APP_PATH" "$STAGING/"
ln -s /Applications "$STAGING/Applications"

if [ "$MODE" != "developer_id" ]; then
  # Not notarized: macOS blocks the first launch, so ship the steps in the DMG.
  cat > "$STAGING/How to open AskBar.txt" <<'NOTE'
How to open AskBar (first time only)
====================================

AskBar is not notarized by Apple yet, so macOS blocks it the first time.

1. Drag AskBar into the Applications folder.
2. Open AskBar from Applications. macOS says it can't verify the app —
   click "Done" (do NOT click "Move to Bin").
3. Open System Settings → Privacy & Security. Scroll down to the message
   "AskBar was blocked to protect your Mac" and click "Open Anyway".
   Enter your Mac password if asked.
4. Open AskBar again and click "Open".

You only need to do this once. After that AskBar opens normally.
NOTE
fi

echo "▶︎ Creating DMG…"
rm -f "$DMG_PATH"
hdiutil create \
  -volname "$VOL_NAME" \
  -srcfolder "$STAGING" \
  -ov \
  -format UDZO \
  -fs HFS+ \
  "$DMG_PATH" >/dev/null

if [ "$MODE" = "developer_id" ]; then
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
  if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    echo "▶︎ Notarizing with Apple (usually 1–5 minutes)…"
    NOTARY_LOG="$BUILD_DIR/notary.log"
    xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait | tee "$NOTARY_LOG"
    if grep -q "status: Accepted" "$NOTARY_LOG"; then
      xcrun stapler staple "$DMG_PATH"
      xcrun stapler validate "$DMG_PATH"
      spctl --assess --type open --context context:primary-signature --verbose "$DMG_PATH" || true
      echo "✅ Notarized DMG: $DMG_PATH — opens on any Mac with a double-click."
    else
      SUB_ID=$(awk '/^  id:/ {print $2; exit}' "$NOTARY_LOG")
      echo "✖ Notarization was not accepted. See why with:"
      echo "    xcrun notarytool log $SUB_ID --keychain-profile $NOTARY_PROFILE"
      exit 1
    fi
  else
    echo "⚠︎ Signed with Developer ID but NOT notarized: no notary profile '$NOTARY_PROFILE'."
    echo "  Run once:  xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id … --team-id … --password …"
  fi
fi

echo "✅ DMG created: $DMG_PATH"
ls -lh "$DMG_PATH"

if [ "$MODE" != "developer_id" ]; then
  echo ""
  echo "ℹ︎ This DMG is not notarized. On first launch users click Done on the warning, then"
  echo "  System Settings → Privacy & Security → Open Anyway (steps are in 'How to open AskBar.txt' inside the DMG)."
  echo "  To remove this step for everyone, set up a Developer ID — see the comments in this script."
fi

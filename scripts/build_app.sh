#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="MeetRecorder"
APP_BUNDLE="$ROOT_DIR/dist/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX13.3.sdk"
MODULE_CACHE="/tmp/meetrecorder-module-cache"

if [[ ! -d "$SDK_PATH" ]]; then
    SDK_PATH="$(xcrun --show-sdk-path)"
fi

echo "Building $APP_NAME with swiftc..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$MODULE_CACHE"

swiftc \
    -parse-as-library \
    -O \
    -module-cache-path "$MODULE_CACHE" \
    -sdk "$SDK_PATH" \
    -target "$(uname -m)-apple-macosx13.0" \
    -framework ScreenCaptureKit \
    -framework AVFoundation \
    -framework CoreMedia \
    -framework CoreAudio \
    -framework AppKit \
    -framework SwiftUI \
    "$ROOT_DIR"/Sources/MeetRecorder/*.swift \
    -o "$MACOS_DIR/$APP_NAME"

cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
chmod +x "$MACOS_DIR/$APP_NAME"

# Sign with the fixed local identity when it exists (scripts/make_signing_cert.sh), so macOS keeps the
# Screen Recording / Microphone permissions across rebuilds. Ad-hoc signing changes every build.
SIGN_IDENTITY="MeetRecorder Local Signing"
SIGN_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
# Fail instead of silently falling back to ad-hoc signing when the keychain lookup itself fails.
# (security exits 0 even for a missing keychain, so check the file first.)
[[ -f "$SIGN_KEYCHAIN" ]] || { echo "error: login keychain not found: $SIGN_KEYCHAIN" >&2; exit 1; }
IDENTITIES="$(security find-identity -p codesigning "$SIGN_KEYCHAIN")" || {
    echo "error: could not list code-signing identities in $SIGN_KEYCHAIN" >&2
    exit 1
}
# Sign by certificate hash so a duplicate identity with the same name cannot make codesign ambiguous.
SIGN_HASH="$(printf '%s\n' "$IDENTITIES" | awk -v name="\"$SIGN_IDENTITY\"" 'index($0, name) { print $2; exit }')"
if [[ -n "$SIGN_HASH" ]]; then
    echo "Code-signing $APP_BUNDLE ($SIGN_IDENTITY, $SIGN_HASH)..."
    codesign --force --deep --sign "$SIGN_HASH" --keychain "$SIGN_KEYCHAIN" "$APP_BUNDLE"
else
    echo "Code-signing $APP_BUNDLE (ad-hoc; run 'make signing-cert' to keep permissions across rebuilds)..."
    codesign --force --deep --sign - "$APP_BUNDLE"
fi

echo "Done: $APP_BUNDLE"

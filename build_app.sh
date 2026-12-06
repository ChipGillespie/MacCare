#!/bin/zsh
set -e

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_BUNDLE="$PROJECT_DIR/build/MacCare.app"

mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$PROJECT_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

swiftc -O -target arm64-apple-macosx14.0 \
  "$PROJECT_DIR/Sources/Models.swift" \
  "$PROJECT_DIR/Sources/TouchIDManager.swift" \
  "$PROJECT_DIR/Sources/SystemScanner.swift" \
  "$PROJECT_DIR/Sources/SpaceLensScanner.swift" \
  "$PROJECT_DIR/Sources/AppUninstaller.swift" \
  "$PROJECT_DIR/Sources/FileHunter.swift" \
  "$PROJECT_DIR/Sources/AppUpdater.swift" \
  "$PROJECT_DIR/Sources/MalwareScanner.swift" \
  "$PROJECT_DIR/Sources/NetworkPrivacyMonitor.swift" \
  "$PROJECT_DIR/Sources/LsofParser.swift" \
  "$PROJECT_DIR/Sources/ScreenCleanerManager.swift" \
  "$PROJECT_DIR/Sources/ContentView.swift" \
  "$PROJECT_DIR/Sources/MacCareApp.swift" \
  -o "$APP_BUNDLE/Contents/MacOS/MacCare"

if [ ! -f "$APP_BUNDLE/Contents/Resources/AppIcon.icns" ]; then
  swift "$PROJECT_DIR/make_icon.swift" "$PROJECT_DIR"
  iconutil -c icns "$PROJECT_DIR/build/AppIcon.iconset" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1)"
fi

if [ -n "$SIGN_IDENTITY" ]; then
  echo "Signing $APP_BUNDLE with identity: $SIGN_IDENTITY"
  codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
else
  echo "No Apple Development identity found; falling back to ad-hoc signing."
  codesign --force --deep --sign - "$APP_BUNDLE"
fi
echo "Built $APP_BUNDLE successfully."
echo "To install to /Applications, run:"
echo "  ditto \"$APP_BUNDLE\" /Applications/MacCare.app"

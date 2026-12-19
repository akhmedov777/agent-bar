#!/bin/bash
# Builds Agent Bar.app.
#   --install  copy it to ~/Applications and start it
#   --dmg      build a universal (Apple silicon + Intel) app, sign it with
#              Developer ID and pack it into build/AgentBar.dmg for download.
#              Set NOTARY_PROFILE to a `xcrun notarytool store-credentials`
#              profile name to also notarize it.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Agent Bar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

ARCHS=(arm64)
[[ "${1:-}" == "--dmg" ]] && ARCHS=(arm64 x86_64)
BINS=()
for arch in "${ARCHS[@]}"; do
  swiftc -O -swift-version 5 -parse-as-library \
    -target "$arch-apple-macos14.0" \
    Sources/*.swift \
    -framework IOKit -framework ServiceManagement \
    -o "build/AgentBar-$arch"
  BINS+=("build/AgentBar-$arch")
done
lipo -create "${BINS[@]}" -output "$APP/Contents/MacOS/AgentBar"
rm -f "${BINS[@]}"

cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp Resources/* "$APP/Contents/Resources/" 2>/dev/null || true

if [[ "${1:-}" == "--dmg" ]]; then
  ID=$(security find-identity -v -p codesigning | grep -o '"Developer ID Application[^"]*"' | head -1 | tr -d '"')
  [[ -z "$ID" ]] && { echo "No Developer ID Application certificate found"; exit 1; }
  codesign --force --options runtime --timestamp --sign "$ID" "$APP"
  codesign --verify --strict "$APP"

  DMG="build/AgentBar.dmg"
  STAGE="build/dmg"
  rm -rf "$STAGE" "$DMG"
  mkdir -p "$STAGE"
  cp -R "$APP" "$STAGE/"
  ln -s /Applications "$STAGE/Applications"
  hdiutil create -volname "Agent Bar" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
  rm -rf "$STAGE"
  codesign --force --timestamp --sign "$ID" "$DMG"

  if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
  fi
  echo "Built $DMG"
  exit 0
fi

codesign --force --sign - "$APP" >/dev/null 2>&1
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x AgentBar 2>/dev/null || true
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/Agent Bar.app"
  cp -R "$APP" "$HOME/Applications/"
  open "$HOME/Applications/Agent Bar.app"
  echo "Installed to ~/Applications/Agent Bar.app"
fi

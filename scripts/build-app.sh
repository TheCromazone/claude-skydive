#!/bin/zsh
# Builds dist/Claude Skydive.app. Usage: scripts/build-app.sh [--install] [--playground]
# --install moves the app to the Applications folder, so there is only ever one copy.
set -euo pipefail
cd "${0:A:h}/.."

swift build -c release --product ClaudeSkydive
swift build -c release --product skydive-mcp
bin="$(swift build -c release --show-bin-path)"

app="dist/Claude Skydive.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Helpers"
cp "$bin/ClaudeSkydive" "$app/Contents/MacOS/Claude Skydive"
cp "$bin/skydive-mcp" "$app/Contents/Helpers/skydive-mcp"
cp scripts/Info.plist "$app/Contents/Info.plist"

# The icon is drawn by the app's own code, so it always matches the one inside the app.
set_dir="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$set_dir"
"$bin/ClaudeSkydive" --icon "$set_dir"
iconutil -c icns "$set_dir" -o "$app/Contents/Resources/AppIcon.icns"

# SIGN_IDENTITY can name a Developer ID. Otherwise a certificate called "Claude Skydive Local Signing" in the login
# keychain is used if there is one. With neither, every build counts as a new app and macOS forgets its permissions.
identity="${SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
  identity="$(security find-identity -p codesigning | awk '/"Claude Skydive Local Signing"/ { print $2; exit }')"
fi
identity="${identity:--}"
codesign --force --options runtime --sign "$identity" "$app/Contents/Helpers/skydive-mcp"
codesign --force --options runtime --entitlements scripts/app.entitlements --sign "$identity" "$app"
codesign --verify --strict "$app"
echo "Built $app"

if (( ${argv[(Ie)--playground]} )); then
  swift build -c release --product SkydivePlayground
  play="dist/Skydive Playground.app"
  rm -rf "$play"
  mkdir -p "$play/Contents/MacOS"
  cp "$bin/SkydivePlayground" "$play/Contents/MacOS/Skydive Playground"
  plutil -create xml1 "$play/Contents/Info.plist"
  plutil -insert CFBundleIdentifier -string dev.claudeskydive.playground "$play/Contents/Info.plist"
  plutil -insert CFBundleName -string "Skydive Playground" "$play/Contents/Info.plist"
  plutil -insert CFBundleExecutable -string "Skydive Playground" "$play/Contents/Info.plist"
  plutil -insert CFBundlePackageType -string APPL "$play/Contents/Info.plist"
  codesign --force --sign "$identity" "$play"
  echo "Built $play"
fi

if (( ${argv[(Ie)--install]} )); then
  place="/Applications/Claude Skydive.app"
  if pgrep -xq "Claude Skydive"; then echo "Quit Claude Skydive first, then run this again."; exit 1; fi
  rm -rf "$place"
  ditto "$app" "$place"
  codesign --verify --strict "$place"
  rm -rf "$app"
  echo "Installed $place"
fi

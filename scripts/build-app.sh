#!/bin/zsh
# Builds dist/Claude Skydive.app. Usage: scripts/build-app.sh [--playground]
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

# SIGN_IDENTITY can name a Developer ID. Without one the app is signed for this Mac only, and macOS asks
# for its permissions again after each rebuild.
identity="${SIGN_IDENTITY:--}"
codesign --force --options runtime --sign "$identity" "$app/Contents/Helpers/skydive-mcp"
codesign --force --options runtime --entitlements scripts/app.entitlements --sign "$identity" "$app"
codesign --verify --strict "$app"
echo "Built $app"

if [[ "${1:-}" == "--playground" ]]; then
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
  codesign --force --sign - "$play"
  echo "Built $play"
fi

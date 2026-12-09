#!/bin/bash
# Builds Enclave.app (SwiftUI app + bundled `sandbox` CLI) into ./build.noindex
# (the .noindex suffix keeps Spotlight from listing a second copy of the app).
#   scripts/build-app.sh            build only
#   scripts/build-app.sh --install  also copy to ~/Applications
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product Enclave
swift build -c release --product sandbox
BIN="$(swift build -c release --show-bin-path)"

APP="build.noindex/Enclave.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp "$BIN/Enclave" "$APP/Contents/MacOS/Enclave"
cp "$BIN/sandbox" "$APP/Contents/Helpers/sandbox"

VERSION="0.2.1"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Enclave</string>
  <key>CFBundleDisplayName</key><string>Enclave</string>
  <key>CFBundleIdentifier</key><string>dev.enclave.Enclave</string>
  <key>CFBundleExecutable</key><string>Enclave</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST

# App icon (drawn at build time; no binary assets in the repo).
if swift scripts/make-icon.swift build.noindex/AppIcon.iconset >/dev/null 2>&1; then
  iconutil -c icns build.noindex/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns" || true
fi

# Sign with the Apple Development certificate (Personal Team 4SW6BXP9GS) so macOS
# privacy permissions survive rebuilds. Falls back to ad-hoc if it's missing.
# No App Sandbox: Enclave must launch tart.
SIGN_ID="${SIGN_ID:-Apple Development}"
if ! security find-identity -v -p codesigning | grep -q "$SIGN_ID"; then
  echo "warning: no '$SIGN_ID' identity found; falling back to ad-hoc signing" >&2
  SIGN_ID="-"
fi
codesign --force --sign "$SIGN_ID" "$APP/Contents/Helpers/sandbox"
codesign --force --sign "$SIGN_ID" "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/Enclave.app"
  cp -R "$APP" "$HOME/Applications/Enclave.app"
  echo "Installed to ~/Applications/Enclave.app"
fi

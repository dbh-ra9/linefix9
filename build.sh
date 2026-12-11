#!/bin/sh
# Builds LineFix.app next to this script. Requires Xcode or the Command Line Tools
# (install with: xcode-select --install).
set -e
cd "$(dirname "$0")"
APP=LineFix.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
# Universal binary: Apple Silicon + Intel, macOS 13+
TMP=$(mktemp -d)
swiftc -O -target arm64-apple-macos13  -o "$TMP/arm64"  LineFix.swift
swiftc -O -target x86_64-apple-macos13 -o "$TMP/x86_64" LineFix.swift
lipo -create "$TMP/arm64" "$TMP/x86_64" -output "$APP/Contents/MacOS/LineFix"
rm -rf "$TMP"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.linefix.overlay</string>
  <key>CFBundleName</key><string>LineFix</string>
  <key>CFBundleExecutable</key><string>LineFix</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.0</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF
codesign -s - --force "$APP" >/dev/null 2>&1 || true   # ad-hoc signature for local use
echo "Built $(pwd)/$APP"

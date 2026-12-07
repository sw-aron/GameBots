#!/bin/zsh
# Build "Idle Slayer Bot.app" (the panel, with the bot inside) and put it on the Desktop.
# usage: ./makeapp.sh [folder]   (default ~/Desktop)
#
# The app is ad-hoc signed with its requirement pinned to the bundle id, so the
# Screen Recording and Accessibility permissions carry over between rebuilds.
set -e
ROOT="${0:A:h}"
DEST="${1:-$HOME/Desktop}"
APP="$DEST/Idle Slayer Bot.app"
cd "$ROOT"

swiftc -O isb.swift -o isb
swiftc -O isbpanel.swift -o isbpanel

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp isbpanel isb "$APP/Contents/MacOS/"
cp AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>             <string>Idle Slayer Bot</string>
  <key>CFBundleDisplayName</key>      <string>Idle Slayer Bot</string>
  <key>CFBundleIdentifier</key>       <string>com.aron.idleslayerbot.panel</string>
  <key>CFBundleExecutable</key>       <string>isbpanel</string>
  <key>CFBundleIconFile</key>         <string>AppIcon</string>
  <key>CFBundlePackageType</key>      <string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key>   <string>13.0</string>
  <key>NSHighResolutionCapable</key>  <true/>
</dict>
</plist>
PLIST
# Ad-hoc signatures normally identify the app by a hash of its exact binary, so every
# rebuild looks like a new app to macOS privacy settings. Pin the designated
# requirement to the bundle id instead, so Screen Recording / Accessibility
# permissions survive rebuilds.
REQ='designated => identifier "com.aron.idleslayerbot.panel"'
codesign --force --sign - --identifier com.aron.idleslayerbot.panel -r="$REQ" "$APP/Contents/MacOS/isb"   # helper first
codesign --force --sign - --identifier com.aron.idleslayerbot.panel -r="$REQ" "$APP"
touch "$APP"
echo "built: $APP"

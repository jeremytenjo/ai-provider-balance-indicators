#!/bin/zsh
# Builds "AI Balance.app". Usage: ./build.sh [--install]  (--install copies to ~/Applications and launches)
set -euo pipefail
cd "$(dirname "$0")"

APP="build/AI Balance.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/*.svg "$APP/Contents/Resources/"

swiftc -O -o "$APP/Contents/MacOS/AIBalance" Sources/main.swift

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>AI Balance</string>
  <key>CFBundleIdentifier</key><string>local.ai-balance</string>
  <key>CFBundleExecutable</key><string>AIBalance</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>AIBalanceSourceDir</key><string>__SRC__</string>
</dict></plist>
PLIST
/usr/bin/plutil -replace AIBalanceSourceDir -string "$PWD" "$APP/Contents/Info.plist"

codesign --force --sign - "$APP" >/dev/null
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p ~/Applications
  pkill -x AIBalance 2>/dev/null || true
  rm -rf ~/Applications/"AI Balance.app"
  cp -R "$APP" ~/Applications/
  open ~/Applications/"AI Balance.app"
  echo "Installed and launched ~/Applications/AI Balance.app"
fi

#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP_SUPPORT="$HOME/Library/Application Support/OpenClose/VoiceTube"
VENV="$APP_SUPPORT/.venv"
APP_PATH="/Applications/VoiceTube.app"

echo "1/4 Setting up Python virtual environment in $VENV..."
mkdir -p "$APP_SUPPORT"
if [ ! -d "$VENV" ]; then
  if command -v uv >/dev/null 2>&1; then
    uv venv "$VENV"
  else
    python3 -m venv "$VENV"
  fi
fi

if command -v uv >/dev/null 2>&1; then
  uv pip install --python "$VENV/bin/python" edge-tts yt-dlp
else
  "$VENV/bin/pip" install --upgrade edge-tts yt-dlp
fi

echo "2/4 Generating VoiceTube app icon..."
ICONSET="$(mktemp -d)/VoiceTube.iconset"
ICNS_PATH="$(mktemp -d)/AppIcon.icns"
swift "$ROOT/src/make_icon.swift" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$ICNS_PATH"
rm -rf "$(dirname "$ICONSET")"

echo "3/4 Compiling native macOS VoiceTube.app..."
rm -rf "$APP_PATH"
mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources"

swiftc -O -framework Cocoa -framework AVFoundation -framework MediaPlayer \
  "$ROOT/src/VoiceTube.swift" -o "$APP_PATH/Contents/MacOS/VoiceTube"

cp "$ROOT/src/tts_worker.py" "$APP_PATH/Contents/Resources/tts_worker.py"
chmod +x "$APP_PATH/Contents/Resources/tts_worker.py"
cp "$ROOT/src/youtube_convert.py" "$APP_PATH/Contents/Resources/youtube_convert.py"
chmod +x "$APP_PATH/Contents/Resources/youtube_convert.py"
cp "$ROOT/resources/voices.json" "$APP_PATH/Contents/Resources/voices.json"
cp "$ICNS_PATH" "$APP_PATH/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$ICNS_PATH")"

cat > "$APP_PATH/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>VoiceTube</string>
    <key>CFBundleDisplayName</key>
    <string>VoiceTube</string>
    <key>CFBundleIdentifier</key>
    <string>com.openclose.voicetube</string>
    <key>CFBundleVersion</key>
    <string>1.0</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleExecutable</key>
    <string>VoiceTube</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

echo "4/4 Signing VoiceTube.app..."
codesign --force --deep --sign - "$APP_PATH"

echo "Done! Installed to $APP_PATH"
echo "Launch with: open -a /Applications/VoiceTube.app"

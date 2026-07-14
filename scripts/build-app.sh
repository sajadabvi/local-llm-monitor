#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT/build"
APP_NAME="Local LLM Monitor"
APP="$BUILD_DIR/$APP_NAME.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
BIN="$MACOS/LocalLLMMonitor"

mkdir -p "$MACOS" "$RESOURCES"

clang \
  -fobjc-arc \
  -O2 \
  -Wall \
  -Wextra \
  -Wno-unused-parameter \
  -mmacosx-version-min=13.0 \
  -framework Cocoa \
  -framework WebKit \
  -framework Foundation \
  "$ROOT/src/main.m" \
  -o "$BIN"

cp "$ROOT/resources/index.html" "$RESOURCES/index.html"
cp "$ROOT/resources/styles.css" "$RESOURCES/styles.css"
cp "$ROOT/resources/app.js" "$RESOURCES/app.js"
cp "$ROOT/resources/demo-state.js" "$RESOURCES/demo-state.js"
cp "$ROOT/tools/ollama_monitor_proxy.py" "$RESOURCES/ollama-monitor-proxy.py"
cp "$ROOT/tools/monitorctl.py" "$RESOURCES/monitorctl"
chmod +x "$RESOURCES/ollama-monitor-proxy.py" "$RESOURCES/monitorctl"

sed "s/@VERSION@/1.0.0/g" "$ROOT/resources/Info.plist" > "$CONTENTS/Info.plist"
plutil -lint "$CONTENTS/Info.plist" >/dev/null

codesign --force --deep --sign - "$APP" >/dev/null
codesign --verify --deep --strict "$APP"

echo "$APP"

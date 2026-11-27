#!/usr/bin/env bash
set -euo pipefail

CONFIG="debug"
SKIP_BUILD=0
APP_VERSION="${APP_VERSION:-0.2.1}"
APP_BUILD="${APP_BUILD:-1}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"

while [ $# -gt 0 ]; do
    case "$1" in
        debug|release)
            CONFIG="$1"
            ;;
        --skip-build)
            SKIP_BUILD=1
            ;;
        --version)
            shift
            [ $# -gt 0 ] || { echo "Error: --version requires a value" >&2; exit 1; }
            APP_VERSION="$1"
            ;;
        --build-number)
            shift
            [ $# -gt 0 ] || { echo "Error: --build-number requires a value" >&2; exit 1; }
            APP_BUILD="$1"
            ;;
        -h|--help)
            cat <<'USAGE'
Usage: scripts/build-mac-app.sh [debug|release] [--skip-build] [--version <ver>] [--build-number <num>]

Environment variables:
  APP_VERSION         CFBundleShortVersionString (default: 0.2.1)
  APP_BUILD           CFBundleVersion (default: 1)
  CODESIGN_IDENTITY   Signing identity passed to codesign (default: - for ad-hoc)
USAGE
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 1
            ;;
    esac
    shift
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

if [ "$SKIP_BUILD" -eq 0 ]; then
    swift build -c "$CONFIG"
fi

BIN_PATH="$ROOT_DIR/.build/$CONFIG/nnStream"
if [ ! -f "$BIN_PATH" ]; then
    echo "Error: compiled binary not found at $BIN_PATH" >&2
    exit 1
fi

APP_DIR="$ROOT_DIR/dist/nnStream.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" \
         "$APP_DIR/Contents/Resources/en.lproj" \
         "$APP_DIR/Contents/Resources/zh-Hans.lproj"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/nnStream"
chmod +x "$APP_DIR/Contents/MacOS/nnStream"

if [ -f "$ROOT_DIR/client-mac/Resources/AppIcon.icns" ]; then
    cp "$ROOT_DIR/client-mac/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_DIR/Contents/Resources/en.lproj/InfoPlist.strings" <<'EOF'
"NSLocalNetworkUsageDescription" = "nnStream needs local network access to connect to your Windows host for ultra-low-latency streaming.";
EOF

cat > "$APP_DIR/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" <<'EOF'
"NSLocalNetworkUsageDescription" = "nnStream 需要访问本地局域网以连接你的 Windows 游戏主机进行低延迟串流。";
EOF

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
    </array>
    <key>CFBundleExecutable</key>
    <string>nnStream</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.nnstream.client</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>nnStream</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>GCSupportsControllerUserInteraction</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>nnStream needs local network access to connect to your Windows host for ultra-low-latency streaming.</string>
</dict>
</plist>
EOF

codesign --force --deep --sign "$CODESIGN_IDENTITY" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "Built macOS app bundle: $APP_DIR (version ${APP_VERSION}, config ${CONFIG})"

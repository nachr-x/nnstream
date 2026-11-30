#!/usr/bin/env bash
set -euo pipefail

APP_VERSION="${APP_VERSION:-0.2.3}"
APP_BUILD="${APP_BUILD:-1}"
SKIP_BUILD=0
NO_FINDER_LAYOUT=0
OUTPUT_DIR=""

while [ $# -gt 0 ]; do
    case "$1" in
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
        --skip-build)
            SKIP_BUILD=1
            ;;
        --no-finder-layout)
            NO_FINDER_LAYOUT=1
            ;;
        --output-dir)
            shift
            [ $# -gt 0 ] || { echo "Error: --output-dir requires a value" >&2; exit 1; }
            OUTPUT_DIR="$1"
            ;;
        -h|--help)
            cat <<'USAGE'
Usage: packaging/macos/build-mac-dmg.sh [options]

Options:
  --version <ver>       Version string for Info.plist and DMG filename (default: 0.2.3)
  --build-number <num>  CFBundleVersion (default: 1)
  --skip-build          Reuse existing dist/nnStream.app without rebuilding Swift targets
  --no-finder-layout    Skip Finder AppleScript window layout styling
  --output-dir <dir>    Directory for output .dmg (default: <repo>/dist)

Environment variables:
  CODESIGN_IDENTITY     Signing identity for scripts/build-mac-app.sh (default: -)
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

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT_DIR"

if [ -z "$OUTPUT_DIR" ]; then
    OUTPUT_DIR="$ROOT_DIR/dist"
fi
mkdir -p "$OUTPUT_DIR"

APP_PATH="$ROOT_DIR/dist/nnStream.app"
BG_TIFF="$ROOT_DIR/packaging/macos/dmg-background.tiff"
VOL_ICON="$ROOT_DIR/client-mac/Resources/AppIcon.icns"
ARCH="$(uname -m)"
VOL_NAME="nnStream"
OUT_DMG="$OUTPUT_DIR/nnStream-${APP_VERSION}-${ARCH}.dmg"

if [ "$SKIP_BUILD" -eq 0 ]; then
    "$ROOT_DIR/scripts/build-mac-app.sh" release --version "$APP_VERSION" --build-number "$APP_BUILD"
elif [ ! -d "$APP_PATH" ]; then
    echo "Error: --skip-build specified, but $APP_PATH does not exist" >&2
    exit 1
fi

codesign --verify --deep --strict "$APP_PATH"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/nnstream-dmg.XXXXXX")"
STAGE_DIR="$TMP_DIR/stage"
RW_DMG="$TMP_DIR/nnStream-rw.dmg"
MOUNT_DEV=""
MOUNT_DIR=""

detach_volume() {
    local target="$1"
    [ -n "$target" ] || return 0
    for _ in 1 2 3 4 5; do
        if hdiutil detach "$target" -quiet 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    hdiutil detach "$target" -force -quiet 2>/dev/null || true
}

cleanup() {
    if [ -n "$MOUNT_DEV" ]; then
        detach_volume "$MOUNT_DEV"
        MOUNT_DEV=""
    elif [ -n "$MOUNT_DIR" ] && [ -d "$MOUNT_DIR" ]; then
        detach_volume "$MOUNT_DIR"
        MOUNT_DIR=""
    fi
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

mkdir -p "$STAGE_DIR"
ditto "$APP_PATH" "$STAGE_DIR/nnStream.app"
ln -s /Applications "$STAGE_DIR/Applications"

if [ -f "$BG_TIFF" ]; then
    mkdir -p "$STAGE_DIR/.background"
    cp "$BG_TIFF" "$STAGE_DIR/.background/dmg-background.tiff"
fi

if [ -f "$VOL_ICON" ]; then
    cp "$VOL_ICON" "$STAGE_DIR/.VolumeIcon.icns"
fi

STAGE_MB="$(du -sm "$STAGE_DIR" | awk '{print $1}')"
DMG_SIZE_MB=$((STAGE_MB + 32))
if [ "$DMG_SIZE_MB" -lt 48 ]; then
    DMG_SIZE_MB=48
fi

echo "Creating writable DMG (${DMG_SIZE_MB} MB)..."
hdiutil create \
    -srcfolder "$STAGE_DIR" \
    -volname "$VOL_NAME" \
    -fs HFS+ \
    -fsargs "-c c=64,a=16,e=16" \
    -format UDRW \
    -size "${DMG_SIZE_MB}m" \
    "$RW_DMG" >/dev/null

ATTACH_PLIST="$TMP_DIR/attach.plist"
hdiutil attach -readwrite -noverify -noautoopen -plist "$RW_DMG" > "$ATTACH_PLIST"

read -r MOUNT_DEV MOUNT_DIR < <(python3 - "$ATTACH_PLIST" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    data = plistlib.load(f)
dev = ""
mnt = ""
for ent in data.get("system-entities", []):
    if ent.get("mount-point"):
        dev = ent.get("dev-entry", "")
        mnt = ent.get("mount-point", "")
        break
print(f"{dev}\t{mnt}")
PY
)

if [ -z "$MOUNT_DIR" ] || [ ! -d "$MOUNT_DIR" ]; then
    echo "Error: failed to determine mounted DMG volume path" >&2
    exit 1
fi
MOUNT_VOL_NAME="$(basename "$MOUNT_DIR")"

if [ -f "$MOUNT_DIR/.VolumeIcon.icns" ] && command -v SetFile >/dev/null 2>&1; then
    SetFile -a C "$MOUNT_DIR" || true
    SetFile -a V "$MOUNT_DIR/.VolumeIcon.icns" || true
fi
if [ -d "$MOUNT_DIR/.background" ] && command -v SetFile >/dev/null 2>&1; then
    SetFile -a V "$MOUNT_DIR/.background" || true
fi

if [ "$NO_FINDER_LAYOUT" -eq 0 ]; then
    echo "Generating Finder .DS_Store layout on volume \"$MOUNT_VOL_NAME\"..."
    BG_ARG=()
    if [ -f "$MOUNT_DIR/.background/dmg-background.tiff" ]; then
        BG_ARG=(--background ".background/dmg-background.tiff")
    fi
    python3 "$ROOT_DIR/packaging/macos/make_ds_store.py" \
        --volume "$MOUNT_DIR" \
        --volume-name "$VOL_NAME" \
        "${BG_ARG[@]}" \
        --window-x 260 --window-y 420 \
        --window-width 660 --window-height 428 \
        --icon-size 128 --text-size 13 \
        --item "nnStream.app:180,194" \
        --item "Applications:480,194"
fi

chmod -Rf go-w "$MOUNT_DIR" 2>/dev/null || true
rm -rf "$MOUNT_DIR/.fseventsd" 2>/dev/null || true
sync
sleep 2

detach_volume "$MOUNT_DEV"
MOUNT_DEV=""
MOUNT_DIR=""

rm -f "$OUT_DMG"
echo "Compressing read-only DMG -> $OUT_DMG ..."
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$OUT_DMG" >/dev/null

echo "Verifying DMG integrity..."
hdiutil verify "$OUT_DMG" >/dev/null

SIZE_STR="$(du -h "$OUT_DMG" | awk '{print $1}')"
SHA256="$(shasum -a 256 "$OUT_DMG" | awk '{print $1}')"
echo "SUCCESS: Built $OUT_DMG ($SIZE_STR)"
echo "SHA-256: $SHA256"

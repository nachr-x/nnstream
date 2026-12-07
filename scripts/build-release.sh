#!/usr/bin/env bash
set -euo pipefail

APP_VERSION="${APP_VERSION:-0.2.4}"
APP_BUILD="${APP_BUILD:-1}"
WIN_HOST="${WIN_HOST:-win}"
BUILD_MAC=1
BUILD_WIN=1
SKIP_MAC_BUILD=0
NO_FINDER_LAYOUT=0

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
        --mac-only)
            BUILD_MAC=1
            BUILD_WIN=0
            ;;
        --win-only)
            BUILD_MAC=0
            BUILD_WIN=1
            ;;
        --win-host)
            shift
            [ $# -gt 0 ] || { echo "Error: --win-host requires a value" >&2; exit 1; }
            WIN_HOST="$1"
            ;;
        --skip-mac-build)
            SKIP_MAC_BUILD=1
            ;;
        --no-finder-layout)
            NO_FINDER_LAYOUT=1
            ;;
        -h|--help)
            cat <<'USAGE'
Usage: scripts/build-release.sh [options]

Builds versioned release installers into dist/ and generates dist/SHA256SUMS.txt.

Options:
  --version <ver>       Release version (default: 0.2.4)
  --build-number <num>  macOS CFBundleVersion (default: 1)
  --mac-only            Build only macOS .dmg locally
  --win-only            Sync & build only Windows .exe installer via SSH
  --win-host <host>     SSH host alias for Windows build machine (default: win)
  --skip-mac-build      Pass --skip-build to packaging/macos/build-mac-dmg.sh
  --no-finder-layout    Pass --no-finder-layout to packaging/macos/build-mac-dmg.sh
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

DIST_DIR="$ROOT_DIR/dist"
mkdir -p "$DIST_DIR"
ARCH="$(uname -m)"

ARTIFACTS=()

if [ "$BUILD_MAC" -eq 1 ]; then
    MAC_ARGS=(--version "$APP_VERSION" --build-number "$APP_BUILD" --output-dir "$DIST_DIR")
    [ "$SKIP_MAC_BUILD" -eq 1 ] && MAC_ARGS+=(--skip-build)
    [ "$NO_FINDER_LAYOUT" -eq 1 ] && MAC_ARGS+=(--no-finder-layout)
    "$ROOT_DIR/packaging/macos/build-mac-dmg.sh" "${MAC_ARGS[@]}"
    ARTIFACTS+=("nnStream-${APP_VERSION}-${ARCH}.dmg")
fi

if [ "$BUILD_WIN" -eq 1 ]; then
    echo "Syncing host sources to ${WIN_HOST}:C:\\nnStream ..."
    WIN_HOST="$WIN_HOST" "$ROOT_DIR/scripts/sync-win.sh"

    echo "Building Windows host binary and Inno Setup installer on ${WIN_HOST} ..."
    PS_B64="$(python3 - "$APP_VERSION" <<'PY'
import base64, sys
ver = sys.argv[1]
script = f"""
$ErrorActionPreference = 'Stop'
$vswhere = "${{env:ProgramFiles(x86)}}\\Microsoft Visual Studio\\Installer\\vswhere.exe"
$vsPath = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vsPath) {{ throw 'Visual Studio C++ tools not found' }}
$vcvars = Join-Path $vsPath 'VC\\Auxiliary\\Build\\vcvars64.bat'
cmd.exe /c "`"$vcvars`" && cmake -S C:\\nnStream\\host-win -B C:\\nnStream\\host-win\\build -G Ninja -DCMAKE_BUILD_TYPE=Release -DNN_APP_VERSION={ver} && cmake --build C:\\nnStream\\host-win\\build"
if ($LASTEXITCODE -ne 0) {{ exit $LASTEXITCODE }}
& 'C:\\nnStream\\packaging\\windows\\build-win-installer.ps1' -AppVersion '{ver}'
"""
print(base64.b64encode(script.encode('utf-16-le')).decode('ascii'))
PY
)"
    ssh "$WIN_HOST" "powershell -NoProfile -EncodedCommand $PS_B64"

    WIN_EXE="nnStream-Host-Setup-${APP_VERSION}-x64.exe"
    scp "${WIN_HOST}:C:/nnStream/dist/${WIN_EXE}" "$DIST_DIR/${WIN_EXE}"
    ARTIFACTS+=("$WIN_EXE")
fi

if [ "${#ARTIFACTS[@]}" -gt 0 ]; then
    SUMS_FILE="$DIST_DIR/SHA256SUMS.txt"
    (
        cd "$DIST_DIR"
        shasum -a 256 "${ARTIFACTS[@]}" > "$SUMS_FILE"
    )
    echo ""
    echo "Release artifacts ready in $DIST_DIR:"
    cat "$SUMS_FILE"
fi

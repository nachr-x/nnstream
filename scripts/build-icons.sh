#!/usr/bin/env bash
set -euo pipefail

# Regenerate macOS AppIcon.icns and Windows multi-resolution 32-bit RGBA nnstream.ico
# from the 1024x1024 transparent master PNGs in assets/icon/.
#
# Usage:
#   ./scripts/build-icons.sh
#   ./scripts/build-icons.sh [mac_1024.png] [win_1024.png]

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MAC_SRC="${1:-$ROOT_DIR/assets/icon/nnstream-icon-mac-1024.png}"
WIN_SRC="${2:-$ROOT_DIR/assets/icon/nnstream-icon-win-1024.png}"

MAC_OUT="$ROOT_DIR/client-mac/Resources/AppIcon.icns"
WIN_OUT="$ROOT_DIR/host-win/res/nnstream.ico"

for tool in magick iconutil python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Error: required tool '$tool' not found in PATH." >&2
        exit 1
    fi
done

for src in "$MAC_SRC" "$WIN_SRC"; do
    if [ ! -f "$src" ]; then
        echo "Error: source icon not found: $src" >&2
        exit 1
    fi
done

mkdir -p "$(dirname "$MAC_OUT")" "$(dirname "$WIN_OUT")"

# 1. Build macOS AppIcon.icns (all 10 Apple HIG @1x/@2x resolutions)
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

ICONSET="$TMP_DIR/AppIcon.iconset"
mkdir -p "$ICONSET"

for spec in \
    "16:icon_16x16.png" \
    "32:icon_16x16@2x.png" \
    "32:icon_32x32.png" \
    "64:icon_32x32@2x.png" \
    "128:icon_128x128.png" \
    "256:icon_128x128@2x.png" \
    "256:icon_256x256.png" \
    "512:icon_256x256@2x.png" \
    "512:icon_512x512.png" \
    "1024:icon_512x512@2x.png"; do
    sz="${spec%%:*}"
    fn="${spec##*:}"
    if [ "$sz" = "1024" ]; then
        cp "$MAC_SRC" "$ICONSET/$fn"
    else
        magick "$MAC_SRC" -filter Lanczos -resize "${sz}x${sz}" -unsharp 0x0.5+0.4+0 "PNG32:$ICONSET/$fn"
    fi
done

iconutil -c icns "$ICONSET" -o "$MAC_OUT"

# 2. Build Windows multi-resolution 32-bit RGBA nnstream.ico
#    (16..128px as uncompressed 32-bit BGRA DIB for universal Win32/LoadImageW alpha fidelity,
#     256px as 32-bit PNG for compact modern Explorer & Inno Setup support)
python3 - "$WIN_SRC" "$WIN_OUT" "$TMP_DIR" <<'PYEOF'
import struct
import subprocess
import sys
from pathlib import Path

src = Path(sys.argv[1])
out_ico = Path(sys.argv[2])
tmp_dir = Path(sys.argv[3])
sizes = [16, 24, 32, 48, 64, 128, 256]

entries = []
for sz in sizes:
    png_path = tmp_dir / f"win_{sz}.png"
    subprocess.run(
        [
            "magick",
            str(src),
            "-filter", "Lanczos",
            "-resize", f"{sz}x{sz}",
            "-unsharp", "0x0.5+0.45+0",
            f"PNG32:{png_path}",
        ],
        check=True,
    )
    if sz == 256:
        data = png_path.read_bytes()
    else:
        raw = subprocess.check_output(
            ["magick", str(png_path), "-flip", "-depth", "8", "bgra:-"]
        )
        assert len(raw) == sz * sz * 4
        mask_row_bytes = ((sz + 31) // 32) * 4
        and_mask = bytes(mask_row_bytes * sz)
        bih = struct.pack(
            "<IiiHHIIiiII",
            40,
            sz,
            sz * 2,
            1,
            32,
            0,
            len(raw) + len(and_mask),
            0, 0, 0, 0,
        )
        data = bih + raw + and_mask
    entries.append((sz, data))

header = struct.pack("<HHH", 0, 1, len(entries))
offset = 6 + 16 * len(entries)
dir_bytes = bytearray()
blob = bytearray()
for sz, data in entries:
    w_byte = 0 if sz == 256 else sz
    h_byte = 0 if sz == 256 else sz
    dir_bytes += struct.pack("<BBBBHHII", w_byte, h_byte, 0, 0, 1, 32, len(data), offset)
    blob += data
    offset += len(data)

out_ico.write_bytes(header + dir_bytes + blob)
PYEOF

echo "Generated macOS icon:   $MAC_OUT"
echo "Generated Windows icon: $WIN_OUT"
file "$MAC_OUT" "$WIN_OUT"

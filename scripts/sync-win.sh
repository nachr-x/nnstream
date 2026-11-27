#!/usr/bin/env bash
set -euo pipefail

WIN_HOST="${WIN_HOST:-win}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

ssh "$WIN_HOST" "powershell -NoProfile -Command \"New-Item -ItemType Directory -Force -Path C:\nnStream | Out-Null\""

COPYFILE_DISABLE=1 tar -czf - \
    --exclude='*.git*' \
    --exclude='host-win/build' \
    shared \
    host-win \
    packaging \
    third_party/AMF/amf/public/include \
    third_party/oneVPL/api \
    third_party/nv-codec-headers/include \
    third_party/ViGEmClient \
| ssh "$WIN_HOST" "tar -xzf - -C C:/nnStream"

echo "Synced nnStream host sources to ${WIN_HOST}:C:\\nnStream"

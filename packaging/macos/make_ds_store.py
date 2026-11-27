#!/usr/bin/env python3
"""Generate a macOS Finder .DS_Store for a mounted DMG volume (zero external deps).

Creates a valid Buddy-Allocator B-tree .DS_Store configuring:
  - Icon view without toolbar, sidebar, path bar, or status bar
  - Exact window bounds and icon grid positions
  - Retina background image via a standard macOS Alias v2 record
"""

from __future__ import annotations

import argparse
import os
import plistlib
import struct
import sys
from pathlib import Path

MAC_EPOCH_OFFSET = 2082844800  # seconds between 1904-01-01 and 1970-01-01


def _to_mac_timestamp(unix_ts: float) -> int:
    val = int(unix_ts) + MAC_EPOCH_OFFSET
    return max(0, min(0xFFFFFFFF, val))


def _pascal_padded(text: str, total_size: int) -> bytes:
    raw = text.encode("mac_roman", errors="replace")[: total_size - 1]
    return bytes([len(raw)]) + raw + b"\x00" * (total_size - 1 - len(raw))


def _alias_tag(tag: int, payload: bytes) -> bytes:
    pad = b"\x00" if (len(payload) % 2 == 1) else b""
    return struct.pack(">hH", tag, len(payload)) + payload + pad


def build_alias_v2(volume_root: Path, target_file: Path, volume_name: str | None = None) -> bytes:
    """Build a macOS Alias v2 record pointing to target_file inside volume_root."""
    vol_root = volume_root.resolve()
    target = target_file.resolve()
    rel = target.relative_to(vol_root)
    rel_parts = rel.parts
    if not rel_parts:
        raise ValueError("target_file must be inside volume_root")

    vol_name = volume_name or vol_root.name
    file_name = rel_parts[-1]
    parent_dir = target.parent
    parent_name = parent_dir.name if parent_dir != vol_root else vol_name

    vol_st = os.stat(vol_root)
    parent_st = os.stat(parent_dir)
    file_st = os.stat(target)

    vol_birthtime = getattr(vol_st, "st_birthtime", vol_st.st_mtime)
    file_birthtime = getattr(file_st, "st_birthtime", file_st.st_mtime)

    # Collect ancestor folder CNIDs from parent_dir up to (excluding) vol_root.
    cnid_path: list[int] = []
    cur = parent_dir
    while cur != vol_root and cur != cur.parent:
        cnid_path.append(os.stat(cur).st_ino & 0xFFFFFFFF)
        cur = cur.parent

    carbon_path = ":".join([vol_name, *rel_parts])
    posix_rel = "/" + "/".join(rel_parts)
    posix_vol = f"/Volumes/{vol_name}"

    extras = bytearray()
    extras += _alias_tag(0, parent_name.encode("utf-8"))
    if cnid_path:
        extras += _alias_tag(1, struct.pack(f">{len(cnid_path)}I", *cnid_path))
    extras += _alias_tag(2, carbon_path.encode("mac_roman", errors="replace"))
    fn_utf16 = file_name.encode("utf-16-be")
    extras += _alias_tag(14, struct.pack(">H", len(file_name)) + fn_utf16)
    vn_utf16 = vol_name.encode("utf-16-be")
    extras += _alias_tag(15, struct.pack(">H", len(vol_name)) + vn_utf16)
    extras += _alias_tag(18, posix_rel.encode("utf-8"))
    extras += _alias_tag(19, posix_vol.encode("utf-8"))
    extras += struct.pack(">hH", -1, 0)  # End marker

    header_len = 150
    total_len = header_len + len(extras)

    header = struct.pack(
        ">4sHHH28sI2sHI64sII4s4shhIH10s",
        b"\x00\x00\x00\x00",                # user type / appinfo
        total_len,                          # record size
        2,                                  # alias version 2
        0,                                  # kind: 0 = file
        _pascal_padded(vol_name, 28),       # volume name
        _to_mac_timestamp(vol_birthtime),   # volume creation date
        b"H+",                              # HFS+ signature
        5,                                  # disk type (other/ejectable)
        parent_st.st_ino & 0xFFFFFFFF,      # parent directory CNID
        _pascal_padded(file_name, 64),      # file name
        file_st.st_ino & 0xFFFFFFFF,        # file CNID
        _to_mac_timestamp(file_birthtime),  # file creation date
        b"\x00\x00\x00\x00",                # file type
        b"\x00\x00\x00\x00",                # file creator
        -1,                                 # nlvl_from
        -1,                                 # nlvl_to
        0x00000D02,                         # volume attributes
        0,                                  # volume filesystem ID
        b"\x00" * 10,                       # reserved
    )
    assert len(header) == header_len
    return header + bytes(extras)


def _encode_record(filename: str, code: bytes, dtype: bytes, payload: bytes) -> bytes:
    u16 = filename.encode("utf-16-be")
    out = bytearray()
    out += struct.pack(">I", len(u16) // 2)
    out += u16
    out += code
    out += dtype
    if dtype == b"blob":
        out += struct.pack(">I", len(payload))
        out += payload
    elif dtype in (b"type", b"long"):
        assert len(payload) == 4
        out += payload
    else:
        raise ValueError(f"Unsupported DS_Store record type: {dtype!r}")
    return bytes(out)


def write_ds_store(ds_store_path: Path, records: list[tuple[str, bytes, bytes, bytes]]) -> None:
    """Write a single-leaf B-tree .DS_Store using the Buddy Allocator format."""
    # Records must be sorted by (filename case-insensitive, structure code).
    sorted_records = sorted(records, key=lambda r: (r[0].lower(), r[1]))

    # Build B-tree leaf node (Block 2, 4096 bytes at buddy offset 0x2000).
    leaf = bytearray()
    leaf += struct.pack(">II", 0, len(sorted_records))  # P=0 (leaf), count
    for fname, code, dtype, payload in sorted_records:
        leaf += _encode_record(fname, code, dtype, payload)
    if len(leaf) > 0x1000:
        raise RuntimeError(f"B-tree leaf overflow ({len(leaf)} > 4096 bytes)")
    leaf += b"\x00" * (0x1000 - len(leaf))

    # Build DSDB header block (Block 1, 32 bytes at buddy offset 0x0040).
    dsdb = struct.pack(
        ">IIIII",
        2,                    # root B-tree node block ID
        0,                    # tree height (0 = root is a leaf)
        len(sorted_records),  # total record count
        1,                    # number of B-tree nodes
        0x1000,               # page size (4096)
    )
    dsdb += b"\x00" * (0x20 - len(dsdb))

    # Build Buddy Allocator root block (Block 0, 2048 bytes at buddy offset 0x1000).
    # Partition of [0x0000, 0x4000) into naturally aligned power-of-two blocks:
    #   0x0000 (2^5)  : allocator header (reserved)
    #   0x0020 (2^5)  : free
    #   0x0040 (2^5)  : Block 1 (DSDB)        -> addr 0x0045
    #   0x0060 (2^5)  : free
    #   0x0080 (2^7)  : free
    #   0x0100 (2^8)  : free
    #   0x0200 (2^9)  : free
    #   0x0400 (2^10) : free
    #   0x0800 (2^11) : free
    #   0x1000 (2^11) : Block 0 (root)        -> addr 0x100B
    #   0x1800 (2^11) : free
    #   0x2000 (2^12) : Block 2 (B-tree leaf) -> addr 0x200C
    #   0x3000 (2^12) : free
    root = bytearray()
    root += struct.pack(">II", 3, 0)  # num_blocks=3, unknown=0
    block_addrs = [0x1000 | 11, 0x0040 | 5, 0x2000 | 12]
    block_addrs += [0] * (256 - len(block_addrs))
    root += struct.pack(">256I", *block_addrs)

    # Table of contents: 1 entry ("DSDB" -> block 1)
    root += struct.pack(">IB", 1, 4) + b"DSDB" + struct.pack(">I", 1)

    # 32 free lists (2^0 .. 2^31)
    free_map: dict[int, list[int]] = {
        5: [0x0020, 0x0060],
        7: [0x0080],
        8: [0x0100],
        9: [0x0200],
        10: [0x0400],
        11: [0x0800, 0x1800],
        12: [0x3000],
    }
    for exp in range(32):
        offsets = free_map.get(exp, [])
        root += struct.pack(">I", len(offsets))
        if offsets:
            root += struct.pack(f">{len(offsets)}I", *offsets)

    assert len(root) <= 0x0800
    root += b"\x00" * (0x0800 - len(root))

    # Assemble complete file: 4-byte leading alignment + 0x4000-byte buddy space.
    buf = bytearray(4 + 0x4000)
    struct.pack_into(
        ">I4sIII16s",
        buf,
        0,
        1,          # alignment / version
        b"Bud1",    # magic
        0x1000,     # root offset (relative to byte 4)
        0x0800,     # root size
        0x1000,     # root offset copy
        b"\x00" * 16,
    )
    buf[4 + 0x0040 : 4 + 0x0060] = dsdb
    buf[4 + 0x1000 : 4 + 0x1800] = root
    buf[4 + 0x2000 : 4 + 0x3000] = leaf

    ds_store_path.write_bytes(bytes(buf))


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate Finder .DS_Store for nnStream DMG")
    parser.add_argument("--volume", required=True, help="Mounted DMG volume path")
    parser.add_argument("--volume-name", default="", help="Logical DMG volume name (defaults to basename of --volume)")
    parser.add_argument("--background", default="", help="Relative path to background image inside volume")
    parser.add_argument("--window-x", type=int, default=260)
    parser.add_argument("--window-y", type=int, default=420)
    parser.add_argument("--window-width", type=int, default=660)
    parser.add_argument("--window-height", type=int, default=428)
    parser.add_argument("--icon-size", type=float, default=128.0)
    parser.add_argument("--text-size", type=float, default=13.0)
    parser.add_argument("--item", action="append", default=[], help="Icon position as Name:x,y")
    args = parser.parse_args()

    vol = Path(args.volume).resolve()
    if not vol.is_dir():
        print(f"Error: volume directory not found: {vol}", file=sys.stderr)
        return 1

    bwsp_dict = {
        "ContainerShowSidebar": False,
        "ShowPathbar": False,
        "ShowSidebar": False,
        "ShowStatusBar": False,
        "ShowTabView": False,
        "ShowToolbar": False,
        "SidebarWidth": 0,
        "WindowBounds": f"{{{{{args.window_x}, {args.window_y}}}, {{{args.window_width}, {args.window_height}}}}}",
    }

    icvp_dict: dict[str, object] = {
        "arrangeBy": "none",
        "backgroundColorBlue": 0.13,
        "backgroundColorGreen": 0.08,
        "backgroundColorRed": 0.07,
        "backgroundType": 1,  # 1 = solid color, 2 = picture
        "gridOffsetX": 0.0,
        "gridOffsetY": 0.0,
        "gridSpacing": 100.0,
        "iconSize": float(args.icon_size),
        "labelOnBottom": True,
        "showIconPreview": True,
        "showItemInfo": False,
        "textSize": float(args.text_size),
        "viewOptionsVersion": 1,
    }

    if args.background:
        bg_path = vol / args.background
        if bg_path.is_file():
            icvp_dict["backgroundType"] = 2
            icvp_dict["backgroundImageAlias"] = build_alias_v2(vol, bg_path, args.volume_name or None)
        else:
            print(f"Warning: background file not found at {bg_path}, falling back to solid color", file=sys.stderr)

    records: list[tuple[str, bytes, bytes, bytes]] = [
        (".", b"vstl", b"type", b"icnv"),
        (".", b"bwsp", b"blob", plistlib.dumps(bwsp_dict, fmt=plistlib.FMT_BINARY)),
        (".", b"icvp", b"blob", plistlib.dumps(icvp_dict, fmt=plistlib.FMT_BINARY)),
    ]

    for spec in args.item:
        name, coords = spec.rsplit(":", 1)
        xs, ys = coords.split(",", 1)
        x, y = int(xs), int(ys)
        # Iloc is 16 bytes: x (u32 BE), y (u32 BE), 6 bytes 0xFF, 2 bytes 0x00
        iloc = struct.pack(">II6s2s", x, y, b"\xff" * 6, b"\x00\x00")
        records.append((name, b"Iloc", b"blob", iloc))

    ds_store_path = vol / ".DS_Store"
    write_ds_store(ds_store_path, records)
    print(f"Wrote Finder layout to {ds_store_path} ({len(records)} records)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

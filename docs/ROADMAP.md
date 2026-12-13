> **English** | [简体中文](zh-CN/ROADMAP.md)

# nnStream Roadmap

This document outlines what `nnStream` already supports today, what is planned next, and ideas under long-term exploration.

---

## ✅ Implemented (v0.2.0 – v0.3.0)

- **High-Res & HDR / SDR**: Up to 5K, 30–144 Hz, 20–300 Mbps, with one-click switching between 10-bit HDR and standard SDR mode
- **All-Vendor Hardware Encoding**: AMD (AMF), Intel (Arc / iGPU QSV), and NVIDIA (NVENC)
- **Low-Latency Peripherals**: Zero-latency local hardware cursor, automatic FPS raw relative mouse lock (verified via `GetCursorInfo`), full PC keyboard & numpad mapping with symmetric `⌘` / `⌃` swap, and Xbox / PlayStation controller passthrough with rumble
- **Headless & Virtual Display (Win10 / Win11)**: Auto-selected WHQL-signed exclusive virtual primary display (Win10 `v0.15.10` / Win11 `v0.18.2`) with dynamic custom resolution registration (`SETMODES`), instant display restore on disconnect with opt-in 5-min warm standby, multi-monitor primary capture & cursor mapping, and Windows system service (lock screen & UAC support, plus post-reboot display topology recovery)
- **Virtual Audio Routing & macOS Audio Hot-Swap**: Optional Windows host speaker mute via virtual audio routing with crash-safe auto-restore and headless fallback, dynamic default playback endpoint tracking, live macOS CoreAudio output hot-swap (e.g. AirPods / speakers), and adaptive Bluetooth/wired jitter buffering
- **Network Resilience & Telemetry**: LAN Auto-MTU & RS-FEC, WAN/VPN adaptive jitter buffering & smooth UDP pacing, frame-budgeted high-bitrate LAN pacing & IDR self-healing, dead-link session reclamation, host CPU/GPU/DXGI/MMCSS priority boosting, and a pinnable stats overlay with 2-second rolling loss / FEC / drop metrics
- **Multi-Device Profiles, Online Presence, WOL & Remote Power**: Saved multi-host sidebar with independent per-device stream settings, real-time foreground online status indicators (multi-Mac isolated UDP `Ping/Pong`), multi-NIC Wake-on-LAN with automatic ARP MAC learning and per-device wake tracking, and remote **Restart** / **Shut Down** controls
- **Bidirectional Clipboard Sync & Full-Screen Workflow**: Real-time plain-text clipboard sync between macOS and Windows, `⌃⌘F` full-screen toggle, global Auto Full Screen on Connect option, and unified global client toggles under the top **Stream** menu

---

## 🔭 Exploring

- **Multi-Mac Co-op Streaming**: Multiple Macs connecting to the same Windows host simultaneously (shared screen + independent 1P / 2P gamepads, Parsec-style local multiplayer)
- **Microphone Passthrough**: Forward the macOS microphone back to Windows for in-game voice chat
- **Port Conflict Hints & Custom Ports**: Clear tray diagnostics when ports `48990` / `48991` are occupied, plus configurable host listening ports

---

> Priorities may shift based on community feedback and maintainer availability. Feel free to share your use cases and suggestions in GitHub Issues.

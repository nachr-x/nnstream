> **English** | [简体中文](zh-CN/ROADMAP.md)

# nnStream Roadmap

This document outlines what `nnStream` already supports today, what is planned next, and ideas under long-term exploration.

---

## ✅ Implemented (v0.2.0)

- **High-Res & HDR / SDR**: Up to 5K/4K, 30–144 Hz, 20–300 Mbps, with one-click switching between 10-bit HDR and standard SDR mode
- **All-Vendor Hardware Encoding**: AMD (AMF), Intel (Arc / iGPU QSV), and NVIDIA (NVENC)
- **Low-Latency Peripherals**: Zero-latency local hardware cursor, automatic FPS raw relative mouse lock, and Xbox / PlayStation controller passthrough with rumble
- **Headless & Virtual Display**: WHQL-signed exclusive virtual primary display (5-min warm standby + auto-restore) and Windows system service (lock screen & UAC support)

---

## 📋 Planned

- **Bidirectional Clipboard Sync**: Seamless text clipboard synchronization between macOS and Windows
- **Port Conflict Hints & Custom Ports**: Clear tray diagnostics when ports `48990` / `48991` are occupied, plus configurable host listening ports

---

## 🔭 Exploring

- **LAN Host Auto-Discovery & Multi-Host Switcher**: Automatic host discovery on the local network (mDNS / Bonjour) and quick switching between saved Windows PCs
- **Multi-Mac Co-op Streaming**: Multiple Macs connecting to the same Windows host simultaneously (shared screen + independent 1P / 2P gamepads, Parsec-style local multiplayer)
- **Microphone Passthrough**: Forward the macOS microphone back to Windows for in-game voice chat

---

> Priorities may shift based on community feedback and maintainer availability. Feel free to share your use cases and suggestions in GitHub Issues.

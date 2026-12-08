<div align="center">

<img src="assets/icon/nnstream-icon-mac-1024.png" width="128" height="128" alt="nnStream Icon" />

# nnStream

**Ultra-Low-Latency Windows → macOS LAN Game & Desktop Streaming**  
5K / 4K 144Hz · 10-bit HDR · Native-Feel Input · Zero-Config Virtual Display

<p>
  <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-0EA5E9?style=flat-square&logo=apple&logoColor=white" alt="macOS 14+ Apple Silicon" />
  <img src="https://img.shields.io/badge/Windows-10%20%2F%2011%20x64-3B82F6?style=flat-square" alt="Windows 10/11 x64" />
  <img src="https://img.shields.io/badge/Encoders-AMD%20%7C%20Intel%20%7C%20NVIDIA-8B5CF6?style=flat-square" alt="AMD / Intel / NVIDIA" />
  <a href="https://github.com/nachr-x/nnstream/releases/latest"><img src="https://img.shields.io/badge/Release-v0.2.4-D946EF?style=flat-square" alt="Release v0.2.4" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0-10B981?style=flat-square" alt="License GPL-3.0" /></a>
</p>

<p>
  <strong>English</strong> · <a href="README_CN.md">简体中文</a>
  &nbsp;&nbsp;|&nbsp;&nbsp;
  <a href="#-quick-start">Quick Start</a> ·
  <a href="docs/USER_GUIDE.md">User Guide</a> ·
  <a href="docs/ROADMAP.md">Roadmap</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

<br />

<img src="assets/screenshots/macos-home-en.png" width="860" alt="nnStream macOS Client" />

</div>

---

## ✨ Why nnStream

- **Sharp Picture & Silky Frame Rates**: Up to **1080p–5K**, **30–144 Hz**, **20–300 Mbps**, and **10-bit HDR** with accurate colors; toggle HDR off anytime for standard SDR displays.
- **Native-Feel Mouse, Keyboard, Gamepads & Clipboard**:
  - **Dual-Mode Mouse**: Uses the native macOS hardware cursor on the desktop for crisp, smooth tracking; automatically locks the pointer and bypasses macOS acceleration in FPS/3D games for native Windows mouse feel (`⌥⌘G` to toggle manually).
  - **Full Keyboard Support**: Complete PC key mapping with optional symmetric `⌘` / `⌃` swap for macOS-friendly shortcuts.
  - **Plug-and-Play Controllers**: Xbox / PS5 / PS4 controllers pass through as a native virtual Xbox 360 gamepad on Windows with rumble feedback.
  - **Bidirectional Clipboard**: Real-time plain-text clipboard sync between macOS and Windows.
- **Built for Headless PCs & Everyday Use**:
  - **Exclusive Virtual Display**: Bundled WHQL-signed virtual display driver activates as the primary display on connect, migrates windows and the taskbar, and restores your physical monitor immediately on disconnect (or can be configured to keep the virtual display for 5 minutes for quick reconnects).
  - **Virtual Audio Output**: Streams audio through a virtual audio device, muting host speakers while connected and restoring them on disconnect — works even without a physical sound card.
  - **Boot Service + Lock / UAC Support**: Runs as a Windows system service, working cleanly through the lock screen and UAC prompts.
- **Zero Web Dashboard Hassle**:
  - Install and run on Windows with no web dashboard to configure; resolution, refresh rate, bitrate, HDR, and input settings are saved per device in the Mac client.
  - Supports multi-device management, live online presence, one-click LAN Wake-on-LAN, and remote restart / shut down.

<p align="center">
  <img src="assets/screenshots/stream-gameplay-en.jpg" width="860" alt="nnStream 4K 120Hz 10-bit HDR Gameplay Streaming" />
  <br />
  <sub>4K 120Hz · 10-bit HDR LAN streaming — 9.8 ms end-to-end latency, 152.7 Mbps, 0% packet loss (RX 7900 XT AMF)</sub>
</p>

---

## 💻 Requirements

- **Windows Host**: Windows 10 / 11 x64 (with NVIDIA NVENC, AMD AMF, or Intel QSV hardware encoding)
- **macOS Client**: macOS 14+, Apple Silicon (M1 / M2 / M3 / M4)

---

## 🚀 Quick Start

1. **Install Windows Host**: Download `nnStream-Host-Setup-<version>-x64.exe` from [Releases](https://github.com/nachr-x/nnstream/releases/latest) and run as Administrator (sets up firewall rules, boot service, and virtual display / controller drivers). Right-click the system tray icon to copy your LAN IP.
2. **Install macOS Client**: Download `nnStream-<version>-arm64.dmg` from [Releases](https://github.com/nachr-x/nnstream/releases/latest), drag `nnStream.app` into **Applications**, open it, and add your Windows host IP to connect.

> **Compatibility Note**: Verified on representative AMD (AMF), Intel (Arc / iGPU QSV), and NVIDIA (RTX NVENC) GPUs on Windows 10 & 11, and on Apple Silicon macOS (built targeting macOS 14+). As an early release, not every GPU generation or macOS version has been exhaustively tested — bug reports and hardware feedback are very welcome!

---

## ⌨️ Shortcuts (macOS)

| Shortcut | Action |
| :--- | :--- |
| `⌥⌘G` | Toggle / release FPS mouse-lock mode |
| `⌥⌘O` | Show / hide top-left performance pill |
| `⌥⌘I` | Open detailed stream metrics popover |
| `⌥⌘R` | Force keyframe refresh (IDR) |
| `⌥⌘E` | Disconnect |
| `⌃⌘F` | Enter / exit full screen |

---

## 📚 Documentation

- [User Guide](docs/USER_GUIDE.md) — installation details, recommended settings, uninstallation, and FAQ
- [Roadmap](docs/ROADMAP.md) — implemented features and upcoming plans
- [Building](docs/BUILDING.md) — building from source on macOS & Windows and release scripts
- [Architecture](docs/ARCHITECTURE.md) — end-to-end pipeline, multi-GPU encoders, HDR, Auto-MTU / RS-FEC, and `NNS1` protocol
- [Changelog](CHANGELOG.md) — release history

---

## ⚖️ License & Credits

Copyright (C) 2026 **nachr** ([nachr.top](https://nachr.top))

`nnStream` is licensed under the **GNU General Public License v3.0 (GPL-3.0)** — see [LICENSE](LICENSE) for full terms.

### Third-Party Components
- [AMD Advanced Media Framework (AMF)](https://github.com/GPUOpen-LibrariesAndSDKs/AMF) (MIT)
- [Intel oneVPL (libvpl)](https://github.com/intel/libvpl) (MIT)
- [FFmpeg nv-codec-headers](https://github.com/FFmpeg/nv-codec-headers) (MIT)
- [ViGEmClient](https://github.com/nefarius/ViGEmClient) &amp; [ViGEmBus](https://github.com/nefarius/ViGEmBus) (MIT / BSD)
- [ZakoVDD](https://github.com/qiin2333/zako-vdd) (MIT) 

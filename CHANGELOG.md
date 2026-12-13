> **English** | [简体中文](CHANGELOG_CN.md)

# Changelog

All notable changes to `nnStream` are documented in this file.

## [0.3.0] - 2026-12-13

### Added & Improved
- **Virtual Audio Routing (Host Mute & Headless Fallback)**:
  - Added per-device **Mute Host Speakers** support by routing Windows default playback to an installed virtual audio device during streaming, with crash-safe automatic restoration on disconnect or host reboot.
  - Automatically falls back to a virtual audio endpoint on headless or exclusive virtual-display sessions without physical speakers, and dynamically follows active Windows default playback device changes mid-stream.
- **Custom ZakoVDD Resolutions (`SETMODES`)**:
  - Dynamically registers custom resolutions (such as MacBook 16:10 `2560×1600`, `1728×1116`, or ultrawide ratios) with ZakoVDD at connect time instead of falling back to `1920×1080`.
- **macOS Audio Output Hot-Swap & Anti-Crackle Buffering**:
  - Added live CoreAudio default output device, sample-rate, and channel-layout change monitoring so switching between AirPods and speakers mid-stream recovers seamlessly without reconnecting.
  - Added Bluetooth-aware adaptive audio buffering (`35 ms` minimum floor for Bluetooth / AirPods, `25 ms` floor for wired speakers) and held playback sequence numbers across transient underruns to eliminate wired LAN audio crackle.
- **WAN/VPN Resilience & 4K/5K 120Hz High-Bitrate Pacing**:
  - Added adaptive audio jitter buffering, WAN/VPN-safe MTU sizing, and smooth UDP video pacing for lower-bitrate WAN/VPN links.
  - Bounded high-bitrate LAN UDP pacing within an 80% frame budget (up to `900 Mbps` burst cap), flushed stale send-queue backlogs in one shot without chained IDRs, lowered host IDR deduplication to `80 ms`, and reset client IDR cooldown upon clean recovery to eliminate multi-frame stalls at 4K/5K 120Hz.
- **Windows Host Priority Boosting**:
  - Elevated `nnstream-host` process CPU priority (`HIGH`), WDDM GPU scheduling priority (`REALTIME`, fallback `HIGH`), DXGI GPU thread priority (`7`), and MMCSS `AVRT_PRIORITY_HIGH` on capture and sender threads for smoother streaming under heavy 3D GPU load.

### Fixed
- **Automatic Stale-Session Reclamation**: Added host-side dead-link watchdog (TCP/UDP inactivity detection) and stale-session preemption so clients reconnect immediately after Wi-Fi drops, network switches, or macOS sleep without restarting the Windows service.
- **macOS Full-Screen Exit Menu Bar Flicker**: Fixed top menu bar flickering and repeated menu-pruning log spam when exiting full screen.
- **macOS First-Mouse Click & Held-Button Release**: Enabled `acceptsFirstMouse` for immediate clicks on unfocused stream windows, made right/middle clicks acquire first responder, and automatically released held mouse buttons on focus loss, full-screen transitions, or window close.

## [0.2.4] - 2026-12-07

### Added & Improved
- **Input & Mouse-Lock Refinements**:
  - Added a per-device **Auto FPS Mouse Lock** toggle in the macOS device setup panel for finer control between desktop work and 3D/FPS games.
  - Added backward-compatible cursor position synchronization when exiting relative mouse-lock mode, warping the macOS cursor directly to Windows' actual cursor position instead of jumping back.
  - Decoupled local cursor hiding from relative mouse lock so left-button drags that hide the Windows cursor maintain accurate 1:1 tracking without cursor drift.
- **macOS HUD & Stats Overlay Polish**:
  - Upgraded the top-left performance pill and expanded stats overlay to native macOS dark frosted glass (`.hudWindow`) for crisp legibility over bright white and HDR content.
  - Stabilized the performance pill width with centered metrics so transitions between single-digit idle bitrates and multi-digit active bitrates no longer cause horizontal jitter.
- **Updated App Icons & Cleaner Menu Bar**:
  - Refreshed application icons on both macOS and Windows.
  - Removed the unused **Format** and **View** top-level menus from the macOS menu bar.

### Fixed
- **Automatic WOL MAC Refresh**: Refreshes a saved device's MAC address from the ARP table on connect so Wake-on-LAN stays accurate after NIC or router changes.
- **Windows Headless Audio Log Deduplication**: Deduplicated repeated missing audio endpoint errors on the Windows host to prevent `host.log` spam when no audio render device is present.

## [0.2.3] - 2026-11-30

### Added & Improved
- **Multi-Device Management**: Manage multiple Windows hosts from the macOS sidebar, with independent per-device settings for resolution, frame rate, bitrate, HDR, virtual display, and more.
- **Wake-on-LAN**: Wake offline hosts in one click from macOS, automatically fill MAC addresses via ARP on connect, and track wake status per device.
- **Live Online Presence**: Real-time online/offline status indicators via stateless UDP probes (isolated from active streaming sessions so multiple Macs never interfere with one another).
- **Remote Power Control**: Right-click any online device in the macOS sidebar to **Restart** or **Shut Down** the remote Windows host directly.
- **Bidirectional Clipboard Sync**: Real-time bidirectional plain-text clipboard sync between macOS and Windows (backward-compatible with `v0.2.2` hosts).
- **Expanded Keyboard Mapping**: Added full mapping for navigation/editing keys, PC system keys, and the numeric keypad.
- **Improved `⌘` / `⌃` Swap**: Refined symmetric `Command ↔ Control` swapping so `⌘W` / `⌘H` / `⌘M` forward properly to Windows, and fixed intermittent `⌘` shortcut drops.
- **Full-Screen Improvements & Stream Menu Cleanup**: Fixed the `⌃⌘F` full-screen toggle, added a global **Auto Full Screen on Connect** option, kept the home screen strictly per-device, and unified global client toggles (**Show Performance Pill `⌥⌘O`**, **Bidirectional Clipboard Sync**, **Auto Full Screen on Connect**) under the top **Stream** menu.
- **Windows Host Versioning & Reliability**: Injected unified app versioning into Windows executable metadata (`FileVersion` / `ProductVersion`), tray menu header/tooltip (`nnStream v0.2.3`), and `host.log` startup banners; hardened exclusive virtual display recovery after Windows reboot/logon, added a teardown-to-create cooldown, fixed service shutdown status handling, and improved graceful service stop waits during Windows installer upgrades.

## [0.2.2] - 2026-11-29

### Added & Improved
- **Windows 10 Virtual Display Support**: Bundled `ZakoVDD v0.15.10` (`win10` branch) alongside Win11 `v0.18.2`, auto-selecting by OS build (`< 22000`), purging incompatible `99.x`/`100.x` packages on Win10 upgrades, and deduplicating `Root\ZakoVDD` devices.
- **Instant Display Restore & Quit Safeguards**: Disconnect now restores the original Windows display topology immediately by default; 5-minute warm standby is now an opt-in macOS toggle. Merged virtual display controls into a single switch, and `⌘Q` now prompts before disconnecting while forcing immediate virtual display teardown (including during warm standby).
- **Packet-Loss Self-Healing & Smooth UDP Pacing**: Added whole-frame gap detection and awaiting-IDR gating in `VideoDepacketizer`, throttled dual UDP+TCP IDR feedback, VideoToolbox `-12909` self-healing & session recovery, host `send_queue` IDR trigger with 150ms cooldown, and smoother large-frame UDP pacing (50% frame budget, 2.5x bitrate cap).
- **Pinnable Stats Overlay & Real-Time Loss Metrics**: Replaced P95/cursor cells with unified 2-second rolling **Packet Loss (%)** and **FEC / Drops** counters, and converted the in-window stats popover into a pinnable floating card.

### Fixed
- **Multi-Monitor Capture & Cursor Mapping**: Preferred the `(0,0)` primary output in DXGI capture when no target GDI device is specified, mapped `SendInput` absolute mouse coordinates to the captured display's desktop rect via `MOUSEEVENTF_VIRTUALDESK`, and destroyed newly created ZakoVDD monitors immediately if exclusive switch fails.

## [0.2.1] - 2026-11-28

### Fixed & Changed
- Fixed false FPS relative-mouse lock and window-drag stutter on Windows (especially NVIDIA GPUs) by cross-checking DXGI cursor visibility with `GetCursorInfo()`.
- Aligned the Windows installer filename with the `-x64` architecture suffix (`nnStream-Host-Setup-0.2.1-x64.exe`).

## [0.2.0] - 2026-11-28

### Added
- **Rebrand & Icons**: Renamed to `nnStream` (protocol magic `NNS1`) with official macOS / Windows icons and three-state tray status indicator.
- **Multi-Vendor Hardware Encoding**: Added **AMD AMF**, **NVIDIA NVENC**, and **Intel QSV** (with Legacy Intel Media SDK fallback).
- **10-bit HDR & Calibration**: Added 10-bit HDR streaming with automatic Windows SDR brightness sync and client brightness adjustment (plus one-click SDR toggle for non-HDR displays).
- **Transport Resilience**: Added LAN Auto-MTU probing (1500B / 9000B jumbo frames) and configurable RS-FEC packet recovery.
- **Installers & Git-Free Build**: Added Windows one-click installer/uninstaller (bundling ZakoVDD / ViGEmBus drivers and auto-start service), macOS `.dmg` drag-to-install image, and Git-free CMake dependency fetching on Windows.
- **macOS Client & Bilingual UI**: Added 1080p–5K / 30–144Hz presets with persistent preferences, floating performance pill, menu bar controls, and full English / Simplified Chinese localization on both platforms.
- **Logging & Open-Source Release**: Added persistent macOS client logs and millisecond timestamps in Windows `host.log`; licensed under GNU GPL v3.0 with bilingual documentation and roadmap.

### Improved & Fixed
- Added disconnect/quit confirmation guards for `⌘W`, close button, and `⌘Q` during active macOS streaming.
- Automatically exit native full screen on macOS when disconnecting from a full-screen stream back to the home screen.
- Streamlined the macOS menu bar and unified stream hotkeys under conflict-free `⌥⌘` shortcuts (`⌥⌘G` mouse lock, `⌥⌘E` disconnect).
- Fixed black screen on display topology changes, duplicate cursors on game reconnect, gamepad disconnect after window switching, and stuck Windows modifier keys.
- Fixed Retina cursor scaling/visibility, macOS titlebar/HUD clipping, and Windows 11 auto-hide taskbar races on reconnect (via 5-minute virtual display warm standby).
- Fixed 5K / 4K ordering in the macOS resolution dropdown and cleared the default first-run host IP field.

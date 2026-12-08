> **English** | [简体中文](zh-CN/ARCHITECTURE.md)

# nnStream Architecture & Protocol Specification

## 1. End-to-End Pipeline & Latency Budget

`nnStream` is engineered for ultra-low-latency LAN streaming (4K @ 120Hz = `8.33 ms` frame interval), combining GPU zero-copy paths with a strict latest-frame-wins presentation policy:

| Stage | Module | Target | Key Techniques |
| :--- | :--- | :--- | :--- |
| Capture + Color | `DxgiCapture` + `HdrConverter` | **0.5 – 1.2 ms** | `IDXGIOutputDuplication` GPU zero-copy, Zero-Clamp HLSL scRGB → P010, cursor separation |
| Hardware Encode | `IVideoEncoder` (AMF / QSV / NVENC) | **2.0 – 3.5 ms** | No B-frames, ultra-low-latency preset, `Intra-Refresh`, dynamic bitrate & on-demand IDR |
| LAN + FEC | `VideoPacketizer` + Auto-MTU + UDP | **0.3 – 1.0 ms** | Dynamic 1500B / 9000B jumbo-frame MTU discovery, paced transmit, GF(2⁸) Reed-Solomon FEC |
| Hardware Decode | `VideoDecoder` (VideoToolbox) | **2.0 – 3.5 ms** | Real-time `VTDecompressionSession` outputting `CVPixelBuffer` (NV12 / P010) |
| Zero-Copy Render | `MetalStreamView` (Metal EDR) | **1.0 – 3.0 ms** | `CVMetalTextureCache` zero-copy, queue depth 1 (drop stale), BT.2020 PQ EDR |
| **Total Video** | **Capture → Photon** | **6 – 12 ms** | Local hardware cursor feels **0 ms**; dedicated UDP input path **< 1 ms** |

---

## 2. Module Overview

### 2.1 `shared/` (Cross-Platform C++20 Core)
Compiled identically by MSVC (Windows) and Objective-C++ (macOS) for exact wire compatibility:
- `protocol.hpp`: packed little-endian wire structures with `static_assert` size checks.
- `fec.hpp/.cpp`: dependency-free **GF(2⁸) Reed-Solomon FEC** with configurable parity (0%–20%) and instant packet recovery.
- `video_packetizer.hpp/.cpp`: MTU-aware Annex-B HEVC sharding, microsecond transmit pacing, out-of-order reassembly, and stale-frame drop.
- `stats.hpp/.cpp`: sliding-window FPS, bitrate, frame-interval P95/jitter, loss/FEC recovery counters, and RTT.

### 2.2 `host-win/` (Windows C++20 Host)
- **Three-Role Single Binary (`nnstream-host.exe`)**:
  1. `--service` (Session 0, `LocalSystem`): supervisor service monitoring console sessions and auto-restarting the worker.
  2. `--worker` (Active Console Session, `SYSTEM`): runs DXGI capture, encoding, virtual display control, audio, and input injection; syncs to the active input desktop (`SyncThreadToInputDesktop`) for Lock Screen & UAC support.
  3. `--tray` (User Session): lightweight bilingual system tray reading shared-memory status IPC and sending control commands over a named pipe.
- **Multi-Vendor Hardware Encoding (`IVideoEncoder` + `VideoEncoderFactory`)**:
  - Dynamically probes the primary GPU and loads vendor runtimes on demand (no hard SDK DLL dependencies):
  - **AMD AMF** (`amfrt64.dll`): dynamic adapter detection with tiered property fallback across AMD generations.
  - **Intel QSV** (oneVPL 2.x + automatic Legacy Media SDK 1.x fallback): supports Intel Arc dGPUs and older iGPUs with VDENC/VBR low-latency tuning.
  - **NVIDIA NVENC** (`nvEncodeAPI64.dll`): low-latency 8-bit/10-bit HEVC encoding.
- **Zero-Clamp HDR (`HdrConverter`)**:
  - Custom HLSL Compute Shader converts D3D11 `R16G16B16A16_FLOAT` (scRGB) to `P010` (ST.2084 PQ) without highlight clamping, while syncing Windows SDR content white level over TCP.
- **Display Topology (`DisplayManager`)**:
  - Uses WHQL-signed ZakoVDD / MTT VDD with Windows CCD API (`QueryDisplayConfig` / `SetDisplayConfig`) for exclusive virtual primary mode, 5-minute warm standby, and external topology switch recovery.
- **Capture, Audio & Input**:
  - `DxgiCapture`: zero-copy desktop duplication with hardware cursor separation and high-contrast outline preservation for XOR/I-beam cursors.
  - `AudioRouter`: routes playback to a virtual audio device (`Steam Streaming Speakers` / `VB-CABLE`) for host muting and soundless hosts, restoring defaults on disconnect or restart via `audio_restore.state`.
  - `AudioCapture`: WASAPI Loopback lossless 48 kHz PCM16 capture with hot-switch tracking and 5.1 / 7.1-to-stereo downmix.
  - `InputInjector`: `SendInput` keyboard/mouse + ViGEmBus virtual Xbox 360 controller with rumble feedback.

### 2.3 `client-mac/` (Native macOS Swift + Obj-C++ + Metal)
- **NNStreamCoreBridge**: Objective-C++ wrapper around `shared/` protocol and sockets.
- **VideoDecoder & MetalStreamView**: VideoToolbox hardware decode + Metal zero-copy BT.709 / BT.2020 PQ EDR rendering with live brightness calibration.
- **Dual-Mode Input & Peripherals**: Retina-scaled local hardware cursor in desktop mode; raw relative mouse (`CGAssociateMouseAndMouseCursorPosition(false)`) in FPS mode; stuck-modifier protection on focus loss; `Command ↔ Ctrl` mapping; `GameController` + `CoreHaptics` gamepad passthrough.
- **UI & i18n**: Minimal floating HUD pill, native stats popover, menu bar status item, `UserDefaults` settings persistence, and instant English / Simplified Chinese switching.

---

## 3. Dual-Channel Wire Protocol (`NNS1`)

### 3.1 Ports
- **TCP `48990`** (`TCP_NODELAY`): handshake, stream start/stop, dynamic config updates, SDR white level sync, cursor bitmap updates, and gamepad rumble.
- **UDP `48991`**: video shards (Auto-MTU), lossless audio frames, high-priority mouse/keyboard/gamepad packets, Ping/Pong, and video feedback.

### 3.2 TCP Control Frame
```text
[ uint32_t magic = 0x4E4E5331 ("NNS1") ]
[ uint16_t msg_type                    ]  // 1=ClientHello, 2=ServerHello, 3=StartStream, 4=StopStream, 5=UpdateConfig, 6=RequestIdr, 7=CursorShapeUpdate, 8=GamepadRumble, 9=ServerError, 10=DisplayColorInfo
[ uint16_t flags                       ]
[ uint32_t payload_len                 ]
[ uint8_t  payload[payload_len]        ]
```

### 3.3 UDP Packet Header (8 bytes)
```text
[ uint32_t magic = 0x4E4E5331 ]
[ uint8_t  packet_type        ]  // 1=VideoShard, 2=AudioFrame, 3=MouseAbs, 4=MouseRel, 5=MouseButton, 6=MouseWheel, 7=KeyEvent, 8=GamepadState, 9=Ping, 10=Pong, 11=VideoFeedback
[ uint8_t  flags              ]
[ uint16_t payload_len        ]
```

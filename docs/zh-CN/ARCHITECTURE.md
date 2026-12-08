> [English](../ARCHITECTURE.md) | **简体中文**

# nnStream 技术架构与协议规范

## 1. 端到端管线与延迟预算

`nnStream` 面向局域网超低延迟场景设计（4K @ 120Hz 单帧周期 `8.33 ms`），视频链路全程坚持显存零拷贝与「最新帧优先」策略：

| 阶段 | 核心模块 | 目标耗时 | 关键实现 |
| :--- | :--- | :--- | :--- |
| 画面采集 + 色彩转换 | `DxgiCapture` + `HdrConverter` | **0.5 ~ 1.2 ms** | `IDXGIOutputDuplication` 显存零拷贝、Zero-Clamp HLSL scRGB → P010、分离硬件光标 |
| 硬件编码 | `IVideoEncoder`（AMF / QSV / NVENC） | **2.0 ~ 3.5 ms** | 无 B 帧、超低延迟预设、`Intra-Refresh`、动态码率与按需 IDR |
| 局域网传输 + FEC | `VideoPacketizer` + Auto-MTU + UDP | **0.3 ~ 1.0 ms** | 动态探测 1500B / 9000B 巨帧 MTU、平滑发包、GF(2⁸) Reed-Solomon FEC |
| 硬件解码 | `VideoDecoder`（VideoToolbox） | **2.0 ~ 3.5 ms** | `VTDecompressionSession` 实时硬解，直出 `CVPixelBuffer`（NV12 / P010） |
| 零拷贝渲染 | `MetalStreamView`（Metal EDR） | **1.0 ~ 3.0 ms** | `CVMetalTextureCache` 零拷贝、队列深度=1（丢旧保新）、BT.2020 PQ EDR |
| **总视频延迟** | **Capture → Photon** | **6 ~ 12 ms** | 桌面光标本地渲染体感 **0 ms**；输入走独立 UDP 通路 **< 1 ms** |

---

## 2. 模块架构

### 2.1 `shared/`（C++20 跨平台共享核心）
Windows（MSVC）与 macOS（Objective-C++）编译同一份源码，保证二进制协议、分片与 FEC 行为完全一致：
- `protocol.hpp`：小端字节序（Little-Endian）严格打包报文定义与 `static_assert` 尺寸校验。
- `fec.hpp/.cpp`：零外部依赖的 **GF(2⁸) Reed-Solomon FEC**，支持按配置（0%~20%）动态生成冗余分片并即时恢复丢包。
- `video_packetizer.hpp/.cpp`：依据探测到的 MTU 切分 Annex-B HEVC 帧，结合码率执行微秒级发包平滑；接收端乱序重组并丢弃过期帧。
- `stats.hpp/.cpp`：滑动窗口统计实时 FPS、码率、帧间隔抖动（Jitter）、丢包率、FEC 恢复数与 RTT。

### 2.2 `host-win/`（Windows C++20 服务端）
- **三角色单可执行架构（`nnstream-host.exe`）**：
  1. `--service`（Session 0，`LocalSystem`）：守护服务，监听会话切换与 Worker 存活，崩溃自动拉起。
  2. `--worker`（物理控制台会话，`SYSTEM`）：执行采集、编码、虚拟屏切换、音频与输入注入，通过 `SyncThreadToInputDesktop` 穿透锁屏与 UAC 桌面。
  3. `--tray`（登录用户会话）：通过共享内存 IPC 与命名管道读取实时状态并控制服务。
- **多厂商硬件编码（`IVideoEncoder` + `VideoEncoderFactory`）**：
  - 按主 GPU 厂商动态探测并加载运行库，无硬编码 SDK DLL 依赖：
  - **AMD AMF**（`amfrt64.dll`）：支持全系 AMD GPU 与参数分级降级容错。
  - **Intel QSV**（oneVPL 2.x + 旧版 Media SDK 1.x 自动回退）：支持 Arc 独显与旧代核显，启用 VDENC/VBR 低延迟调优。
  - **NVIDIA NVENC**（`nvEncodeAPI64.dll`）：低延迟 HEVC 8/10-bit 编码。
- **Zero-Clamp HDR 管线（`HdrConverter`）**：
  - 使用自定义 HLSL Compute Shader 将 D3D11 `R16G16B16A16_FLOAT`（scRGB）无裁剪精确转换至 `P010`（ST.2084 PQ），并读取 Windows SDR 内容白电平经 TCP 实时同步给 Mac 端。
- **显示拓扑管理（`DisplayManager`）**：
  - 结合 WHQL 签名的 ZakoVDD / MTT VDD 与 Windows CCD API（`QueryDisplayConfig` / `SetDisplayConfig`）实现虚拟屏主显独占。
  - 断开后维持 5 分钟暖机，规避 Windows 11 任务栏自动隐藏竞态并缩短重连耗时；外部切屏后具备虚拟屏激活兜底与 DXGI 桌面切换恢复。
- **采集、音频与输入**：
  - `DxgiCapture`：显存零拷贝采集，分离硬件光标并支持 `MASKED_COLOR` / `MONOCHROME` XOR 光标高对比度轮廓保留。
  - `AudioRouter`：自动切换虚拟声卡（`Steam Streaming Speakers` / `VB-CABLE`）实现被控端静音与无物理声卡出声，并通过 `audio_restore.state` 在断开或重启时自动恢复默认声卡。
  - `AudioCapture`：WASAPI Loopback 无损 48kHz PCM16 采集，支持端点热切与 5.1 / 7.1 立体声下混。
  - `InputInjector`：`SendInput` 键鼠注入 + ViGEmBus 虚拟 Xbox 360 手柄与力反馈震动回传。

### 2.3 `client-mac/`（macOS 原生 Swift + Obj-C++ + Metal 客户端）
- **NNStreamCoreBridge**：Objective-C++ 桥接层，直接复用 `shared/` 协议与网络引擎。
- **VideoDecoder & MetalStreamView**：VideoToolbox 实时硬解 + Metal 零拷贝着色器渲染（BT.709 / BT.2020 PQ EDR + 亮度微调）。
- **双模式输入与外设**：
  - 桌面模式按 macOS Retina 逻辑点精准缩放本地硬件光标；锁视角模式通过 `CGAssociateMouseAndMouseCursorPosition(false)` 读取原始鼠标位移。
  - 失焦自动释放 Windows 修饰键防卡死；支持 `Command ↔ Ctrl` 映射；基于 `GameController` + `CoreHaptics` 实现手柄与震动透传。
- **UI 与配置持久化**：极简悬浮性能角标 + 原生 Popover 详情 + 状态栏快捷控制；全部连接与画质配置通过 `UserDefaults` 自动持久化。

---

## 3. 双通道网络协议（`NNS1`）

### 3.1 端口分配
- **TCP `48990`**（`TCP_NODELAY`）：握手协商、串流启停、动态配置更新、SDR 白电平同步、光标位图下发、手柄震动回传。
- **UDP `48991`**：视频分片流（支持 Auto-MTU）、音频流、高优键鼠/手柄输入、Ping/Pong 心跳与丢包反馈。

### 3.2 TCP 信令帧头
```text
[ uint32_t magic = 0x4E4E5331 ("NNS1") ]
[ uint16_t msg_type                    ]  // 1=ClientHello, 2=ServerHello, 3=StartStream, 4=StopStream, 5=UpdateConfig, 6=RequestIdr, 7=CursorShapeUpdate, 8=GamepadRumble, 9=ServerError, 10=DisplayColorInfo
[ uint16_t flags                       ]
[ uint32_t payload_len                 ]
[ uint8_t  payload[payload_len]        ]
```

### 3.3 UDP 数据包头（8 字节）
```text
[ uint32_t magic = 0x4E4E5331 ]
[ uint8_t  packet_type        ]  // 1=VideoShard, 2=AudioFrame, 3=MouseAbs, 4=MouseRel, 5=MouseButton, 6=MouseWheel, 7=KeyEvent, 8=GamepadState, 9=Ping, 10=Pong, 11=VideoFeedback
[ uint8_t  flags              ]
[ uint16_t payload_len        ]
```

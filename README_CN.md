<div align="center">

<img src="assets/icon/nnstream-icon-mac-1024.png" width="128" height="128" alt="nnStream Icon" />

# nnStream

**专为 Windows → macOS 打造的超低延迟局域网游戏与桌面串流软件**  
5K / 4K 144Hz · 10-bit HDR · 原生键鼠手感 · 虚拟屏开箱即用

<p>
  <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-0EA5E9?style=flat-square&logo=apple&logoColor=white" alt="macOS 14+ Apple Silicon" />
  <img src="https://img.shields.io/badge/Windows-10%20%2F%2011%20x64-3B82F6?style=flat-square" alt="Windows 10/11 x64" />
  <img src="https://img.shields.io/badge/硬编支持-AMD%20%7C%20Intel%20%7C%20NVIDIA-8B5CF6?style=flat-square" alt="AMD / Intel / NVIDIA" />
  <a href="https://github.com/nachr-x/nnstream/releases/latest"><img src="https://img.shields.io/badge/版本-v0.2.4-D946EF?style=flat-square" alt="Release v0.2.4" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/协议-GPL--3.0-10B981?style=flat-square" alt="License GPL-3.0" /></a>
</p>

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong>
  &nbsp;&nbsp;|&nbsp;&nbsp;
  <a href="#-快速上手">快速上手</a> ·
  <a href="docs/zh-CN/USER_GUIDE.md">使用指南</a> ·
  <a href="docs/zh-CN/ROADMAP.md">路线图</a> ·
  <a href="CHANGELOG_CN.md">更新日志</a>
</p>

<br />

<img src="assets/screenshots/macos-home-zh.png" width="860" alt="nnStream macOS 客户端主界面" />

</div>

---

## ✨ 为什么选择 nnStream

- **极致画质与丝滑帧率**：支持 **1080p–5K**、**30–144 Hz**、**20–300 Mbps** 码率与 **10-bit HDR**，色彩通透不发灰；非 HDR 显示器可一键切换标准 SDR 模式。
- **跟手如本地的键鼠、手柄与剪贴板**：
  - **鼠标双模式**：桌面模式采用本地原生硬件光标，清晰跟手不卡顿；FPS / 3D 游戏自动锁定鼠标并绕过 macOS 鼠标加速，还原 Windows 原始鼠标手感（支持 `⌥⌘G` 手动切换）；
  - **完整键盘支持**：支持完整 PC 键位，可开启 `⌘` / `⌃` 对称互换，兼顾 macOS 使用习惯；
  - **手柄即插即用**：支持 Xbox / PS5 / PS4 手柄透传为 Windows 原生 Xbox 360 手柄，带震动回传；
  - **双向剪贴板**：支持 macOS ↔ Windows 纯文本实时双向同步。
- **专为无头主机与日常使用打磨**：
  - **独占虚拟屏**：内置 WHQL 签名虚拟屏驱动，连接时自动设为主显并迁移窗口与任务栏；断开后默认立即恢复物理显示器，也支持配置保留虚拟屏 5 分钟以便快速重连；
  - **虚拟声卡输出**：串流声音经虚拟声卡输出，静音主机音箱并在断开后自动恢复，无物理声卡或关闭显示器时也能正常出声；
  - **开机自启 + 锁屏 / UAC 穿透**：Windows 端以系统服务运行，未登录桌面也能直接连接操作。
- **开箱即用，告别繁琐后台**：
  - Windows 端安装即用，无需折腾 Web 管理后台；分辨率、帧率、码率、HDR 等参数全部在 Mac 端按设备独立保存；
  - 支持多设备管理、实时在线状态检测、局域网 Wake-on-LAN 一键唤醒与远程重启/关机。

<p align="center">
  <img src="assets/screenshots/stream-gameplay-zh.jpg" width="860" alt="nnStream 4K 120Hz 10-bit HDR 实机串流画面" />
  <br />
  <sub>4K 120Hz · 10-bit HDR 局域网实机串流 —— 串流总延迟 9.8 ms，110.3 Mbps，0% 丢包（RX 7900 XT AMF）</sub>
</p>

---

## 💻 适用环境

- **Windows 服务端**：Windows 10 / 11 x64（支持 NVIDIA NVENC / AMD AMF / Intel QSV 硬件编码）
- **macOS 客户端**：macOS 14+，Apple Silicon（M1 / M2 / M3 / M4）

---

## 🚀 快速上手

1. **安装 Windows 服务端**：从 [Releases](https://github.com/nachr-x/nnstream/releases/latest) 下载 `nnStream-Host-Setup-<版本>-x64.exe` 以管理员身份运行（自动完成防火墙、开机服务与虚拟屏/手柄驱动安装），右键系统托盘图标可一键复制本机局域网 IP。
2. **安装 macOS 客户端**：从 [Releases](https://github.com/nachr-x/nnstream/releases/latest) 下载 `nnStream-<版本>-arm64.dmg` 拖入「应用程序」，打开后添加 Windows 主机 IP 即可连接。

> **兼容性说明**：已在 Windows 10 / 11 下的代表性 AMD（AMF）、Intel（Arc / 核显 QSV）与 NVIDIA（RTX NVENC）显卡及 Apple Silicon macOS 上实机验证（按 macOS 14+ 目标构建）。目前仍处于早期版本，尚未覆盖所有代际显卡与全部 macOS 小版本，如在你的设备上遇到问题欢迎提交 Issue 反馈。

---

## ⌨️ 常用快捷键（macOS）

| 快捷键 | 功能 |
| :--- | :--- |
| `⌥⌘G` | 切换 / 退出 FPS 鼠标锁定模式 |
| `⌥⌘O` | 显示 / 隐藏左上角精简性能卡片 |
| `⌥⌘I` | 展开详细串流指标浮窗 |
| `⌥⌘R` | 强制刷新关键帧（IDR） |
| `⌥⌘E` | 断开连接 |
| `⌃⌘F` | 进入 / 退出全屏 |

---

## 📚 文档导航

- [使用指南](docs/zh-CN/USER_GUIDE.md)：安装细节、参数建议、卸载方式与 FAQ
- [路线图](docs/zh-CN/ROADMAP.md)：已实现功能与后续计划
- [源码构建](docs/zh-CN/BUILDING.md)：双端编译环境与打包脚本
- [技术架构](docs/zh-CN/ARCHITECTURE.md)：端到端管线、多厂商编码、HDR、Auto-MTU / RS-FEC 与 `NNS1` 协议
- [更新日志](CHANGELOG_CN.md)：版本历史

---

## ⚖️ 开源协议与致谢

Copyright (C) 2026 **nachr** ([nachr.top](https://nachr.top))

本项目基于 **GNU General Public License v3.0 (GPL-3.0)** 开源，详见 [LICENSE](LICENSE)。

### 第三方开源组件
- [AMD Advanced Media Framework (AMF)](https://github.com/GPUOpen-LibrariesAndSDKs/AMF)（MIT）
- [Intel oneVPL (libvpl)](https://github.com/intel/libvpl)（MIT）
- [FFmpeg nv-codec-headers](https://github.com/FFmpeg/nv-codec-headers)（MIT）
- [ViGEmClient](https://github.com/nefarius/ViGEmClient) &amp; [ViGEmBus](https://github.com/nefarius/ViGEmBus)（MIT / BSD）
- [ZakoVDD](https://github.com/qiin2333/zako-vdd)（MIT）

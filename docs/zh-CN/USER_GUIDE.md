> [English](../USER_GUIDE.md) | **简体中文**

# nnStream 使用与排错指南

## 1. Windows 服务端安装与管理

### 安装
直接运行 `nnStream-Host-Setup-<版本>-x64.exe`：
- **核心组件（必选）**：安装 `nnstream-host.exe` 至 `C:\Program Files\nnStream\`，自动放行入站防火墙（`TCP 48990` / `UDP 48991`），注册开机自启服务 `nnStreamService` 与系统托盘。
- **虚拟屏驱动（推荐）**：内置 WHQL 签名的 ZakoVDD，适合无头主机或希望串流与本地显示器独立分辨率/HDR 的用户。
- **Steam 虚拟声卡（推荐）**：自动启用本机 Steam 自带的虚拟声卡（`Steam Streaming Speakers`），用于串流时静音主机，以及主机无物理声卡时正常出声；未装 Steam 时会自动跳过，也兼容 `VB-CABLE`。
- **虚拟手柄驱动（按需）**：内置 WHQL 签名的 ViGEmBus，启用 Mac 端手柄透传时勾选。

### 托盘状态说明
右下角系统托盘图标右下角圆点表示当前状态：
- **绿色**：服务就绪，等待 Mac 连接
- **蓝色**：正在串流中
- **灰色**：服务已停止

右键托盘图标可快速：**复制本机 IP**、**开关开机自启**、**重启/停止服务**、**打开运行日志**，以及切换 **语言 / Language**。需要时还会自动显示 **恢复原显示器**、**恢复默认音频设备** 和 **启用本机 Steam 虚拟声卡**。

### 标准卸载
在 Windows「设置 → 应用 → 已安装的应用」找到 **nnStream Host** 卸载即可，会自动停止并移除服务、防火墙规则与程序文件。

---

## 2. macOS 客户端安装与参数建议

### 安装与首次授权
1. 双击 `nnStream-<版本>-arm64.dmg`，将 `nnStream.app` 拖入右侧 `Applications` 文件夹。
2. 如系统拦截未公证应用，可在终端执行一次后重新打开：
   ```bash
   xattr -cr /Applications/nnStream.app
   ```
3. 首次点击连接时，macOS 会弹出「允许访问本地网络」提示，请选择 **允许**。
4. 你的所有配置（分辨率、帧率、码率、FEC、HDR 与外设开关）修改后会自动保存，下次启动自动恢复。

### 推荐参数参考

| 场景 | 分辨率 / 帧率 | 建议码率 | 抗丢包 FEC |
| :--- | :--- | :--- | :--- |
| 有线千兆 / 2.5G / 10G 局域网 | 4K 或 5K @ 120Hz | 150 ~ 250 Mbps | 轻量 (10%) 或关闭 (0%) |
| 高品质 Wi-Fi 6E / Wi-Fi 7 | 2K 或 4K @ 60~120Hz | 60 ~ 120 Mbps | 轻量 (10%) ~ 增强 (15%) |
| 较不稳定无线环境 | 1080p 或 2K @ 60Hz | 30 ~ 60 Mbps | 强抗抖 (20%) |

---

## 3. 常见问题（FAQ）

### Q1：Mac 连接不上 Windows，提示连接超时？
1. 确认双端在同一局域网，且 Windows 托盘图标右下角为 **绿色**（服务运行中）。
2. 检查 Windows 防火墙是否放行 `TCP 48990` 和 `UDP 48991`，以及第三方安全软件是否拦截。
3. 确认 macOS「系统设置 → 隐私与安全性 → 本地网络」中已允许 `nnStream`。

### Q2：48990 / 48991 端口被占用怎么办？
在 Windows 管理员 PowerShell 检查占用进程或 Hyper-V / WSL 保留端口段：
```powershell
netstat -ano | findstr "48990 48991"
netsh int ipv4 show excludedportrange protocol=tcp
```

### Q3：断开串流后，Windows 外接显示器没有立刻亮起？
为避免频繁重连触发 Windows 11 任务栏闪烁，虚拟屏默认在断开后保持 **5 分钟暖机**，5 分钟无连接会自动恢复原显示器。如需立刻恢复，右键 Windows 托盘图标点击 **恢复显示器** 即可。

### Q4：玩反作弊游戏安全吗？
安全。`nnStream` 仅使用微软 WHQL 签名的公开驱动（ZakoVDD / ViGEmBus），**不需要也不允许开启 Windows 测试签名模式**。

### Q5：如何查看双端日志排查问题？
- **Windows 服务端**：右键托盘图标点击 **打开运行日志**（位于安装目录 `C:\Program Files\nnStream\host.log` 与 `service.log`）。
- **macOS 客户端**：在顶部菜单栏点击 **串流控制 → 打开运行日志**（位于 `~/Library/Logs/nnStream/client.log`）。

### Q6：显示器不支持 HDR 或画面看起来发灰怎么办？
在 macOS 客户端连接前取消勾选 **「启用 10-bit HDR」** 即可切换为标准 **SDR 模式**，同样支持高分辨率与高刷新率且色彩准确。此外，如果 Windows 端未开启 HDR 或老显卡仅支持 8-bit 编码，服务端也会自动回落到 SDR 传输。

### Q7：串流时 PC 音箱也在响，或者无物理声卡 / 虚拟机没声音怎么办？
Mac 端默认开启 **「串流时静音被控端」**，串流期间会自动切到虚拟声卡，断开立即恢复（异常退出后下次启动也会自动恢复）。

如果未生效，准备任意一个虚拟声卡即可：
1. **已装 Steam**：安装 `nnStream Host` 时勾选 **「Enable Local Steam Virtual Audio Driver」**；后装 Steam 可在托盘右键点击 **启用本机 Steam 虚拟声卡**（微软签名，无需重启）。
2. **未装 Steam**：安装 **VB-CABLE**，服务端会自动识别。
3. **少数老游戏**：串流前已打开的旧游戏若没跟随切声卡，重启游戏即可。

import Foundation

enum AppLanguage: String, CaseIterable, Identifiable {
    case system = "system"
    case english = "en"
    case chinese = "zh-Hans"

    var id: String { rawValue }

    var isChinese: Bool {
        switch self {
        case .chinese:
            return true
        case .english:
            return false
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? "en"
            return preferred.hasPrefix("zh")
        }
    }

    func menuTitle(isChinese uiChinese: Bool) -> String {
        switch self {
        case .system:
            return uiChinese ? "跟随系统 (Auto)" : "Auto (System)"
        case .english:
            return "English"
        case .chinese:
            return "简体中文"
        }
    }

    func shortTitle(isChinese uiChinese: Bool) -> String {
        switch self {
        case .system:
            return uiChinese ? "自动" : "Auto"
        case .english:
            return "English"
        case .chinese:
            return "简体中文"
        }
    }
}

struct L10n {
    let isChinese: Bool

    private func t(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }

    // Menu bar commands
    var menuStreamControl: String { t("串流控制", "Stream") }
    var menuExitMouseLock: String { t("退出鼠标锁定模式", "Release Mouse Lock") }
    var menuEnterMouseLock: String { t("切换鼠标锁定模式", "Toggle Mouse Lock") }
    var menuShowHud: String { t("显示左上角性能角标", "Show Performance Pill") }
    var menuShowStats: String { t("查看详细串流指标", "Show Stream Statistics") }
    var menuRequestIdr: String { t("强制刷新关键帧 (IDR)", "Request Keyframe (IDR)") }
    var menuClipboardSync: String { t("双向剪贴板同步", "Bidirectional Clipboard Sync") }
    var menuAutoFullScreen: String { t("连接后自动全屏", "Auto Full Screen on Connect") }
    var menuPreserveAspectRatio: String { t("保持画面比例", "Preserve Aspect Ratio") }
    var menuTripleBuffering: String { t("Metal 三缓冲平滑", "Metal Triple Buffering") }
    var menuOpenLog: String { t("打开运行日志", "Open Log File") }
    var menuGlobalSettings: String { t("全局设置…", "Global Settings…") }
    var menuEnterFullScreen: String { t("进入全屏", "Enter Full Screen") }
    var menuExitFullScreen: String { t("退出全屏", "Exit Full Screen") }
    var menuDisconnect: String { t("断开远程连接", "Disconnect") }
    var menuCloseWindow: String { t("关闭窗口", "Close Window") }

    // Status bar & HUD tooltips
    var statusBarTooltip: String { t("nnStream 串流状态与控制", "nnStream Status & Controls") }
    var hudPillTooltip: String { t("点击查看详细串流指标与控制 (⌥⌘I)", "Click for stream metrics and controls (⌥⌘I)") }
    var languageTooltip: String { t("切换界面语言", "Switch interface language") }

    // Header & status messages
    var subtitle: String { t("Windows → macOS 超低延迟局域网串流", "Ultra-Low-Latency Windows → macOS LAN Streaming") }
    var statusNotConnected: String { t("未连接", "Disconnected") }
    var statusEnterHostIp: String { t("请输入 Windows 局域网 IP", "Enter your Windows LAN IP") }
    var statusDisconnected: String { t("已断开连接", "Disconnected") }

    func statusConnecting(_ host: String) -> String {
        isChinese ? "正在连接 \(host)..." : "Connecting to \(host)..."
    }

    func statusConnected(gpu: String, width: UInt16, height: UInt16, fps: Int, bitrateMbps: Int) -> String {
        isChinese
            ? "已连接 \(gpu) · \(width)×\(height) @ \(fps)Hz · \(bitrateMbps)Mbps"
            : "Connected to \(gpu) · \(width)×\(height) @ \(fps)Hz · \(bitrateMbps) Mbps"
    }

    // Connection group
    var sidebarDevices: String { t("设备", "Devices") }
    var addDeviceTooltip: String { t("添加设备", "Add Device") }
    var duplicateDeviceTooltip: String { t("复制当前设备配置", "Duplicate Selected Device") }
    var deleteDeviceTooltip: String { t("删除当前设备", "Delete Selected Device") }
    var deviceUntitled: String { t("未命名设备", "Untitled Device") }
    var deviceNoAddress: String { t("未填写地址", "No address") }
    var deviceCopySuffix: String { t("副本", "Copy") }
    var labelDeviceName: String { t("设备名称", "Device Name") }
    var labelHostAddress: String { t("主机地址", "Host Address") }
    var labelMacAddress: String { t("MAC 地址", "MAC Address") }
    var deviceNamePlaceholder: String { t("备注名，如 主力台式机（可选）", "Nickname, e.g. Gaming PC (optional)") }
    var macPlaceholder: String {
        t("可选，连上后自动获取（如 AA:BB:CC:DD:EE:FF）",
          "Optional, auto-filled on connect (e.g. AA:BB:CC:DD:EE:FF)")
    }
    var deviceContextConnect: String { t("连接此设备", "Connect") }
    var deviceContextWake: String { t("唤醒此设备", "Wake Device") }
    var deviceContextRestart: String { t("重启此设备", "Restart Device") }
    var deviceContextShutdown: String { t("关闭此设备", "Shut Down Device") }
    var deviceContextDuplicate: String { t("复制配置", "Duplicate") }
    var deviceContextDelete: String { t("删除设备", "Delete") }
    var deviceStatusOnline: String { t("在线 · nnStream 就绪", "Online · nnStream ready") }
    var deviceStatusOffline: String { t("离线", "Offline") }
    var deviceStatusWaking: String { t("正在唤醒并检测上线…", "Waking and checking status...") }
    var deviceStatusRestarting: String { t("正在发送重启指令…", "Sending restart command...") }
    var deviceStatusShuttingDown: String { t("正在发送关机指令…", "Sending shutdown command...") }
    var deviceStatusWakeFailed: String { t("唤醒超时或失败", "Wake timed out or failed") }
    func statusRestarting(_ name: String) -> String {
        isChinese ? "正在向 \(name) 发送重启指令…" : "Sending restart command to \(name)..."
    }
    func statusRestartSent(_ name: String) -> String {
        isChinese ? "已向 \(name) 发送重启指令" : "Restart command sent to \(name)"
    }
    func statusRestartFailed(_ name: String, _ reason: String) -> String {
        isChinese ? "重启 \(name) 失败：\(reason)" : "Failed to restart \(name): \(reason)"
    }
    func statusShuttingDown(_ name: String) -> String {
        isChinese ? "正在向 \(name) 发送关机指令…" : "Sending shutdown command to \(name)..."
    }
    func statusShutdownSent(_ name: String) -> String {
        isChinese ? "已向 \(name) 发送关机指令" : "Shutdown command sent to \(name)"
    }
    func statusShutdownFailed(_ name: String, _ reason: String) -> String {
        isChinese ? "关闭 \(name) 失败：\(reason)" : "Failed to shut down \(name): \(reason)"
    }

    var groupTarget: String { t("连接目标", "Connection Target") }
    var hostPlaceholder: String { t("Windows 局域网 IP (如 192.168.1.100)", "Windows LAN IP (e.g. 192.168.1.100)") }
    var connectButton: String { t("连接并启动串流", "Connect & Stream") }
    var connectingButton: String { t("正在连接...", "Connecting...") }
    var wolWakeButton: String { t("唤醒", "Wake") }
    var wolStopButton: String { t("停止", "Stop") }
    var wolInvalidMac: String {
        t("MAC 地址格式无效（示例：AA:BB:CC:DD:EE:FF）",
          "Invalid MAC address (e.g. AA:BB:CC:DD:EE:FF)")
    }
    var wolSending: String { t("正在发送唤醒包…", "Sending Wake-on-LAN packet...") }
    func wolWaiting(_ sec: Int) -> String {
        isChinese ? "已发送唤醒包，正在检测主机上线… (\(sec)s)" : "Wake packet sent, checking host status... (\(sec)s)"
    }
    func wolHostNetworkAlive(_ sec: Int) -> String {
        isChinese ? "主机已唤醒并响应网络，等待 nnStream 服务就绪… (\(sec)s)" : "Host is awake, waiting for nnStream service... (\(sec)s)"
    }
    func wolOnline(_ sec: Int) -> String {
        isChinese ? "主机已上线，nnStream 服务就绪（用时 \(sec)s）" : "Host is online and nnStream is ready (\(sec)s)"
    }
    var wolSentNoHost: String {
        t("已发送唤醒包（未填写主机地址，无法检测上线状态）",
          "Wake packet sent (enter host IP to detect online status)")
    }
    func wolTimeoutOffline(_ totalSec: Int) -> String {
        isChinese
            ? "已发送唤醒包，\(totalSec)s 内未检测到主机上线（请检查 BIOS/网卡 WOL 设置或网线）"
            : "Wake packet sent, host did not respond within \(totalSec)s (check BIOS/NIC WOL settings or Ethernet)"
    }
    func wolTimeoutServiceClosed(_ totalSec: Int) -> String {
        isChinese
            ? "主机已开机并响应网络，但 \(totalSec)s 内 nnStream 服务未就绪（端口 48990 未响应）"
            : "Host is awake, but nnStream service did not respond on port 48990 within \(totalSec)s"
    }
    var wolDismissTooltip: String { t("关闭提示", "Dismiss") }

    // Quality & performance group
    var groupQuality: String {
        t("画质与性能配置（连接时自动下发 Windows）", "Video & Network Settings (Synced to Host on Connect)")
    }
    var labelResolution: String { t("分辨率", "Resolution") }
    var labelCustomSize: String { t("自定义宽高", "Custom Size") }
    var placeholderWidth: String { t("宽", "Width") }
    var placeholderHeight: String { t("高", "Height") }
    var presetMatchDisplay: String { t("匹配当前屏幕", "Match Current Display") }
    var presetMatchDisplayShort: String { t("匹配屏幕", "Match") }
    func presetMatchDisplayWithSize(width: UInt16, height: UInt16) -> String {
        isChinese
            ? "匹配当前屏幕 (\(width)×\(height))"
            : "Match Display (\(width)×\(height))"
    }
    var presetCustom: String { t("自定义分辨率", "Custom Resolution") }

    var labelFec: String { t("抗丢包 FEC 冗余", "FEC Redundancy") }
    var fecOff: String { t("关闭 (0%)", "Off (0%)") }
    var fecLight: String { t("轻量 (10% 推荐)", "Light (10% Recommended)") }
    var fecMedium: String { t("增强 (15%)", "Enhanced (15%)") }
    var fecStrong: String { t("强抗抖 (20%)", "Strong (20%)") }

    var labelTargetFps: String { t("目标帧率", "Target Frame Rate") }
    var labelTargetBitrate: String { t("目标码率", "Target Bitrate") }
    var labelBrightness: String { t("画面亮度微调", "Brightness Scale") }
    var brightnessTooltip: String {
        t("自动同步 Windows SDR 白电平，可按需微调显示亮度倍率",
          "Syncs Windows SDR white level automatically; fine-tune brightness multiplier as needed")
    }

    // Display, HDR & peripherals group
    var groupPeripherals: String { t("虚拟屏、HDR 与外设透传", "Virtual Display, HDR & Input") }
    var toggleHdr: String {
        t("启用 10-bit HDR（HEVC Main10 + Metal EDR 点亮 XDR）",
          "Enable 10-bit HDR (HEVC Main10 + Metal EDR)")
    }
    var toggleVirtualDisplay: String {
        t("连接时自动启用虚拟显示器（独占为主屏）",
          "Enable virtual display on connect (exclusive primary)")
    }
    var toggleKeepVirtualDisplayOnDisconnect: String {
        t("断开后保留虚拟显示器 5 分钟（快速重连）",
          "Keep virtual display for 5 min after disconnect")
    }
    var toggleMuteHostAudio: String {
        t("串流时静音被控端（通过虚拟声卡输出，断开自动恢复）",
          "Mute host audio during stream (routes via virtual audio, restores on disconnect)")
    }
    var menuMuteHostAudio: String {
        t("静音被控端音频", "Mute Host Audio")
    }
    var toggleGamepad: String {
        t("启用手柄透传（自动适配 Xbox / PS5 手柄 + 震动回传）",
          "Enable gamepad passthrough (Xbox / PlayStation + rumble)")
    }
    var toggleSwapCmdCtrl: String {
        t("互换 Command 与 Control 键（⌘ → Ctrl，⌃ → Win）",
          "Swap Command and Control keys (⌘ → Ctrl, ⌃ → Win)")
    }
    var toggleAutoMouseLock: String {
        t("自动锁定游戏鼠标（用于 3D / FPS 视角控制，非 3D 游戏按需关闭）",
          "Auto lock mouse in games (for 3D/FPS camera control; disable for non-3D if needed)")
    }

    func detectedControllers(_ names: String) -> String {
        isChinese ? "已检测到手柄：\(names)" : "Detected controllers: \(names)"
    }

    // Popover stats
    var metricFps: String { t("帧率", "Frame Rate") }
    var metricBitrate: String { t("实时码率", "Live Bitrate") }
    var metricTotalLatency: String { t("串流总延迟", "Est. Latency") }
    var metricRtt: String { t("网络 RTT", "Network RTT") }
    var metricHostEncode: String { t("宿主编码", "Host Encode") }
    var metricLocalDecode: String { t("本地解码", "Local Decode") }
    var metricPacketLoss: String { t("丢包率", "Packet Loss") }
    var metricFecDropped: String { t("FEC / 丢帧", "FEC / Drops") }
    var popoverBrightness: String { t("画面亮度", "Brightness") }
    var popoverShowPill: String { t("左上角卡片", "Overlay Pill") }
    var popoverRequestIdr: String { t("刷新 IDR", "Force IDR") }
    var popoverPinTooltip: String { t("固定浮窗", "Pin Overlay") }
    var popoverUnpinTooltip: String { t("取消固定", "Unpin Overlay") }

    // Close / Quit confirmation dialogs
    var alertDisconnectTitle: String { t("断开当前串流？", "Disconnect Stream?") }
    var alertDisconnectRestoreMessage: String {
        t("返回主界面，并恢复原显示器。",
          "Returns home and restores the original display.")
    }
    var alertDisconnectKeepVddMessage: String {
        t("返回主界面，虚拟显示器保留 5 分钟。",
          "Returns home. Virtual display stays active for 5 min.")
    }
    var alertDisconnectPlainMessage: String {
        t("返回主界面。",
          "Returns to the home screen.")
    }
    var alertDisconnectConfirm: String { t("断开", "Disconnect") }

    var alertQuitTitle: String { t("退出 nnStream？", "Quit nnStream?") }
    var alertQuitStreamingWithVddMessage: String {
        t("将断开串流并关闭虚拟显示器。",
          "Disconnects and disables the virtual display.")
    }
    var alertQuitStreamingMessage: String {
        t("将断开当前串流。",
          "Disconnects the active stream.")
    }
    var alertQuitWarmVddMessage: String {
        t("将同时关闭虚拟显示器。",
          "Also disables the virtual display.")
    }
    var alertQuitConfirm: String { t("退出", "Quit") }
    func alertDeleteDeviceTitle(_ name: String) -> String {
        isChinese ? "删除「\(name)」？" : "Delete \"\(name)\"?"
    }
    var alertDeleteDeviceMessage: String {
        t("将移除该设备的已保存配置。",
          "Removes this device's saved settings.")
    }
    var alertDeleteConfirm: String { t("删除", "Delete") }
    var alertCancel: String { t("取消", "Cancel") }

    func alertRestartDeviceTitle(_ name: String) -> String {
        isChinese ? "强制重启「\(name)」？" : "Force Restart \"\(name)\"?"
    }
    func alertRestartDeviceMessage(_ host: String) -> String {
        isChinese
            ? "目标主机：\(host)\n将强制关闭所有运行中的程序并重启，未保存的文档或进度将直接丢失，确定继续吗？"
            : "Target host: \(host)\nThis will force-close all running applications and restart the PC. Any unsaved documents or progress will be lost."
    }
    var alertRestartConfirm: String { t("强制重启", "Restart") }
    var alertRestartFailedTitle: String { t("远程重启失败", "Remote Restart Failed") }

    func alertShutdownDeviceTitle(_ name: String) -> String {
        isChinese ? "强制关闭「\(name)」？" : "Force Shut Down \"\(name)\"?"
    }
    func alertShutdownDeviceMessage(_ host: String) -> String {
        isChinese
            ? "目标主机：\(host)\n将强制关闭所有运行中的程序并关机，未保存的文档或进度将直接丢失，确定继续吗？"
            : "Target host: \(host)\nThis will force-close all running applications and shut down the PC. Any unsaved documents or progress will be lost."
    }
    var alertShutdownConfirm: String { t("强制关机", "Shut Down") }
    var alertShutdownFailedTitle: String { t("远程关机失败", "Remote Shutdown Failed") }

    // Modern Home UI & Hero
    var heroOnlineReady: String { t("在线 · 就绪", "Online · Ready") }
    var heroOffline: String { t("离线", "Offline") }
    var heroEditButton: String { t("编辑", "Edit") }
    var heroBlankHostHint: String { t("点击编辑填写主机局域网 IP", "Click Edit to enter host LAN IP") }
    var heroConnectButton: String { t("连接并串流", "Connect & Stream") }
    var heroWakeButton: String { t("唤醒 WOL", "Wake WOL") }
    var heroPowerButton: String { t("电源", "Power") }

    // Card Section Headers
    var cardVideoNetwork: String { t("视频与网络设置", "Video & Network") }
    var cardDisplayAudio: String { t("显示与音频", "Display & Audio") }
    var cardPeripherals: String { t("外设与操控", "Peripherals & Input") }

    // Video & Network Controls
    var labelFecShort: String { t("FEC 冗余", "FEC Redundancy") }
    var fecTooltip: String {
        t("前向纠错抗丢包冗余（推荐 10%，局域网极稳可关闭）",
          "Forward Error Correction redundancy (10% recommended; turn off on lossless LAN)")
    }
    var fecSegOff: String { t("关闭", "Off") }

    // Concise Switch Labels & Subtitles
    var switchHdrTitle: String { t("10-bit HDR (EDR)", "10-bit HDR (EDR)") }
    var switchHdrSubtitle: String { t("HEVC Main10 + Metal XDR", "HEVC Main10 + Metal XDR") }
    var switchVddTitle: String { t("虚拟显示器", "Virtual Display") }
    var switchVddSubtitle: String { t("连接时独占虚拟主屏", "Exclusive virtual primary on connect") }
    var switchKeepVddTitle: String { t("保留虚拟屏 (5 分钟)", "Keep Virtual Display (5 min)") }
    var switchKeepVddSubtitle: String { t("断开后保留以快速重连", "Stay active for fast reconnect") }
    var switchMuteHostTitle: String { t("静音被控端", "Mute Host Audio") }
    var switchMuteHostSubtitle: String { t("虚拟声卡输出，断开自动恢复", "Virtual audio route, auto-restores") }
    var switchGamepadTitle: String { t("手柄透传", "Gamepad Passthrough") }
    var switchGamepadSubtitle: String { t("支持 Xbox / PlayStation + 震动", "Xbox / PlayStation + rumble") }
    var switchAutoMouseTitle: String { t("自动锁定鼠标", "Auto Mouse Lock") }
    var switchAutoMouseSubtitle: String { t("3D / FPS 游戏相对视角控制", "Relative camera capture for 3D / FPS") }
    var switchSwapCmdCtrlTitle: String { t("互换 ⌘ 与 ⌃", "Swap ⌘ & ⌃") }
    var switchSwapCmdCtrlSubtitle: String { t("⌘ → Ctrl，⌃ → Win", "⌘ → Ctrl, ⌃ → Win") }

    // Edit Host Sheet
    var editorTitleEdit: String { t("编辑主机信息", "Edit Host") }
    var editorTitleAdd: String { t("添加主机", "Add Host") }
    var editorSubtitle: String {
        t("修改设备备注、局域网地址与远程唤醒配置",
          "Configure device nickname, LAN address, and Wake-on-LAN")
    }
    var editorOptionalBadge: String { t("可选", "Optional") }
    var editorHostLabel: String { t("主机地址 (IP / Hostname)", "Host Address (IP / Hostname)") }
    var editorPortHint: String { t("默认连接端口 TCP 48990 · UDP 48991", "Default ports: TCP 48990 · UDP 48991") }
    var editorMacHint: String {
        t("用于局域网唤醒 (WOL)，首次连接成功后将自动获取",
          "Used for Wake-on-LAN (WOL); auto-filled on first connect")
    }
    var editorMacInvalidHint: String {
        t("MAC 格式无效（示例：AA:BB:CC:DD:EE:FF）",
          "Invalid MAC format (e.g. AA:BB:CC:DD:EE:FF)")
    }
    var editorShortcutHint: String { t("Esc 取消 · ⌘↵ 保存", "Esc Cancel · ⌘↵ Save") }
    var editorSaveButton: String { t("保存更改", "Save Changes") }

    // Smart Bitrate Recommendation
    var bitrateAutoBadge: String { t("自动", "Auto") }
    var bitrateRestoreAutoPill: String { t("恢复自动", "Auto") }
    func bitrateRecommendedPill(_ mbps: Int) -> String {
        isChinese ? "推荐 \(mbps)M" : "Rec \(mbps)M"
    }

    // Global Settings Sheet
    var topBarGlobalSettings: String { t("全局设置", "Settings") }
    var globalSettingsTooltip: String { t("打开应用全局设置 (⌘,)", "Open Global Settings (⌘,)") }
    var globalSettingsTitle: String { t("全局设置", "Global Settings") }
    var globalSettingsSubtitle: String {
        t("跨设备生效的应用偏好，更改后立即自动保存",
          "App-wide preferences shared across all devices, saved automatically")
    }
    var globalSectionGeneral: String { t("通用", "GENERAL") }
    var globalSectionDisplay: String { t("串流显示", "STREAM DISPLAY") }
    var globalLanguageLabel: String { t("界面语言", "Language") }
    var globalLanguageAuto: String { t("跟随系统", "Auto") }
    var globalThemeLabel: String { t("外观主题", "Appearance") }
    var globalThemeSystem: String { t("跟随系统", "System") }
    var globalThemeLight: String { t("浅色", "Light") }
    var globalThemeDark: String { t("深色", "Dark") }
    var globalClipboardTitle: String { t("双向剪贴板同步", "Bidirectional Clipboard Sync") }
    var globalClipboardSubtitle: String {
        t("在 macOS 与 Windows 之间自动同步复制的文本",
          "Sync copied text between macOS and Windows")
    }
    var globalShowHudTitle: String { t("显示左上角性能角标", "Show Performance Pill") }
    var globalShowHudSubtitle: String {
        t("悬浮显示帧率、延迟与码率（快捷键 ⌥⌘O）",
          "Live FPS, latency, and bitrate pill (⌥⌘O)")
    }
    var globalAutoFullScreenTitle: String { t("连接后自动全屏", "Auto Full Screen on Connect") }
    var globalAutoFullScreenSubtitle: String {
        t("建立串流后自动进入独立全屏空间",
          "Enter native full screen automatically when connected")
    }
    var globalPreserveAspectTitle: String { t("保持画面比例", "Preserve Aspect Ratio") }
    var globalPreserveAspectSubtitle: String {
        t("窗口比例不同时居中加黑边，不拉伸变形",
          "Center video with letterbox bars instead of stretching")
    }
    var globalTripleBufferingTitle: String { t("Metal 三缓冲平滑", "Metal Triple Buffering") }
    var globalTripleBufferingSubtitle: String {
        t("缓解个别显示器画面微抖，可能略微增加延迟",
          "Smoother pacing on some displays; may add slight latency")
    }
    var globalSettingsDone: String { t("完成", "Done") }
}

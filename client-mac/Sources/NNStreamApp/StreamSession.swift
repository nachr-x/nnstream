import Combine
import Foundation
@preconcurrency import NNStreamCoreBridge

enum ResolutionPreset: String, CaseIterable, Identifiable {
    case xdr5K = "5K (5120×2880)"
    case uhd4K = "4K (3840×2160)"
    case qhd2K = "2K (2560×1440)"
    case fhd1080p = "1080p (1920×1080)"
    case custom = "自定义分辨率"

    var id: String { rawValue }

    func displayName(l10n: L10n) -> String {
        switch self {
        case .custom:
            return l10n.presetCustom
        default:
            return rawValue
        }
    }

    var storageKey: String {
        switch self {
        case .xdr5K: return "5k"
        case .uhd4K: return "4k"
        case .qhd2K: return "2k"
        case .fhd1080p: return "1080p"
        case .custom: return "custom"
        }
    }

    init?(storageKey: String) {
        switch storageKey {
        case "5k": self = .xdr5K
        case "4k": self = .uhd4K
        case "2k": self = .qhd2K
        case "1080p": self = .fhd1080p
        case "custom": self = .custom
        default:
            if let byRaw = ResolutionPreset(rawValue: storageKey) {
                self = byRaw
            } else {
                return nil
            }
        }
    }

    var dimensions: (UInt16, UInt16)? {
        switch self {
        case .xdr5K: return (5120, 2880)
        case .uhd4K: return (3840, 2160)
        case .qhd2K: return (2560, 1440)
        case .fhd1080p: return (1920, 1080)
        case .custom: return nil
        }
    }
}

private enum PrefsKey {
    static let language = "nn.language"
    static let host = "nn.host"
    static let resolutionPreset = "nn.resolutionPreset"
    static let customWidth = "nn.customWidth"
    static let customHeight = "nn.customHeight"
    static let targetFps = "nn.targetFps"
    static let bitrateMbps = "nn.bitrateMbps"
    static let fecPercent = "nn.fecPercent"
    static let hdrEnabled = "nn.hdrEnabled"
    static let brightnessScale = "nn.brightnessScale"
    static let useVirtualDisplay = "nn.useVirtualDisplay"
    static let keepVirtualDisplayOnDisconnect = "nn.keepVirtualDisplayOnDisconnect"
    static let localCursorEnabled = "nn.localCursorEnabled"
    static let gamepadEnabled = "nn.gamepadEnabled"
    static let swapCommandToCtrl = "nn.swapCommandToCtrl"
    static let showStatsHud = "nn.showStatsHud"
}

@MainActor
final class StreamSession: ObservableObject {
    private static let validFpsOptions: Set<Int> = [30, 60, 90, 120, 144]
    private static let validFecOptions: Set<Int> = [0, 10, 15, 20]

    private var isLoadingPreferences = true

    // Interface language (Auto / English / Simplified Chinese)
    @Published var appLanguage: AppLanguage = .system {
        didSet {
            savePref(appLanguage.rawValue, forKey: PrefsKey.language)
            if !isConnected && (statusMessage == "未连接" || statusMessage == "Disconnected" ||
                                statusMessage == "已断开连接" || statusMessage == "请输入 Windows 局域网 IP" ||
                                statusMessage == "Enter your Windows LAN IP") {
                statusMessage = l10n.statusNotConnected
            }
        }
    }

    var l10n: L10n { L10n(isChinese: appLanguage.isChinese) }

    // Configurable connection & stream parameters
    @Published var hostAddress: String = ""
    @Published var resolutionPreset: ResolutionPreset = .uhd4K {
        didSet { savePref(resolutionPreset.storageKey, forKey: PrefsKey.resolutionPreset) }
    }
    @Published var customWidth: Int = 3840 {
        didSet { savePref(customWidth, forKey: PrefsKey.customWidth) }
    }
    @Published var customHeight: Int = 2160 {
        didSet { savePref(customHeight, forKey: PrefsKey.customHeight) }
    }
    @Published var targetFps: Int = 120 {
        didSet { savePref(targetFps, forKey: PrefsKey.targetFps) }
    }
    @Published var bitrateMbps: Double = 200 {
        didSet { savePref(bitrateMbps, forKey: PrefsKey.bitrateMbps) }
    }
    @Published var fecPercent: Int = 10 {
        didSet { savePref(fecPercent, forKey: PrefsKey.fecPercent) }
    }
    @Published var hdrEnabled: Bool = true {
        didSet { savePref(hdrEnabled, forKey: PrefsKey.hdrEnabled) }
    }
    @Published var brightnessScale: Double = 1.0 {
        didSet { savePref(brightnessScale, forKey: PrefsKey.brightnessScale) }
    }
    @Published var hostSdrWhiteNits: Int = 80
    @Published var useVirtualDisplay: Bool = true {
        didSet { savePref(useVirtualDisplay, forKey: PrefsKey.useVirtualDisplay) }
    }
    @Published var keepVirtualDisplayOnDisconnect: Bool = false {
        didSet { savePref(keepVirtualDisplayOnDisconnect, forKey: PrefsKey.keepVirtualDisplayOnDisconnect) }
    }
    @Published var localCursorEnabled: Bool = true {
        didSet { savePref(localCursorEnabled, forKey: PrefsKey.localCursorEnabled) }
    }
    @Published var gamepadEnabled: Bool = true {
        didSet { savePref(gamepadEnabled, forKey: PrefsKey.gamepadEnabled) }
    }
    @Published var swapCommandToCtrl: Bool = false {
        didSet { savePref(swapCommandToCtrl, forKey: PrefsKey.swapCommandToCtrl) }
    }
    @Published var showStatsHud: Bool = true {
        didSet { savePref(showStatsHud, forKey: PrefsKey.showStatsHud) }
    }

    // Live runtime state
    @Published var isConnected: Bool = false
    @Published var isConnecting: Bool = false
    @Published var relativeMouseActive: Bool = false
    @Published var showStatsPopover: Bool = false
    @Published var pinStatsOverlay: Bool = false
    @Published var statusMessage: String = "未连接"
    @Published var serverGpuName: String = ""
    @Published var stats: NNStreamStatsC = NNStreamStatsC()

    let core = NNStreamClientCore()
    let metalView = MetalStreamNSView(frame: .zero)
    let gamepadManager = GamepadManager()
    let audioPlayer = AudioPlayer()
    let statusBar = StatusBarController()

    private var decoder: VideoDecoder?
    private var statsTimer: Timer?
    private var connectAttemptId: UInt64 = 0
    private var activeSessionHost: String?
    private var activeSessionUsedVirtualDisplay = false
    private var activeSessionKeepVddOnDisconnect = false
    private var warmStandbyHost: String?
    private var warmStandbyExpiresAt: Date?

    var activeStreamUsesVirtualDisplay: Bool {
        isConnected && activeSessionUsedVirtualDisplay
    }

    var activeStreamKeepsVirtualDisplayOnDisconnect: Bool {
        isConnected && activeSessionUsedVirtualDisplay && activeSessionKeepVddOnDisconnect
    }

    var hasPendingWarmVirtualDisplay: Bool {
        guard let host = warmStandbyHost, !host.isEmpty, let expiresAt = warmStandbyExpiresAt else {
            return false
        }
        return Date() < expiresAt
    }

    init() {
        loadPreferences()
        metalView.core = core
        metalView.onRelativeModeChanged = { [weak self] active in
            Task { @MainActor in
                self?.relativeMouseActive = active
            }
        }
        gamepadManager.startMonitoring()
    }

    private func savePref(_ value: Any, forKey key: String) {
        guard !isLoadingPreferences else { return }
        UserDefaults.standard.set(value, forKey: key)
    }

    private func loadPreferences() {
        isLoadingPreferences = true
        defer { isLoadingPreferences = false }

        let defaults = UserDefaults.standard
        if let rawLang = defaults.string(forKey: PrefsKey.language),
           let lang = AppLanguage(rawValue: rawLang) {
            appLanguage = lang
        }
        statusMessage = l10n.statusNotConnected

        hostAddress = defaults.string(forKey: PrefsKey.host) ?? ""

        if let rawPreset = defaults.string(forKey: PrefsKey.resolutionPreset),
           let preset = ResolutionPreset(storageKey: rawPreset) {
            resolutionPreset = preset
        }

        if defaults.object(forKey: PrefsKey.customWidth) != nil {
            customWidth = max(640, min(7680, defaults.integer(forKey: PrefsKey.customWidth)))
        }
        if defaults.object(forKey: PrefsKey.customHeight) != nil {
            customHeight = max(480, min(4320, defaults.integer(forKey: PrefsKey.customHeight)))
        }

        if defaults.object(forKey: PrefsKey.targetFps) != nil {
            let savedFps = defaults.integer(forKey: PrefsKey.targetFps)
            if Self.validFpsOptions.contains(savedFps) {
                targetFps = savedFps
            }
        }

        if defaults.object(forKey: PrefsKey.bitrateMbps) != nil {
            let savedBitrate = defaults.double(forKey: PrefsKey.bitrateMbps)
            let clamped = max(20.0, min(300.0, (savedBitrate / 10.0).rounded() * 10.0))
            bitrateMbps = clamped
        }

        if defaults.object(forKey: PrefsKey.fecPercent) != nil {
            let savedFec = defaults.integer(forKey: PrefsKey.fecPercent)
            if Self.validFecOptions.contains(savedFec) {
                fecPercent = savedFec
            }
        }

        if defaults.object(forKey: PrefsKey.hdrEnabled) != nil {
            hdrEnabled = defaults.bool(forKey: PrefsKey.hdrEnabled)
        }

        if defaults.object(forKey: PrefsKey.brightnessScale) != nil {
            let savedScale = defaults.double(forKey: PrefsKey.brightnessScale)
            let clamped = max(0.7, min(1.5, (savedScale * 20.0).rounded() / 20.0))
            brightnessScale = clamped
        }

        if defaults.object(forKey: PrefsKey.useVirtualDisplay) != nil {
            useVirtualDisplay = defaults.bool(forKey: PrefsKey.useVirtualDisplay)
        }
        if defaults.object(forKey: PrefsKey.keepVirtualDisplayOnDisconnect) != nil {
            keepVirtualDisplayOnDisconnect = defaults.bool(forKey: PrefsKey.keepVirtualDisplayOnDisconnect)
        }
        if defaults.object(forKey: PrefsKey.localCursorEnabled) != nil {
            localCursorEnabled = defaults.bool(forKey: PrefsKey.localCursorEnabled)
        }
        if defaults.object(forKey: PrefsKey.gamepadEnabled) != nil {
            gamepadEnabled = defaults.bool(forKey: PrefsKey.gamepadEnabled)
        }
        if defaults.object(forKey: PrefsKey.swapCommandToCtrl) != nil {
            swapCommandToCtrl = defaults.bool(forKey: PrefsKey.swapCommandToCtrl)
        }
        if defaults.object(forKey: PrefsKey.showStatsHud) != nil {
            showStatsHud = defaults.bool(forKey: PrefsKey.showStatsHud)
        }
    }

    var effectiveDimensions: (UInt16, UInt16) {
        if let preset = resolutionPreset.dimensions {
            return preset
        }
        let w = UInt16(clamping: max(640, min(7680, customWidth)))
        let h = UInt16(clamping: max(480, min(4320, customHeight)))
        return (w, h)
    }

    var activeModeSummary: String {
        let (w, h) = effectiveDimensions
        let hdrTag = hdrEnabled ? "10-bit HDR" : "8-bit SDR"
        return "\(w)×\(h) · \(targetFps)Hz · \(hdrTag)"
    }

    var hasActiveFrameLatency: Bool {
        stats.fps > 0 && (stats.hostEncodeMs > 0 || stats.decodeMs > 0)
    }

    /// Estimated one-way end-to-end streaming pipeline latency: capture+encode + (RTT/2) + decode.
    var estimatedTotalLatencyMs: Double {
        if hasActiveFrameLatency {
            return stats.hostEncodeMs + (stats.rttMs * 0.5) + stats.decodeMs
        }
        return stats.rttMs
    }

    var formattedTotalLatency: String {
        String(format: "%.1f ms", estimatedTotalLatencyMs)
    }

    func buildConfigC() -> NNStreamConfigC {
        let (w, h) = effectiveDimensions
        return NNStreamConfigC(
            width: w,
            height: h,
            fps: UInt16(clamping: targetFps),
            fecPercent: UInt16(clamping: fecPercent),
            bitrateKbps: UInt32(bitrateMbps * 1000.0),
            hdrEnabled: hdrEnabled,
            useVirtualDisplay: useVirtualDisplay,
            keepVirtualDisplayOnDisconnect: keepVirtualDisplayOnDisconnect,
            localCursorEnabled: localCursorEnabled,
            audioEnabled: true,
            gamepadEnabled: gamepadEnabled
        )
    }

    func connect() {
        guard !isConnecting && !isConnected else { return }
        let targetHost = hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetHost.isEmpty else {
            statusMessage = l10n.statusEnterHostIp
            return
        }
        hostAddress = targetHost
        UserDefaults.standard.set(targetHost, forKey: PrefsKey.host)
        metalView.swapCommandToCtrl = swapCommandToCtrl
        warmStandbyHost = nil
        warmStandbyExpiresAt = nil
        isConnecting = true
        connectAttemptId &+= 1
        let attemptId = connectAttemptId
        statusMessage = l10n.statusConnecting(targetHost)
        let (reqW, reqH) = effectiveDimensions
        let reqFps = targetFps
        let reqBitrate = Int(bitrateMbps)
        let configC = buildConfigC()
        ClientLogger.shared.info(
            "Connecting to \(targetHost):48990 (mode=\(reqW)x\(reqH)@\(reqFps)Hz bitrate=\(reqBitrate)Mbps fec=\(fecPercent)% hdr=\(hdrEnabled) vdd=\(useVirtualDisplay)/keep=\(keepVirtualDisplayOnDisconnect))"
        )

        let view = metalView
        let clientCore = core
        decoder = VideoDecoder(
            onFrame: { pixelBuffer, isHdr10, decodeMs, frameBytes, hostEncodeMs in
                view.enqueueFrame(pixelBuffer, isHdr10: isHdr10)
                clientCore.recordDecodedFrameBytes(UInt(frameBytes), decodeMs: decodeMs, hostEncodeMs: hostEncodeMs)
            },
            onRequestIdr: {
                clientCore.requestIdr()
            }
        )

        core.onVideoFrame = { [weak self] _, data, _, hostEncodeMs, isIdr, isHdr10 in
            self?.decoder?.decodeAnnexB(data, isIdr: isIdr, isHdr10: isHdr10, hostEncodeMs: hostEncodeMs)
        }

        core.onAudioFrame = { [weak self] pcmData, _, _, format in
            if format == 2 { // Lossless PCM16
                self?.audioPlayer.enqueuePCM16(pcmData)
            }
        }

        core.onCursorShape = { [weak self] visible, hasBitmap, w, h, hx, hy, bgra in
            self?.metalView.applyRemoteCursor(
                visible: visible,
                hasBitmap: hasBitmap,
                width: w,
                height: h,
                hotspotX: hx,
                hotspotY: hy,
                bgraData: bgra
            )
        }

        core.onGamepadRumble = { [weak self] idx, large, small in
            self?.gamepadManager.handleRumble(controllerIndex: idx, largeMotor: large, smallMotor: small)
        }

        core.onDisplayColorInfo = { [weak self] sdrWhiteNits, _, _ in
            Task { @MainActor in
                guard let self = self else { return }
                if self.hostSdrWhiteNits != Int(sdrWhiteNits) {
                    ClientLogger.shared.info("Host SDR white level synced: \(sdrWhiteNits) nits")
                }
                self.hostSdrWhiteNits = Int(sdrWhiteNits)
                self.metalView.updateColorCalibration(
                    sdrWhiteNits: Float(sdrWhiteNits),
                    brightnessScale: Float(self.brightnessScale)
                )
            }
        }

        metalView.updateColorCalibration(
            sdrWhiteNits: Float(hostSdrWhiteNits),
            brightnessScale: Float(brightnessScale)
        )

        core.onDisconnected = { [weak self] reason in
            Task { @MainActor in
                self?.cleanupAfterDisconnect(message: reason)
            }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var connectError: Error?
            do {
                try clientCore.connect(
                    toHost: targetHost,
                    controlPort: 48990,
                    mediaPort: 48991,
                    config: configC
                )
            } catch {
                connectError = error
            }

            Task { @MainActor [weak self] in
                guard let self = self else {
                    if connectError == nil {
                        clientCore.disconnect()
                    }
                    return
                }
                guard self.connectAttemptId == attemptId else {
                    if connectError == nil {
                        clientCore.disconnect()
                    }
                    return
                }

                self.isConnecting = false
                if let error = connectError {
                    ClientLogger.shared.error("Connect failed: \(error.localizedDescription)")
                    self.statusMessage = error.localizedDescription
                    self.decoder?.invalidate()
                    self.decoder = nil
                    return
                }

                self.audioPlayer.start(sampleRate: 48000, channels: 2)
                self.gamepadManager.attach(core: self.core, enabled: self.gamepadEnabled)
                self.activeSessionHost = targetHost
                self.activeSessionUsedVirtualDisplay =
                    configC.useVirtualDisplay && self.core.serverCapabilities.hasVirtualDisplayDriver
                self.activeSessionKeepVddOnDisconnect =
                    configC.useVirtualDisplay && configC.keepVirtualDisplayOnDisconnect
                self.isConnected = true
                self.serverGpuName = self.core.serverGpuName
                ClientLogger.shared.info("Connected to host GPU='\(self.serverGpuName)' (\(reqW)x\(reqH)@\(reqFps)Hz \(reqBitrate)Mbps)")
                self.statusMessage = self.l10n.statusConnected(
                    gpu: self.serverGpuName,
                    width: reqW,
                    height: reqH,
                    fps: reqFps,
                    bitrateMbps: reqBitrate
                )

                self.statsTimer?.invalidate()
                self.statsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self = self, self.isConnected else { return }
                        self.stats = self.core.statsSnapshot()
                    }
                }
            }
        }
    }

    func applyLiveConfig() {
        metalView.swapCommandToCtrl = swapCommandToCtrl
        gamepadManager.setEnabled(gamepadEnabled)
        if isConnected {
            activeSessionKeepVddOnDisconnect = useVirtualDisplay && keepVirtualDisplayOnDisconnect
            core.updateConfig(buildConfigC())
        }
    }

    func disconnect(forceRestoreDisplay: Bool = false) {
        connectAttemptId &+= 1
        isConnecting = false
        metalView.releaseAllPressedKeys()
        core.disconnect(withForceRestoreDisplay: forceRestoreDisplay)
        cleanupAfterDisconnect(message: l10n.statusDisconnected, forceRestoreDisplay: forceRestoreDisplay)
    }

    func forceRestoreWarmVirtualDisplayIfNeeded(completion: @escaping @MainActor () -> Void) {
        guard hasPendingWarmVirtualDisplay, let host = warmStandbyHost else {
            warmStandbyHost = nil
            warmStandbyExpiresAt = nil
            completion()
            return
        }
        warmStandbyHost = nil
        warmStandbyExpiresAt = nil

        DispatchQueue.global(qos: .userInitiated).async {
            let ok = NNStreamClientCore.sendForceRestoreDisplay(toHost: host, controlPort: 48990, timeoutMs: 1000)
            ClientLogger.shared.info("Sent immediate virtual display restore on quit to \(host): \(ok ? "ok" : "failed")")
            Task { @MainActor in
                completion()
            }
        }
    }

    private func cleanupAfterDisconnect(message: String, forceRestoreDisplay: Bool = false) {
        let wasConnected = isConnected
        if wasConnected {
            ClientLogger.shared.info("Session ended: \(message)")
        }
        if forceRestoreDisplay {
            warmStandbyHost = nil
            warmStandbyExpiresAt = nil
        } else if wasConnected && activeSessionUsedVirtualDisplay && activeSessionKeepVddOnDisconnect {
            warmStandbyHost = activeSessionHost
            warmStandbyExpiresAt = Date().addingTimeInterval(5 * 60)
        } else if wasConnected {
            warmStandbyHost = nil
            warmStandbyExpiresAt = nil
        }
        activeSessionHost = nil
        activeSessionUsedVirtualDisplay = false
        activeSessionKeepVddOnDisconnect = false

        statsTimer?.invalidate()
        statsTimer = nil
        metalView.releaseAllPressedKeys()
        metalView.resetCursorState()
        audioPlayer.stop()
        gamepadManager.detach()
        decoder?.invalidate()
        decoder = nil
        isConnected = false
        showStatsPopover = false
        pinStatsOverlay = false
        statusMessage = message
    }
}

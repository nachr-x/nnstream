import AppKit
import Combine
import Foundation
@preconcurrency import NNStreamCoreBridge

enum ResolutionPreset: String, CaseIterable, Identifiable {
    case matchDisplay = "匹配当前屏幕"
    case xdr5K = "5K (5120×2880)"
    case uhd4K = "4K (3840×2160)"
    case qhd2K = "2K (2560×1440)"
    case fhd1080p = "1080p (1920×1080)"
    case custom = "自定义分辨率"

    var id: String { rawValue }

    func displayName(l10n: L10n) -> String {
        switch self {
        case .matchDisplay:
            return l10n.presetMatchDisplay
        case .custom:
            return l10n.presetCustom
        default:
            return rawValue
        }
    }

    func displayName(l10n: L10n, matchedWidth: UInt16, matchedHeight: UInt16) -> String {
        switch self {
        case .matchDisplay:
            return l10n.presetMatchDisplayWithSize(width: matchedWidth, height: matchedHeight)
        default:
            return displayName(l10n: l10n)
        }
    }

    var storageKey: String {
        switch self {
        case .matchDisplay: return "match_display"
        case .xdr5K: return "5k"
        case .uhd4K: return "4k"
        case .qhd2K: return "2k"
        case .fhd1080p: return "1080p"
        case .custom: return "custom"
        }
    }

    init?(storageKey: String) {
        switch storageKey {
        case "match_display": self = .matchDisplay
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
        case .matchDisplay: return nil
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
    static let appearance = "nn.appearance"
    static let showStatsHud = "nn.showStatsHud"
    static let pinStatsOverlay = "nn.pinStatsOverlay"
    static let autoFullScreenOnConnect = "nn.autoFullScreenOnConnect"
    static let preserveAspectRatio = "nn.preserveAspectRatio"
    static let framePacingEnabled = "nn.framePacingEnabled"
    static let clipboardSyncEnabled = "nn.clipboardSyncEnabled"
    static let devices = "nn.devices"
    static let selectedDeviceId = "nn.selectedDeviceId"

    // Legacy flat keys migrated once into the first DeviceProfile.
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
    static let gamepadEnabled = "nn.gamepadEnabled"
    static let swapCommandToCtrl = "nn.swapCommandToCtrl"
}

enum WakePhase: Equatable {
    case idle
    case sending
    case waitingForHost(elapsedSeconds: Int)
    case hostNetworkAlive(elapsedSeconds: Int)
    case online(elapsedSeconds: Int)
    case sentNoHost
    case timeoutOffline(totalSeconds: Int)
    case timeoutServiceClosed(totalSeconds: Int)
    case failed(String)

    var isInProgress: Bool {
        switch self {
        case .sending, .waitingForHost, .hostNetworkAlive:
            return true
        default:
            return false
        }
    }
}

enum DevicePresence: Equatable {
    case unknown
    case online
    case offline
}

@MainActor
final class StreamSession: ObservableObject {
    private var isLoadingPreferences = true
    private var isSwitchingDevice = false
    private var isBatchUpdatingProfile = false

    // Saved devices (persisted as JSON in UserDefaults)
    @Published var devices: [DeviceProfile] = []
    @Published var selectedDeviceId: UUID = UUID()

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

    // Appearance theme (System / Light / Dark)
    @Published var appTheme: AppTheme = .system {
        didSet {
            savePref(appTheme.rawValue, forKey: PrefsKey.appearance)
            applyAppearance()
        }
    }

    func applyAppearance() {
        NSApp?.appearance = appTheme.nsAppearance
    }

    var l10n: L10n { L10n(isChinese: appLanguage.isChinese) }

    // Configurable per-device connection & stream parameters
    @Published var deviceName: String = "" {
        didSet { syncCurrentDeviceFromSession() }
    }
    @Published var hostAddress: String = "" {
        didSet { syncCurrentDeviceFromSession() }
    }
    @Published var macAddress: String = "" {
        didSet { syncCurrentDeviceFromSession() }
    }
    @Published var resolutionPreset: ResolutionPreset = .uhd4K {
        didSet { handleVideoModeSettingChanged() }
    }
    @Published var customWidth: Int = 3840 {
        didSet { handleVideoModeSettingChanged() }
    }
    @Published var customHeight: Int = 2160 {
        didSet { handleVideoModeSettingChanged() }
    }
    @Published var targetFps: Int = 120 {
        didSet { handleVideoModeSettingChanged() }
    }
    @Published var bitrateMbps: Double = 200 {
        didSet { syncCurrentDeviceFromSession() }
    }
    @Published var isBitrateAuto: Bool = true {
        didSet { syncCurrentDeviceFromSession() }
    }
    @Published var fecPercent: Int = 10 {
        didSet { syncCurrentDeviceFromSession() }
    }
    @Published var hdrEnabled: Bool = true {
        didSet { handleVideoModeSettingChanged() }
    }
    @Published var brightnessScale: Double = 1.0 {
        didSet { syncCurrentDeviceFromSession() }
    }
    @Published var hostSdrWhiteNits: Int = 80
    @Published var useVirtualDisplay: Bool = true {
        didSet { syncCurrentDeviceFromSession() }
    }
    @Published var keepVirtualDisplayOnDisconnect: Bool = false {
        didSet { syncCurrentDeviceFromSession() }
    }
    @Published var muteHostAudio: Bool = true {
        didSet { syncCurrentDeviceFromSession() }
    }
    @Published var gamepadEnabled: Bool = true {
        didSet { syncCurrentDeviceFromSession() }
    }
    @Published var swapCommandToCtrl: Bool = false {
        didSet { syncCurrentDeviceFromSession() }
    }
    @Published var autoRelativeMouseEnabled: Bool = true {
        didSet {
            syncCurrentDeviceFromSession()
            metalView.autoRelativeMouseEnabled = autoRelativeMouseEnabled
        }
    }
    @Published var clipboardSyncEnabled: Bool = true {
        didSet { savePref(clipboardSyncEnabled, forKey: PrefsKey.clipboardSyncEnabled) }
    }
    @Published var showStatsHud: Bool = true {
        didSet {
            savePref(showStatsHud, forKey: PrefsKey.showStatsHud)
            if !showStatsHud {
                if showStatsPopover {
                    showStatsPopover = false
                }
            } else if isConnected && pinStatsOverlay && !showStatsPopover {
                showStatsPopover = true
            }
        }
    }
    @Published var autoFullScreenOnConnect: Bool = false {
        didSet { savePref(autoFullScreenOnConnect, forKey: PrefsKey.autoFullScreenOnConnect) }
    }
    @Published var preserveAspectRatio: Bool = true {
        didSet {
            savePref(preserveAspectRatio, forKey: PrefsKey.preserveAspectRatio)
            metalView.setPreserveAspectRatio(preserveAspectRatio)
        }
    }
    @Published var framePacingEnabled: Bool = true {
        didSet {
            savePref(framePacingEnabled, forKey: PrefsKey.framePacingEnabled)
            metalView.setFramePacingEnabled(framePacingEnabled)
        }
    }
    @Published private(set) var matchedDisplayWidth: UInt16 = 3840
    @Published private(set) var matchedDisplayHeight: UInt16 = 2160

    // Live runtime state
    @Published var isConnected: Bool = false
    @Published var isConnecting: Bool = false
    @Published var isFullScreen: Bool = false
    @Published var isTransitioningToHome: Bool = false
    @Published var hostSupportsClipboardText: Bool = false
    @Published var hostHasVirtualAudio: Bool = false
    @Published var wakePhasesByDevice: [UUID: WakePhase] = [:]
    @Published var devicePresenceByDevice: [UUID: DevicePresence] = [:]
    @Published var deviceNetworkTierByDevice: [UUID: StreamNetworkTier] = [:]
    @Published var pendingPowerActionByDevice: [UUID: NNPowerAction] = [:]
    @Published var relativeMouseActive: Bool = false
    @Published var showStatsPopover: Bool = false
    @Published var pinStatsOverlay: Bool = false {
        didSet { savePref(pinStatsOverlay, forKey: PrefsKey.pinStatsOverlay) }
    }
    @Published var statusMessage: String = "未连接"
    @Published var serverGpuName: String = ""
    @Published var stats: NNStreamStatsC = NNStreamStatsC()

    let core = NNStreamClientCore()
    let metalView = MetalStreamNSView(frame: .zero)
    let gamepadManager = GamepadManager()
    let audioPlayer = AudioPlayer()
    let statusBar = StatusBarController()
    let hostEditor = HostEditorController()
    let globalSettings = GlobalSettingsController()
    let clipboardSync = ClipboardSyncManager()

    private var decoder: VideoDecoder?
    private let connectionLifecycleQueue = DispatchQueue(
        label: "nnstream.connection.lifecycle",
        qos: .userInitiated
    )
    private var statsTimer: Timer?
    private var connectAttemptId: UInt64 = 0
    private var wakeAttemptIdsByDevice: [UUID: UInt64] = [:]
    private var wakeTasksByDevice: [UUID: Task<Void, Never>] = [:]
    private var deviceNetworkInfoByDevice: [UUID: DeviceNetworkInfo] = [:]
    private var presenceMissCountByDevice: [UUID: Int] = [:]
    private var presenceTask: Task<Void, Never>?
    private var presenceGeneration: UInt64 = 0
    private var isAppForegroundActive: Bool = true
    private var hostEditRefreshTask: Task<Void, Never>?
    private var activeSessionHost: String?
    private var activeSessionDeviceName: String = ""
    private var activeSessionUsedVirtualDisplay = false
    private var activeSessionKeepVddOnDisconnect = false
    private var warmStandbyHost: String?
    private var warmStandbyExpiresAt: Date?

    var selectedDevice: DeviceProfile? {
        devices.first(where: { $0.id == selectedDeviceId })
    }

    var selectedNetworkTier: StreamNetworkTier {
        deviceNetworkTierByDevice[selectedDeviceId]
            ?? StreamNetworkTier.classify(
                host: hostAddress.trimmingCharacters(in: .whitespacesAndNewlines),
                routeKind: .unknown,
                minRttMs: nil
            )
    }

    var recommendedBitrateMbps: Double {
        let (w, h) = effectiveDimensions
        return DeviceProfile.recommendedBitrateMbps(
            width: Int(w),
            height: Int(h),
            fps: targetFps,
            hdrEnabled: hdrEnabled,
            tier: selectedNetworkTier
        )
    }

    private func handleVideoModeSettingChanged() {
        guard !isLoadingPreferences && !isSwitchingDevice && !isBatchUpdatingProfile else { return }
        isBatchUpdatingProfile = true
        applyRecommendedBitrateIfAuto()
        isBatchUpdatingProfile = false
        syncCurrentDeviceFromSession()
    }

    func applyRecommendedBitrateIfAuto() {
        guard !isLoadingPreferences && !isSwitchingDevice && isBitrateAuto else { return }
        let target = recommendedBitrateMbps
        if bitrateMbps != target {
            bitrateMbps = target
        }
    }

    func setUserBitrateMbps(_ newValue: Double) {
        let snapped = max(20.0, min(300.0, (newValue / 10.0).rounded() * 10.0))
        isBatchUpdatingProfile = true
        if isBitrateAuto {
            isBitrateAuto = false
        }
        if bitrateMbps != snapped {
            bitrateMbps = snapped
        }
        isBatchUpdatingProfile = false
        syncCurrentDeviceFromSession()
    }

    func enableAutoBitrate() {
        isBatchUpdatingProfile = true
        isBitrateAuto = true
        applyRecommendedBitrateIfAuto()
        isBatchUpdatingProfile = false
        syncCurrentDeviceFromSession()
    }

    func wakePhase(for deviceId: UUID) -> WakePhase {
        wakePhasesByDevice[deviceId] ?? .idle
    }

    func devicePresence(for deviceId: UUID) -> DevicePresence {
        devicePresenceByDevice[deviceId] ?? .unknown
    }

    func pendingPowerAction(for id: UUID) -> NNPowerAction? {
        pendingPowerActionByDevice[id]
    }

    func hasPendingPowerAction(for id: UUID) -> Bool {
        pendingPowerActionByDevice[id] != nil
    }

    var visibleWakePhaseForSelectedDevice: WakePhase {
        wakePhase(for: selectedDeviceId)
    }

    var isWakingSelectedDevice: Bool {
        visibleWakePhaseForSelectedDevice.isInProgress
    }

    var hasNonIdleStatusMessage: Bool {
        if isConnecting || !pendingPowerActionByDevice.isEmpty {
            return true
        }
        let trimmed = statusMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let idleMessages: Set<String> = ["未连接", "Disconnected", "已断开连接"]
        return !idleMessages.contains(trimmed)
    }

    var activeSessionDisplayName: String {
        activeSessionDeviceName.isEmpty ? (activeSessionHost ?? hostAddress) : activeSessionDeviceName
    }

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

    static func resolveMatchedDisplayDimensions(for targetScreen: NSScreen?) -> (UInt16, UInt16) {
        guard let screen = targetScreen ?? NSScreen.main ?? NSScreen.screens.first else {
            return (3840, 2160)
        }
        let frameW = max(1.0, Double(screen.frame.width))
        let frameH = max(1.0, Double(screen.frame.height))
        let scale = max(1.0, Double(screen.backingScaleFactor))
        var pixelW = frameW * scale
        var pixelH = frameH * scale

        if let displayNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            let displayID = CGDirectDisplayID(displayNumber.uint32Value)
            let isLandscape = frameW >= frameH
            let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
            if let modes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode] {
                let kDisplayModeNativeFlag: UInt32 = 0x02000000
                let bestNative = modes
                    .filter { mode in
                        (mode.ioFlags & kDisplayModeNativeFlag) != 0 &&
                        mode.pixelWidth >= 640 &&
                        mode.pixelHeight >= 480 &&
                        ((mode.pixelWidth >= mode.pixelHeight) == isLandscape)
                    }
                    .max { a, b in
                        (a.pixelWidth * a.pixelHeight) < (b.pixelWidth * b.pixelHeight)
                    }
                if let best = bestNative {
                    pixelW = Double(best.pixelWidth)
                    pixelH = Double(best.pixelHeight)
                } else if let cur = CGDisplayCopyDisplayMode(displayID),
                          cur.pixelWidth >= 640, cur.pixelHeight >= 480 {
                    pixelW = Double(cur.pixelWidth)
                    pixelH = Double(cur.pixelHeight)
                }
            } else if let cur = CGDisplayCopyDisplayMode(displayID),
                      cur.pixelWidth >= 640, cur.pixelHeight >= 480 {
                pixelW = Double(cur.pixelWidth)
                pixelH = Double(cur.pixelHeight)
            }
        }

        let safeTopPt = max(0.0, Double(screen.safeAreaInsets.top))
        if safeTopPt > 0.0 && frameH > safeTopPt {
            pixelH = (pixelH * ((frameH - safeTopPt) / frameH)).rounded()
        }

        let maxW = 5120.0
        let maxH = 2880.0
        if pixelW > maxW || pixelH > maxH {
            let factor = min(maxW / pixelW, maxH / pixelH)
            pixelW *= factor
            pixelH *= factor
        }

        let alignedW = max(640, min(5120, Int(pixelW.rounded()) & ~7))
        let alignedH = max(480, min(2880, Int(pixelH.rounded()) & ~7))
        return (UInt16(alignedW), UInt16(alignedH))
    }

    func refreshMatchedDisplayDimensions(for screen: NSScreen? = nil) {
        let effectiveScreen = screen ?? metalView.window?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let (w, h) = Self.resolveMatchedDisplayDimensions(for: effectiveScreen)
        if w != matchedDisplayWidth || h != matchedDisplayHeight {
            matchedDisplayWidth = w
            matchedDisplayHeight = h
            if resolutionPreset == .matchDisplay && !isLoadingPreferences && !isConnected && !isConnecting {
                handleVideoModeSettingChanged()
            }
        }
    }

    init() {
        refreshMatchedDisplayDimensions()
        loadPreferences()
        metalView.core = core
        metalView.autoRelativeMouseEnabled = autoRelativeMouseEnabled
        metalView.setFramePacingEnabled(framePacingEnabled)
        metalView.setPreserveAspectRatio(preserveAspectRatio)
        metalView.onRelativeModeChanged = { [weak self] active in
            Task { @MainActor in
                self?.relativeMouseActive = active
            }
        }
        gamepadManager.startMonitoring()
        startPresenceMonitoring(immediate: true)
    }

    private func savePref(_ value: Any, forKey key: String) {
        guard !isLoadingPreferences else { return }
        UserDefaults.standard.set(value, forKey: key)
    }

    private func saveDevices() {
        if let data = try? JSONEncoder().encode(devices) {
            UserDefaults.standard.set(data, forKey: PrefsKey.devices)
        }
    }

    private func saveSelectedDeviceId() {
        UserDefaults.standard.set(selectedDeviceId.uuidString, forKey: PrefsKey.selectedDeviceId)
    }

    private func applyDeviceToSession(_ device: DeviceProfile) {
        isSwitchingDevice = true
        defer { isSwitchingDevice = false }

        deviceName = device.name
        hostAddress = device.host
        macAddress = device.macAddress
        resolutionPreset = device.resolutionPreset
        customWidth = device.customWidth
        customHeight = device.customHeight
        targetFps = device.targetFps
        bitrateMbps = device.bitrateMbps
        isBitrateAuto = device.isBitrateAuto
        fecPercent = device.fecPercent
        hdrEnabled = device.hdrEnabled
        brightnessScale = device.brightnessScale
        useVirtualDisplay = device.useVirtualDisplay
        keepVirtualDisplayOnDisconnect = device.keepVirtualDisplayOnDisconnect
        muteHostAudio = device.muteHostAudio
        gamepadEnabled = device.gamepadEnabled
        swapCommandToCtrl = device.swapCommandToCtrl
        autoRelativeMouseEnabled = device.autoRelativeMouseEnabled
    }

    private func syncCurrentDeviceFromSession() {
        guard !isLoadingPreferences && !isSwitchingDevice && !isBatchUpdatingProfile else { return }
        guard let idx = devices.firstIndex(where: { $0.id == selectedDeviceId }) else { return }

        let current = devices[idx]
        let updated = DeviceProfile(
            id: current.id,
            name: deviceName,
            host: hostAddress,
            macAddress: macAddress,
            lastGpuName: current.lastGpuName,
            resolutionPresetKey: resolutionPreset.storageKey,
            customWidth: customWidth,
            customHeight: customHeight,
            targetFps: targetFps,
            bitrateMbps: bitrateMbps,
            isBitrateAuto: isBitrateAuto,
            fecPercent: fecPercent,
            hdrEnabled: hdrEnabled,
            brightnessScale: brightnessScale,
            useVirtualDisplay: useVirtualDisplay,
            keepVirtualDisplayOnDisconnect: keepVirtualDisplayOnDisconnect,
            muteHostAudio: muteHostAudio,
            gamepadEnabled: gamepadEnabled,
            swapCommandToCtrl: swapCommandToCtrl,
            autoRelativeMouseEnabled: autoRelativeMouseEnabled
        )
        if current != updated {
            let hostChanged = current.trimmedHost != updated.trimmedHost
            devices[idx] = updated
            saveDevices()
            if hostChanged {
                devicePresenceByDevice.removeValue(forKey: current.id)
                deviceNetworkInfoByDevice.removeValue(forKey: current.id)
                deviceNetworkTierByDevice.removeValue(forKey: current.id)
                presenceMissCountByDevice.removeValue(forKey: current.id)
                applyRecommendedBitrateIfAuto()
                scheduleHostEditPresenceRefresh()
            }
        }
    }

    private func migrateLegacyDevice(from defaults: UserDefaults) -> DeviceProfile {
        var profile = DeviceProfile.makeDefault()
        profile.host = defaults.string(forKey: PrefsKey.host) ?? ""
        if let rawPreset = defaults.string(forKey: PrefsKey.resolutionPreset),
           let preset = ResolutionPreset(storageKey: rawPreset) {
            profile.resolutionPreset = preset
        }
        if defaults.object(forKey: PrefsKey.customWidth) != nil {
            profile.customWidth = defaults.integer(forKey: PrefsKey.customWidth)
        }
        if defaults.object(forKey: PrefsKey.customHeight) != nil {
            profile.customHeight = defaults.integer(forKey: PrefsKey.customHeight)
        }
        if defaults.object(forKey: PrefsKey.targetFps) != nil {
            profile.targetFps = defaults.integer(forKey: PrefsKey.targetFps)
        }
        if defaults.object(forKey: PrefsKey.bitrateMbps) != nil {
            profile.bitrateMbps = defaults.double(forKey: PrefsKey.bitrateMbps)
            profile.isBitrateAuto = false
        }
        if defaults.object(forKey: PrefsKey.fecPercent) != nil {
            profile.fecPercent = defaults.integer(forKey: PrefsKey.fecPercent)
        }
        if defaults.object(forKey: PrefsKey.hdrEnabled) != nil {
            profile.hdrEnabled = defaults.bool(forKey: PrefsKey.hdrEnabled)
        }
        if defaults.object(forKey: PrefsKey.brightnessScale) != nil {
            profile.brightnessScale = defaults.double(forKey: PrefsKey.brightnessScale)
        }
        if defaults.object(forKey: PrefsKey.useVirtualDisplay) != nil {
            profile.useVirtualDisplay = defaults.bool(forKey: PrefsKey.useVirtualDisplay)
        }
        if defaults.object(forKey: PrefsKey.keepVirtualDisplayOnDisconnect) != nil {
            profile.keepVirtualDisplayOnDisconnect = defaults.bool(forKey: PrefsKey.keepVirtualDisplayOnDisconnect)
        }
        if defaults.object(forKey: PrefsKey.gamepadEnabled) != nil {
            profile.gamepadEnabled = defaults.bool(forKey: PrefsKey.gamepadEnabled)
        }
        if defaults.object(forKey: PrefsKey.swapCommandToCtrl) != nil {
            profile.swapCommandToCtrl = defaults.bool(forKey: PrefsKey.swapCommandToCtrl)
        }
        profile.sanitize()
        return profile
    }

    private func loadPreferences() {
        isLoadingPreferences = true
        defer { isLoadingPreferences = false }

        let defaults = UserDefaults.standard
        if let rawLang = defaults.string(forKey: PrefsKey.language),
           let lang = AppLanguage(rawValue: rawLang) {
            appLanguage = lang
        }
        if let rawTheme = defaults.string(forKey: PrefsKey.appearance),
           let theme = AppTheme(rawValue: rawTheme) {
            appTheme = theme
        }
        applyAppearance()
        statusMessage = l10n.statusNotConnected

        if defaults.object(forKey: PrefsKey.showStatsHud) != nil {
            showStatsHud = defaults.bool(forKey: PrefsKey.showStatsHud)
        }
        if defaults.object(forKey: PrefsKey.pinStatsOverlay) != nil {
            pinStatsOverlay = defaults.bool(forKey: PrefsKey.pinStatsOverlay)
        }
        if defaults.object(forKey: PrefsKey.autoFullScreenOnConnect) != nil {
            autoFullScreenOnConnect = defaults.bool(forKey: PrefsKey.autoFullScreenOnConnect)
        }
        if defaults.object(forKey: PrefsKey.preserveAspectRatio) != nil {
            preserveAspectRatio = defaults.bool(forKey: PrefsKey.preserveAspectRatio)
        }
        if defaults.object(forKey: PrefsKey.framePacingEnabled) != nil {
            framePacingEnabled = defaults.bool(forKey: PrefsKey.framePacingEnabled)
        }
        if defaults.object(forKey: PrefsKey.clipboardSyncEnabled) != nil {
            clipboardSyncEnabled = defaults.bool(forKey: PrefsKey.clipboardSyncEnabled)
        }

        if let data = defaults.data(forKey: PrefsKey.devices),
           let decoded = try? JSONDecoder().decode([DeviceProfile].self, from: data),
           !decoded.isEmpty {
            devices = decoded.map { item in
                var sanitized = item
                sanitized.sanitize()
                return sanitized
            }
        } else {
            let migrated = migrateLegacyDevice(from: defaults)
            devices = [migrated]
            saveDevices()
        }

        if let rawSelected = defaults.string(forKey: PrefsKey.selectedDeviceId),
           let savedId = UUID(uuidString: rawSelected),
           let matched = devices.first(where: { $0.id == savedId }) {
            selectedDeviceId = matched.id
            applyDeviceToSession(matched)
        } else {
            selectedDeviceId = devices[0].id
            saveSelectedDeviceId()
            applyDeviceToSession(devices[0])
        }
    }

    func selectDevice(id: UUID) {
        guard !isConnecting && !isConnected else { return }
        guard selectedDeviceId != id else { return }
        guard let device = devices.first(where: { $0.id == id }) else { return }
        selectedDeviceId = id
        saveSelectedDeviceId()
        applyDeviceToSession(device)
        applyRecommendedBitrateIfAuto()
        statusMessage = l10n.statusNotConnected
    }

    func addDevice() {
        guard !isConnecting && !isConnected else { return }
        let profile = DeviceProfile.makeDefault()
        devices.append(profile)
        selectedDeviceId = profile.id
        applyDeviceToSession(profile)
        saveDevices()
        saveSelectedDeviceId()
        statusMessage = l10n.statusNotConnected
    }

    func duplicateDevice(id: UUID) {
        guard !isConnecting && !isConnected else { return }
        guard let idx = devices.firstIndex(where: { $0.id == id }) else { return }
        var copy = devices[idx]
        copy.id = UUID()
        if !copy.trimmedName.isEmpty {
            copy.name = "\(copy.trimmedName) \(l10n.deviceCopySuffix)"
        }
        devices.insert(copy, at: idx + 1)
        selectedDeviceId = copy.id
        applyDeviceToSession(copy)
        saveDevices()
        saveSelectedDeviceId()
        statusMessage = l10n.statusNotConnected
        if !copy.trimmedHost.isEmpty {
            startPresenceMonitoring(immediate: true)
        }
    }

    func deleteDevice(id: UUID) {
        guard !isConnecting && !isConnected && devices.count > 1 else { return }
        guard let idx = devices.firstIndex(where: { $0.id == id }) else { return }
        stopWakeMonitoring(for: id, clearStatus: true)
        devicePresenceByDevice.removeValue(forKey: id)
        deviceNetworkInfoByDevice.removeValue(forKey: id)
        deviceNetworkTierByDevice.removeValue(forKey: id)
        presenceMissCountByDevice.removeValue(forKey: id)
        devices.remove(at: idx)
        if selectedDeviceId == id {
            let nextIdx = min(idx, devices.count - 1)
            let next = devices[nextIdx]
            selectedDeviceId = next.id
            applyDeviceToSession(next)
            saveSelectedDeviceId()
            statusMessage = l10n.statusNotConnected
        }
        saveDevices()
    }

    func connectDevice(id: UUID) {
        guard !isConnecting && !isConnected else { return }
        if selectedDeviceId != id {
            selectDevice(id: id)
        }
        if !hostAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            connect()
        }
    }

    func stopWakeMonitoring(for deviceId: UUID, clearStatus: Bool = true) {
        wakeAttemptIdsByDevice[deviceId] = (wakeAttemptIdsByDevice[deviceId] ?? 0) &+ 1
        wakeTasksByDevice.removeValue(forKey: deviceId)?.cancel()
        if clearStatus {
            wakePhasesByDevice.removeValue(forKey: deviceId)
        }
    }

    func stopAllWakeMonitoring(clearStatus: Bool = true) {
        let allIds = Set(wakeTasksByDevice.keys).union(wakePhasesByDevice.keys)
        for id in allIds {
            stopWakeMonitoring(for: id, clearStatus: clearStatus)
        }
    }

    func setAppForegroundActive(_ active: Bool) {
        guard isAppForegroundActive != active else { return }
        isAppForegroundActive = active
        if active && !isConnected && !isConnecting {
            startPresenceMonitoring(immediate: true)
        } else {
            stopPresenceMonitoring()
        }
    }

    func stopPresenceMonitoring() {
        presenceGeneration &+= 1
        presenceTask?.cancel()
        presenceTask = nil
        hostEditRefreshTask?.cancel()
        hostEditRefreshTask = nil
    }

    private func scheduleHostEditPresenceRefresh() {
        hostEditRefreshTask?.cancel()
        guard isAppForegroundActive && !isConnected && !isConnecting else { return }
        hostEditRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self = self, !Task.isCancelled else { return }
            guard self.isAppForegroundActive && !self.isConnected && !self.isConnecting else { return }
            self.startPresenceMonitoring(immediate: true)
        }
    }

    func startPresenceMonitoring(immediate: Bool = true) {
        guard isAppForegroundActive && !isConnected && !isConnecting else { return }
        presenceGeneration &+= 1
        let gen = presenceGeneration
        presenceTask?.cancel()

        presenceTask = Task { [weak self] in
            if !immediate {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }

            while !Task.isCancelled {
                guard let self = self,
                      self.presenceGeneration == gen,
                      self.isAppForegroundActive,
                      !self.isConnected,
                      !self.isConnecting else {
                    return
                }

                var targets: [(UUID, String)] = []
                for device in self.devices {
                    let host = device.trimmedHost
                    if host.isEmpty {
                        if self.devicePresenceByDevice[device.id] != nil {
                            self.devicePresenceByDevice.removeValue(forKey: device.id)
                        }
                        self.presenceMissCountByDevice.removeValue(forKey: device.id)
                    } else if !self.wakePhase(for: device.id).isInProgress {
                        targets.append((device.id, host))
                    }
                }

                if !targets.isEmpty {
                    let results: [(UUID, String, NNHostProbeResultC)] = await withTaskGroup(
                        of: (UUID, String, NNHostProbeResultC).self
                    ) { group in
                        for (id, host) in targets {
                            group.addTask {
                                await withCheckedContinuation { continuation in
                                    DispatchQueue.global(qos: .userInitiated).async {
                                        let probe = NNStreamClientCore.probeHostDetails(host, mediaPort: 48991, timeoutMs: 700)
                                        continuation.resume(returning: (id, host, probe))
                                    }
                                }
                            }
                        }
                        var collected: [(UUID, String, NNHostProbeResultC)] = []
                        for await item in group {
                            collected.append(item)
                        }
                        return collected
                    }

                    guard self.presenceGeneration == gen,
                          !Task.isCancelled,
                          self.isAppForegroundActive,
                          !self.isConnected,
                          !self.isConnecting else {
                        return
                    }

                    for (id, probedHost, probe) in results {
                        guard let currentDevice = self.devices.first(where: { $0.id == id }),
                              currentDevice.trimmedHost == probedHost,
                              !self.wakePhase(for: id).isInProgress else {
                            continue
                        }

                        let oldInfo = self.deviceNetworkInfoByDevice[id] ?? DeviceNetworkInfo()
                        var updatedInfo = oldInfo
                        if probe.routeKind != .unknown {
                            updatedInfo.routeKind = probe.routeKind
                        }
                        if probe.resolvedIpv4HostOrder != 0 {
                            updatedInfo.resolvedIpv4HostOrder = probe.resolvedIpv4HostOrder
                        }
                        if probe.status == .serviceReady && probe.rttMs >= 0.0 {
                            updatedInfo.appendRttSample(probe.rttMs)
                        }
                        if updatedInfo != oldInfo {
                            self.deviceNetworkInfoByDevice[id] = updatedInfo
                            let newTier = updatedInfo.tier(forHost: probedHost)
                            if self.deviceNetworkTierByDevice[id] != newTier {
                                self.deviceNetworkTierByDevice[id] = newTier
                            }
                            if id == self.selectedDeviceId && self.isBitrateAuto {
                                self.applyRecommendedBitrateIfAuto()
                            }
                        }

                        if probe.status == .serviceReady {
                            self.presenceMissCountByDevice[id] = 0
                            if self.devicePresenceByDevice[id] != .online {
                                self.devicePresenceByDevice[id] = .online
                            }
                            switch self.wakePhase(for: id) {
                            case .timeoutOffline, .timeoutServiceClosed, .failed:
                                self.wakePhasesByDevice.removeValue(forKey: id)
                            default:
                                break
                            }
                        } else {
                            if self.devicePresenceByDevice[id] == .online {
                                let misses = (self.presenceMissCountByDevice[id] ?? 0) + 1
                                self.presenceMissCountByDevice[id] = misses
                                if misses >= 2 {
                                    self.devicePresenceByDevice[id] = .offline
                                    if case .online = self.wakePhase(for: id) {
                                        self.wakePhasesByDevice.removeValue(forKey: id)
                                    }
                                }
                            } else if self.devicePresenceByDevice[id] != .offline {
                                self.devicePresenceByDevice[id] = .offline
                            }
                        }
                    }
                }

                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    func wakeDevice(id: UUID) {
        guard !isConnecting && !isConnected else { return }
        guard let device = devices.first(where: { $0.id == id }) else { return }
        if selectedDeviceId != id {
            selectDevice(id: id)
        }
        let rawMac = (selectedDeviceId == id) ? macAddress : device.macAddress
        guard let normalizedMac = DeviceProfile.normalizeMacAddress(rawMac) else {
            wakePhasesByDevice[id] = .failed(l10n.wolInvalidMac)
            return
        }
        if selectedDeviceId == id && macAddress != normalizedMac {
            macAddress = normalizedMac
        } else if let idx = devices.firstIndex(where: { $0.id == id }), devices[idx].macAddress != normalizedMac {
            devices[idx].macAddress = normalizedMac
            saveDevices()
        }

        stopWakeMonitoring(for: id, clearStatus: false)
        let attemptId = (wakeAttemptIdsByDevice[id] ?? 0) &+ 1
        wakeAttemptIdsByDevice[id] = attemptId
        wakePhasesByDevice[id] = .sending
        let targetHost = ((selectedDeviceId == id) ? hostAddress : device.host)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let task = Task { [weak self] in
            let sendResult: Result<Void, Error> = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try NNStreamClientCore.sendWakeOnLan(
                            toMac: normalizedMac,
                            hostHint: targetHost.isEmpty ? nil : targetHost
                        )
                        continuation.resume(returning: .success(()))
                    } catch {
                        continuation.resume(returning: .failure(error))
                    }
                }
            }

            guard let self = self,
                  !Task.isCancelled,
                  self.wakeAttemptIdsByDevice[id] == attemptId else { return }

            switch sendResult {
            case .failure(let err):
                ClientLogger.shared.error("WOL send failed for \(normalizedMac): \(err.localizedDescription)")
                self.wakePhasesByDevice[id] = .failed(err.localizedDescription)
                self.wakeTasksByDevice.removeValue(forKey: id)
                return
            case .success:
                ClientLogger.shared.info("Sent WOL magic packet to \(normalizedMac) (hostHint='\(targetHost)')")
            }

            guard !targetHost.isEmpty else {
                self.wakePhasesByDevice[id] = .sentNoHost
                self.wakeTasksByDevice.removeValue(forKey: id)
                return
            }

            let maxDurationSec = 120
            let startTime = Date()
            var sawNetworkAlive = false
            self.wakePhasesByDevice[id] = .waitingForHost(elapsedSeconds: 0)

            while !Task.isCancelled && self.wakeAttemptIdsByDevice[id] == attemptId {
                let probeStatus: NNHostProbeStatus = await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        let status = NNStreamClientCore.probeHost(targetHost, mediaPort: 48991, timeoutMs: 800)
                        continuation.resume(returning: status)
                    }
                }

                guard !Task.isCancelled && self.wakeAttemptIdsByDevice[id] == attemptId else { return }
                let elapsedNow = max(1, Int(Date().timeIntervalSince(startTime).rounded()))

                switch probeStatus {
                case .serviceReady:
                    self.presenceMissCountByDevice[id] = 0
                    self.devicePresenceByDevice[id] = .online
                    self.wakePhasesByDevice[id] = .online(elapsedSeconds: elapsedNow)
                    self.wakeTasksByDevice.removeValue(forKey: id)
                    ClientLogger.shared.info("WOL target \(targetHost) is online and nnStream ready in \(elapsedNow)s")
                    return
                case .networkAlivePortClosed:
                    sawNetworkAlive = true
                    self.wakePhasesByDevice[id] = .hostNetworkAlive(elapsedSeconds: elapsedNow)
                case .unreachable:
                    self.wakePhasesByDevice[id] = sawNetworkAlive
                        ? .hostNetworkAlive(elapsedSeconds: elapsedNow)
                        : .waitingForHost(elapsedSeconds: elapsedNow)
                @unknown default:
                    self.wakePhasesByDevice[id] = sawNetworkAlive
                        ? .hostNetworkAlive(elapsedSeconds: elapsedNow)
                        : .waitingForHost(elapsedSeconds: elapsedNow)
                }

                if Date().timeIntervalSince(startTime) >= Double(maxDurationSec) {
                    if sawNetworkAlive {
                        self.wakePhasesByDevice[id] = .timeoutServiceClosed(totalSeconds: maxDurationSec)
                        ClientLogger.shared.info("WOL monitor timed out after \(maxDurationSec)s: \(targetHost) network alive, UDP 48991 unresponsive")
                    } else {
                        self.wakePhasesByDevice[id] = .timeoutOffline(totalSeconds: maxDurationSec)
                        ClientLogger.shared.info("WOL monitor timed out after \(maxDurationSec)s: \(targetHost) unreachable")
                    }
                    self.wakeTasksByDevice.removeValue(forKey: id)
                    return
                }

                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled && self.wakeAttemptIdsByDevice[id] == attemptId else { return }
                let tickedElapsed = min(maxDurationSec, max(1, Int(Date().timeIntervalSince(startTime).rounded())))
                self.wakePhasesByDevice[id] = sawNetworkAlive
                    ? .hostNetworkAlive(elapsedSeconds: tickedElapsed)
                    : .waitingForHost(elapsedSeconds: tickedElapsed)
            }
        }
        wakeTasksByDevice[id] = task
    }

    func performPowerAction(_ action: NNPowerAction, for id: UUID, onError: ((String) -> Void)? = nil) {
        guard !isConnecting && !isConnected else { return }
        guard pendingPowerActionByDevice[id] == nil else { return }
        guard let device = devices.first(where: { $0.id == id }) else { return }
        let host = ((selectedDeviceId == id) ? hostAddress : device.host)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return }

        stopWakeMonitoring(for: id, clearStatus: true)
        pendingPowerActionByDevice[id] = action
        let isRestart = (action == .restart)
        let actionLabel = isRestart ? "restart" : "shutdown"
        let displayName = device.displayTitle(l10n: l10n)
        statusMessage = isRestart ? l10n.statusRestarting(displayName) : l10n.statusShuttingDown(displayName)
        ClientLogger.shared.info("Sending forced remote \(actionLabel) to \(displayName) (\(host))")

        Task { [weak self] in
            let result: Result<Void, Error> = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try NNStreamClientCore.send(
                            action,
                            toHost: host,
                            controlPort: 48990,
                            force: true,
                            timeoutMs: 2500
                        )
                        continuation.resume(returning: .success(()))
                    } catch {
                        continuation.resume(returning: .failure(error))
                    }
                }
            }

            guard let self = self else { return }
            self.pendingPowerActionByDevice.removeValue(forKey: id)

            switch result {
            case .success:
                if self.warmStandbyHost == host {
                    self.warmStandbyHost = nil
                    self.warmStandbyExpiresAt = nil
                }
                self.presenceMissCountByDevice[id] = 1
                self.statusMessage = isRestart
                    ? self.l10n.statusRestartSent(displayName)
                    : self.l10n.statusShutdownSent(displayName)
                ClientLogger.shared.info("Remote \(actionLabel) accepted by \(displayName) (\(host))")
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard let self = self,
                          self.isAppForegroundActive,
                          !self.isConnected,
                          !self.isConnecting else { return }
                    self.startPresenceMonitoring(immediate: true)
                }
            case .failure(let error):
                let reason = error.localizedDescription
                self.statusMessage = isRestart
                    ? self.l10n.statusRestartFailed(displayName, reason)
                    : self.l10n.statusShutdownFailed(displayName, reason)
                ClientLogger.shared.error("Remote \(actionLabel) failed for \(displayName) (\(host)): \(reason)")
                onError?(reason)
            }
        }
    }

    var effectiveDimensions: (UInt16, UInt16) {
        if resolutionPreset == .matchDisplay {
            return (matchedDisplayWidth, matchedDisplayHeight)
        }
        if let preset = resolutionPreset.dimensions {
            return preset
        }
        // Align custom dimensions down to even numbers for 4:2:0 (NV12 / P010) hardware encoders.
        let w = UInt16(clamping: max(640, min(7680, customWidth)) & ~1)
        let h = UInt16(clamping: max(480, min(4320, customHeight)) & ~1)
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
            localCursorEnabled: true,
            audioEnabled: true,
            muteHostAudio: muteHostAudio,
            gamepadEnabled: gamepadEnabled,
            clipboardSyncEnabled: clipboardSyncEnabled
        )
    }

    func connect() {
        guard !isConnecting && !isConnected else { return }
        let targetHost = hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetHost.isEmpty else {
            statusMessage = l10n.statusEnterHostIp
            return
        }
        let connectingDeviceId = selectedDeviceId
        let connectingDisplayName = selectedDevice?.trimmedName ?? ""
        stopWakeMonitoring(for: connectingDeviceId, clearStatus: true)
        stopPresenceMonitoring()
        hostAddress = targetHost
        metalView.swapCommandToCtrl = swapCommandToCtrl
        metalView.autoRelativeMouseEnabled = autoRelativeMouseEnabled
        metalView.setFramePacingEnabled(framePacingEnabled)
        metalView.setPreserveAspectRatio(preserveAspectRatio)
        if resolutionPreset == .matchDisplay {
            refreshMatchedDisplayDimensions()
        }
        warmStandbyHost = nil
        warmStandbyExpiresAt = nil
        isTransitioningToHome = false
        isConnecting = true
        connectAttemptId &+= 1
        let attemptId = connectAttemptId
        statusMessage = l10n.statusConnecting(targetHost)
        let (reqW, reqH) = effectiveDimensions
        let reqFps = targetFps
        let reqBitrate = Int(bitrateMbps)
        let configC = buildConfigC()
        metalView.startStreaming(targetFps: reqFps)
        ClientLogger.shared.info(
            "Connecting to \(targetHost):48990 (mode=\(reqW)x\(reqH)@\(reqFps)Hz bitrate=\(reqBitrate)Mbps fec=\(fecPercent)% hdr=\(hdrEnabled) vdd=\(useVirtualDisplay)/keep=\(keepVirtualDisplayOnDisconnect) framePacing=\(framePacingEnabled) aspect=\(preserveAspectRatio))"
        )

        let view = metalView
        let clientCore = core
        decoder = VideoDecoder(
            onFrame: { pixelBuffer, isHdr10, decodeMs, frameBytes, hostEncodeMs, captureTsUs in
                view.enqueueFrame(
                    pixelBuffer,
                    isHdr10: isHdr10,
                    captureTsUs: captureTsUs,
                    hostEncodeMs: hostEncodeMs,
                    decodeMs: decodeMs
                )
                clientCore.recordDecodedFrameBytes(UInt(frameBytes), decodeMs: decodeMs, hostEncodeMs: hostEncodeMs)
            },
            onRequestIdr: {
                ClientLogger.shared.warn("[Diag] IDR request: reason=decoder_error")
                clientCore.requestIdr()
            }
        )

        core.onVideoFrame = { [weak self] _, data, captureTsUs, hostEncodeMs, isIdr, isHdr10 in
            self?.decoder?.decodeAnnexB(data, isIdr: isIdr, isHdr10: isHdr10, hostEncodeMs: hostEncodeMs, captureTsUs: captureTsUs)
        }

        core.onAudioFrame = { [weak self] seq, timestampUs, pcmData, _, _, format, isRecovered in
            if format == 2 { // Lossless PCM16
                self?.audioPlayer.enqueuePCM16(
                    pcmData,
                    seq: seq,
                    timestampUs: timestampUs,
                    isRecovered: isRecovered
                )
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

        core.onCursorPosition = { [weak self] normX, normY in
            self?.metalView.applyRemoteCursorPosition(normX: normX, normY: normY)
        }

        core.onGamepadRumble = { [weak self] idx, large, small in
            self?.gamepadManager.handleRumble(controllerIndex: idx, largeMotor: large, smallMotor: small)
        }

        core.onClipboardText = { [weak self] text in
            Task { @MainActor in
                self?.clipboardSync.applyRemoteText(text)
            }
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

        core.onDiagnosticLog = { message in
            ClientLogger.shared.warn(message)
        }

        core.onDisconnected = { [weak self] reason in
            Task { @MainActor in
                guard let self = self, self.connectAttemptId == attemptId else { return }
                self.cleanupAfterDisconnect(message: reason, tearDownMediaSynchronously: false)
            }
        }

        connectionLifecycleQueue.async { [weak self] in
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
                        self.connectionLifecycleQueue.async {
                            clientCore.disconnect()
                        }
                    }
                    return
                }

                self.isConnecting = false
                if let error = connectError {
                    ClientLogger.shared.error("Connect failed: \(error.localizedDescription)")
                    self.statusMessage = error.localizedDescription
                    self.decoder?.invalidate()
                    self.decoder = nil
                    if self.isAppForegroundActive {
                        self.startPresenceMonitoring(immediate: true)
                    }
                    return
                }

                self.audioPlayer.start(sampleRate: 48000, channels: 2)
                self.gamepadManager.attach(core: self.core, enabled: self.gamepadEnabled)
                self.activeSessionHost = targetHost
                self.activeSessionDeviceName = connectingDisplayName
                self.activeSessionUsedVirtualDisplay =
                    configC.useVirtualDisplay && self.core.serverCapabilities.hasVirtualDisplayDriver
                self.activeSessionKeepVddOnDisconnect =
                    configC.useVirtualDisplay && configC.keepVirtualDisplayOnDisconnect
                self.isConnected = true
                self.showStatsPopover = self.showStatsHud && self.pinStatsOverlay
                self.hostSupportsClipboardText = self.core.serverCapabilities.supportsClipboardText
                self.hostHasVirtualAudio = self.core.serverCapabilities.hasVirtualAudioDriver
                if self.hostSupportsClipboardText {
                    self.clipboardSync.start(core: self.core, enabled: self.clipboardSyncEnabled)
                }
                self.presenceMissCountByDevice[connectingDeviceId] = 0
                self.devicePresenceByDevice[connectingDeviceId] = .online
                self.serverGpuName = self.core.serverGpuName
                if let idx = self.devices.firstIndex(where: { $0.id == connectingDeviceId }),
                   self.devices[idx].lastGpuName != self.serverGpuName {
                    self.devices[idx].lastGpuName = self.serverGpuName
                    self.saveDevices()
                }
                if self.devices.contains(where: { $0.id == connectingDeviceId }) {
                    DispatchQueue.global(qos: .utility).async { [weak self] in
                        guard let learnedMac = NNStreamClientCore.lookupArpMac(forHost: targetHost) else {
                            return
                        }
                        Task { @MainActor [weak self] in
                            guard let self = self,
                                  let latestIdx = self.devices.firstIndex(where: { $0.id == connectingDeviceId }),
                                  self.devices[latestIdx].trimmedHost == targetHost,
                                  self.devices[latestIdx].normalizedMacAddress != learnedMac else {
                                return
                            }
                            let previousMac = self.devices[latestIdx].trimmedMacAddress
                            self.devices[latestIdx].macAddress = learnedMac
                            self.saveDevices()
                            if self.selectedDeviceId == connectingDeviceId {
                                self.isSwitchingDevice = true
                                self.macAddress = learnedMac
                                self.isSwitchingDevice = false
                            }
                            if previousMac.isEmpty {
                                ClientLogger.shared.info("Auto-learned MAC address \(learnedMac) for \(targetHost)")
                            } else {
                                ClientLogger.shared.info("Auto-updated MAC address for \(targetHost): \(previousMac) -> \(learnedMac)")
                            }
                        }
                    }
                }
                ClientLogger.shared.info("Connected to host GPU='\(self.serverGpuName)' (\(reqW)x\(reqH)@\(reqFps)Hz \(reqBitrate)Mbps clipboardSupported=\(self.hostSupportsClipboardText) clipboardSync=\(self.clipboardSyncEnabled) virtualAudio=\(self.hostHasVirtualAudio) muteHost=\(self.muteHostAudio))")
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
        metalView.autoRelativeMouseEnabled = autoRelativeMouseEnabled
        gamepadManager.setEnabled(gamepadEnabled)
        clipboardSync.setEnabled(clipboardSyncEnabled && hostSupportsClipboardText)
        if isConnected {
            activeSessionKeepVddOnDisconnect = useVirtualDisplay && keepVirtualDisplayOnDisconnect
            metalView.updateStreamTargetFps(targetFps)
            core.updateConfig(buildConfigC())
        }
    }

    func setClipboardSyncEnabledLive(_ enabled: Bool) {
        clipboardSyncEnabled = enabled
        clipboardSync.setEnabled(enabled && hostSupportsClipboardText)
        if isConnected {
            core.updateConfig(buildConfigC())
        }
    }

    func setMuteHostAudioLive(_ enabled: Bool) {
        muteHostAudio = enabled
        if isConnected {
            core.updateConfig(buildConfigC())
        }
    }

    func toggleStatsPopover() {
        let nextShown = !showStatsPopover
        showStatsPopover = nextShown
        if !nextShown && pinStatsOverlay {
            pinStatsOverlay = false
        }
    }

    func disconnect(forceRestoreDisplay: Bool = false, synchronous: Bool = false) {
        connectAttemptId &+= 1
        isConnecting = false
        metalView.releaseAllPressedKeys()
        if synchronous {
            core.disconnect(withForceRestoreDisplay: forceRestoreDisplay)
            cleanupAfterDisconnect(
                message: l10n.statusDisconnected,
                forceRestoreDisplay: forceRestoreDisplay,
                tearDownMediaSynchronously: true
            )
        } else {
            let clientCore = core
            let player = audioPlayer
            let oldDecoder = decoder
            decoder = nil
            cleanupAfterDisconnect(
                message: l10n.statusDisconnected,
                forceRestoreDisplay: forceRestoreDisplay,
                tearDownMediaSynchronously: false
            )
            connectionLifecycleQueue.async {
                player.stop()
                clientCore.disconnect(withForceRestoreDisplay: forceRestoreDisplay)
                oldDecoder?.invalidate()
            }
        }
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

    private func cleanupAfterDisconnect(
        message: String,
        forceRestoreDisplay: Bool = false,
        tearDownMediaSynchronously: Bool = false
    ) {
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
        activeSessionDeviceName = ""
        activeSessionUsedVirtualDisplay = false
        activeSessionKeepVddOnDisconnect = false

        statsTimer?.invalidate()
        statsTimer = nil
        metalView.stopStreaming()
        metalView.releaseAllPressedKeys()
        metalView.resetCursorState()
        if tearDownMediaSynchronously {
            audioPlayer.stop()
            decoder?.invalidate()
            decoder = nil
        } else if let oldDecoder = decoder {
            let player = audioPlayer
            decoder = nil
            connectionLifecycleQueue.async {
                player.stop()
                oldDecoder.invalidate()
            }
        }
        gamepadManager.detach()
        clipboardSync.stop()
        hostSupportsClipboardText = false
        hostHasVirtualAudio = false
        if wasConnected && !tearDownMediaSynchronously {
            isTransitioningToHome = true
        }
        isConnected = false
        showStatsPopover = false
        statusMessage = message
        if isAppForegroundActive && !isConnecting {
            startPresenceMonitoring(immediate: true)
        }
    }
}

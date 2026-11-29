import Foundation

struct DeviceProfile: Identifiable, Codable, Equatable {
    static let validFpsOptions: Set<Int> = [30, 60, 90, 120, 144]
    static let validFecOptions: Set<Int> = [0, 10, 15, 20]

    var id: UUID
    var name: String
    var host: String
    var macAddress: String
    var lastGpuName: String
    var resolutionPresetKey: String
    var customWidth: Int
    var customHeight: Int
    var targetFps: Int
    var bitrateMbps: Double
    var fecPercent: Int
    var hdrEnabled: Bool
    var brightnessScale: Double
    var useVirtualDisplay: Bool
    var keepVirtualDisplayOnDisconnect: Bool
    var localCursorEnabled: Bool
    var gamepadEnabled: Bool
    var swapCommandToCtrl: Bool
    var clipboardSyncEnabled: Bool

    init(
        id: UUID = UUID(),
        name: String = "",
        host: String = "",
        macAddress: String = "",
        lastGpuName: String = "",
        resolutionPresetKey: String = ResolutionPreset.uhd4K.storageKey,
        customWidth: Int = 3840,
        customHeight: Int = 2160,
        targetFps: Int = 120,
        bitrateMbps: Double = 200.0,
        fecPercent: Int = 10,
        hdrEnabled: Bool = true,
        brightnessScale: Double = 1.0,
        useVirtualDisplay: Bool = true,
        keepVirtualDisplayOnDisconnect: Bool = false,
        localCursorEnabled: Bool = true,
        gamepadEnabled: Bool = true,
        swapCommandToCtrl: Bool = false,
        clipboardSyncEnabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.macAddress = macAddress
        self.lastGpuName = lastGpuName
        self.resolutionPresetKey = resolutionPresetKey
        self.customWidth = customWidth
        self.customHeight = customHeight
        self.targetFps = targetFps
        self.bitrateMbps = bitrateMbps
        self.fecPercent = fecPercent
        self.hdrEnabled = hdrEnabled
        self.brightnessScale = brightnessScale
        self.useVirtualDisplay = useVirtualDisplay
        self.keepVirtualDisplayOnDisconnect = keepVirtualDisplayOnDisconnect
        self.localCursorEnabled = localCursorEnabled
        self.gamepadEnabled = gamepadEnabled
        self.swapCommandToCtrl = swapCommandToCtrl
        self.clipboardSyncEnabled = clipboardSyncEnabled
        sanitize()
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
        macAddress = try container.decodeIfPresent(String.self, forKey: .macAddress) ?? ""
        lastGpuName = try container.decodeIfPresent(String.self, forKey: .lastGpuName) ?? ""
        resolutionPresetKey = try container.decodeIfPresent(String.self, forKey: .resolutionPresetKey) ?? ResolutionPreset.uhd4K.storageKey
        customWidth = try container.decodeIfPresent(Int.self, forKey: .customWidth) ?? 3840
        customHeight = try container.decodeIfPresent(Int.self, forKey: .customHeight) ?? 2160
        targetFps = try container.decodeIfPresent(Int.self, forKey: .targetFps) ?? 120
        bitrateMbps = try container.decodeIfPresent(Double.self, forKey: .bitrateMbps) ?? 200.0
        fecPercent = try container.decodeIfPresent(Int.self, forKey: .fecPercent) ?? 10
        hdrEnabled = try container.decodeIfPresent(Bool.self, forKey: .hdrEnabled) ?? true
        brightnessScale = try container.decodeIfPresent(Double.self, forKey: .brightnessScale) ?? 1.0
        useVirtualDisplay = try container.decodeIfPresent(Bool.self, forKey: .useVirtualDisplay) ?? true
        keepVirtualDisplayOnDisconnect = try container.decodeIfPresent(Bool.self, forKey: .keepVirtualDisplayOnDisconnect) ?? false
        localCursorEnabled = try container.decodeIfPresent(Bool.self, forKey: .localCursorEnabled) ?? true
        gamepadEnabled = try container.decodeIfPresent(Bool.self, forKey: .gamepadEnabled) ?? true
        swapCommandToCtrl = try container.decodeIfPresent(Bool.self, forKey: .swapCommandToCtrl) ?? false
        clipboardSyncEnabled = try container.decodeIfPresent(Bool.self, forKey: .clipboardSyncEnabled) ?? true
        sanitize()
    }

    static func makeDefault(name: String = "", host: String = "") -> DeviceProfile {
        DeviceProfile(name: name, host: host)
    }

    mutating func sanitize() {
        if let preset = ResolutionPreset(storageKey: resolutionPresetKey) {
            resolutionPresetKey = preset.storageKey
        } else {
            resolutionPresetKey = ResolutionPreset.uhd4K.storageKey
        }
        customWidth = max(640, min(7680, customWidth))
        customHeight = max(480, min(4320, customHeight))
        if !Self.validFpsOptions.contains(targetFps) {
            targetFps = 120
        }
        bitrateMbps = max(20.0, min(300.0, (bitrateMbps / 10.0).rounded() * 10.0))
        if !Self.validFecOptions.contains(fecPercent) {
            fecPercent = 10
        }
        brightnessScale = max(0.7, min(1.5, (brightnessScale * 20.0).rounded() / 20.0))
    }

    var resolutionPreset: ResolutionPreset {
        get { ResolutionPreset(storageKey: resolutionPresetKey) ?? .uhd4K }
        set { resolutionPresetKey = newValue.storageKey }
    }

    var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedHost: String {
        host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedMacAddress: String {
        macAddress.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var normalizedMacAddress: String? {
        Self.normalizeMacAddress(macAddress)
    }

    var isBlank: Bool {
        trimmedName.isEmpty && trimmedHost.isEmpty && trimmedMacAddress.isEmpty
    }

    static func normalizeMacAddress(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let chars = Array(trimmed)
        var hexChars: [Character] = []

        if chars.count == 12 {
            hexChars = chars
        } else if chars.count == 17 {
            let sep = chars[2]
            guard sep == ":" || sep == "-" else { return nil }
            for (idx, ch) in chars.enumerated() {
                if idx % 3 == 2 {
                    guard ch == sep else { return nil }
                } else {
                    hexChars.append(ch)
                }
            }
        } else {
            return nil
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(6)
        for i in stride(from: 0, to: 12, by: 2) {
            let pair = String([hexChars[i], hexChars[i + 1]])
            guard let byte = UInt8(pair, radix: 16) else { return nil }
            bytes.append(byte)
        }

        guard bytes.count == 6 else { return nil }
        if bytes.allSatisfy({ $0 == 0x00 }) || bytes.allSatisfy({ $0 == 0xFF }) {
            return nil
        }
        // Reject multicast MAC addresses.
        if (bytes[0] & 0x01) != 0 {
            return nil
        }

        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    func displayTitle(l10n: L10n) -> String {
        if !trimmedName.isEmpty {
            return trimmedName
        }
        if !trimmedHost.isEmpty {
            return trimmedHost
        }
        return l10n.deviceUntitled
    }

    var shortResolutionTag: String {
        switch resolutionPreset {
        case .xdr5K: return "5K"
        case .uhd4K: return "4K"
        case .qhd2K: return "2K"
        case .fhd1080p: return "1080p"
        case .custom: return "\(customWidth)×\(customHeight)"
        }
    }

    var modeSummary: String {
        "\(shortResolutionTag) · \(targetFps)Hz · \(hdrEnabled ? "HDR" : "SDR")"
    }
}

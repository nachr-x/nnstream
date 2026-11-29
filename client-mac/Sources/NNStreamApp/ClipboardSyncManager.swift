import AppKit
import Foundation
@preconcurrency import NNStreamCoreBridge

@MainActor
final class ClipboardSyncManager {
    private static let maxTextBytes = 1_048_576
    private static let pollIntervalSec: TimeInterval = 0.3

    private weak var core: NNStreamClientCore?
    private var isRunning = false
    private var isEnabled = false
    private var pollTimer: Timer?
    private var focusObservers: [NSObjectProtocol] = []
    private var lastObservedChangeCount: Int = 0
    private var remoteEchoHash: UInt64?
    private var remoteEchoUtf8Count: Int = 0
    private var remoteEchoExpiresAt: Date = .distantPast

    func start(core: NNStreamClientCore, enabled: Bool) {
        stop()
        self.core = core
        self.isRunning = true
        setEnabled(enabled)
    }

    func setEnabled(_ enabled: Bool) {
        guard isRunning else {
            isEnabled = false
            return
        }
        isEnabled = enabled
        if enabled {
            lastObservedChangeCount = NSPasteboard.general.changeCount
            clearRemoteEchoGuard()
            startMonitors()
        } else {
            stopMonitors()
            clearRemoteEchoGuard()
        }
    }

    func stop() {
        stopMonitors()
        isRunning = false
        isEnabled = false
        core = nil
        clearRemoteEchoGuard()
    }

    func applyRemoteText(_ text: String) {
        guard isRunning, isEnabled else { return }
        let normalized = Self.normalizeToLf(text)
        let utf8Count = normalized.utf8.count
        guard utf8Count > 0, utf8Count <= Self.maxTextBytes else { return }

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(normalized, forType: .string)
        lastObservedChangeCount = pb.changeCount

        remoteEchoHash = Self.fnv1a64(normalized)
        remoteEchoUtf8Count = utf8Count
        remoteEchoExpiresAt = Date().addingTimeInterval(1.0)
    }

    private func clearRemoteEchoGuard() {
        remoteEchoHash = nil
        remoteEchoUtf8Count = 0
        remoteEchoExpiresAt = .distantPast
    }

    private func startMonitors() {
        stopMonitors()

        pollTimer = Timer.scheduledTimer(withTimeInterval: Self.pollIntervalSec, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkLocalClipboardAndSync()
            }
        }

        let nc = NotificationCenter.default
        let activeObs = nc.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.checkLocalClipboardAndSync()
            }
        }
        let keyObs = nc.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.checkLocalClipboardAndSync()
            }
        }
        focusObservers = [activeObs, keyObs]
    }

    private func stopMonitors() {
        pollTimer?.invalidate()
        pollTimer = nil
        let nc = NotificationCenter.default
        for obs in focusObservers {
            nc.removeObserver(obs)
        }
        focusObservers.removeAll()
    }

    private func checkLocalClipboardAndSync() {
        guard isRunning, isEnabled, let core = core,
              core.isConnected, core.serverCapabilities.supportsClipboardText else {
            return
        }

        let pb = NSPasteboard.general
        let currentCount = pb.changeCount
        guard currentCount != lastObservedChangeCount else { return }
        lastObservedChangeCount = currentCount

        // Skip Finder file copies (Finder includes filename text alongside .fileURL).
        if let types = pb.types, types.contains(.fileURL) {
            clearRemoteEchoGuard()
            return
        }

        guard let raw = pb.string(forType: .string), !raw.isEmpty else {
            clearRemoteEchoGuard()
            return
        }
        let normalized = Self.normalizeToLf(raw)
        let utf8Count = normalized.utf8.count
        guard utf8Count > 0, utf8Count <= Self.maxTextBytes else {
            clearRemoteEchoGuard()
            return
        }

        let hash = Self.fnv1a64(normalized)
        if let echoHash = remoteEchoHash {
            let isRecentEcho = (Date() <= remoteEchoExpiresAt) && (echoHash == hash) && (remoteEchoUtf8Count == utf8Count)
            clearRemoteEchoGuard()
            if isRecentEcho {
                return
            }
        }

        core.sendClipboardText(normalized)
    }

    private static func normalizeToLf(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func fnv1a64(_ s: String) -> UInt64 {
        var h: UInt64 = 14_695_981_039_346_656_037
        for b in s.utf8 {
            h ^= UInt64(b)
            h &*= 1_099_511_628_211
        }
        return h
    }
}

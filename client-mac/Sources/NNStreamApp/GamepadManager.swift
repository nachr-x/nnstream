import AppKit
import CoreHaptics
import Foundation
import GameController
import NNStreamCoreBridge

/// Unifies Xbox Series/One, PS5 DualSense, and MFi controllers via Apple's GameController
/// framework and streams standard Xbox 360 layout packets (plus rumble haptics).
final class GamepadManager: ObservableObject {
    @Published private(set) var connectedControllerNames: [String] = []

    private weak var core: NNStreamClientCore?
    private var enabled = true
    private var isObserving = false
    private var hapticEngine: CHHapticEngine?

    func startMonitoring() {
        guard !isObserving else { return }
        isObserving = true
        // Keep delivering controller events reliably even during windowed/multi-monitor focus shifts.
        GCController.shouldMonitorBackgroundEvents = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(controllerDidConnect),
            name: .GCControllerDidConnect,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(controllerDidDisconnect),
            name: .GCControllerDidDisconnect,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        refreshControllers()
    }

    func attach(core: NNStreamClientCore, enabled: Bool) {
        self.core = core
        self.enabled = enabled
        startMonitoring()
        refreshControllers()
    }

    func detach() {
        hapticEngine?.stop(completionHandler: nil)
        hapticEngine = nil
        core = nil
    }

    func setEnabled(_ flag: Bool) {
        enabled = flag
    }

    func handleRumble(controllerIndex: UInt8, largeMotor: UInt8, smallMotor: UInt8) {
        guard enabled, controllerIndex == 0 else { return }
        let intensity = max(Float(largeMotor), Float(smallMotor)) / 255.0
        guard intensity > 0.02 else { return }

        guard let controller = GCController.controllers().first,
              let haptics = controller.haptics else { return }

        if hapticEngine == nil {
            hapticEngine = haptics.createEngine(withLocality: .default)
            try? hapticEngine?.start()
        }
        guard let engine = hapticEngine else { return }

        let sharpness = Float(smallMotor) / 255.0
        let event = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)
            ],
            relativeTime: 0,
            duration: 0.12
        )
        if let pattern = try? CHHapticPattern(events: [event], parameters: []),
           let player = try? engine.makePlayer(with: pattern) {
            try? player.start(atTime: CHHapticTimeImmediate)
        }
    }

    @objc private func controllerDidConnect(_ note: Notification) {
        if let pad = note.object as? GCController {
            ClientLogger.shared.info("Gamepad connected: \(pad.vendorName ?? "Controller")")
        }
        refreshControllers()
    }

    @objc private func controllerDidDisconnect(_ note: Notification) {
        if let pad = note.object as? GCController {
            ClientLogger.shared.info("Gamepad disconnected: \(pad.vendorName ?? "Controller")")
        }
        hapticEngine = nil
        refreshControllers()
    }

    @objc private func appDidBecomeActive(_ note: Notification) {
        refreshControllers()
    }

    private func refreshControllers() {
        let controllers = GCController.controllers()
        DispatchQueue.main.async { [weak self] in
            self?.connectedControllerNames = controllers.map { $0.vendorName ?? "Controller" }
        }

        for (idx, controller) in controllers.enumerated() where idx < 4 {
            guard let pad = controller.extendedGamepad else { continue }
            let controllerIndex = UInt8(idx)
            pad.valueChangedHandler = { [weak self] gamepad, _ in
                self?.sendState(index: controllerIndex, pad: gamepad)
            }
        }
    }

    private func sendState(index: UInt8, pad: GCExtendedGamepad) {
        guard enabled, let core = core, core.isConnected else { return }

        var buttons: UInt16 = 0
        if pad.dpad.up.isPressed { buttons |= 0x0001 }
        if pad.dpad.down.isPressed { buttons |= 0x0002 }
        if pad.dpad.left.isPressed { buttons |= 0x0004 }
        if pad.dpad.right.isPressed { buttons |= 0x0008 }
        if pad.buttonMenu.isPressed { buttons |= 0x0010 }
        if pad.buttonOptions?.isPressed == true { buttons |= 0x0020 }
        if pad.leftThumbstickButton?.isPressed == true { buttons |= 0x0040 }
        if pad.rightThumbstickButton?.isPressed == true { buttons |= 0x0080 }
        if pad.leftShoulder.isPressed { buttons |= 0x0100 }
        if pad.rightShoulder.isPressed { buttons |= 0x0200 }
        if pad.buttonHome?.isPressed == true { buttons |= 0x0400 }
        if pad.buttonA.isPressed { buttons |= 0x1000 }
        if pad.buttonB.isPressed { buttons |= 0x2000 }
        if pad.buttonX.isPressed { buttons |= 0x4000 }
        if pad.buttonY.isPressed { buttons |= 0x8000 }

        let lt = UInt8(clamping: Int((pad.leftTrigger.value * 255.0).rounded()))
        let rt = UInt8(clamping: Int((pad.rightTrigger.value * 255.0).rounded()))

        func stickToInt16(_ v: Float) -> Int16 {
            let scaled = max(-1.0, min(1.0, v)) * 32767.0
            return Int16(clamping: Int(scaled.rounded()))
        }

        core.sendGamepadIndex(
            index,
            buttons: buttons,
            leftTrigger: lt,
            rightTrigger: rt,
            thumbLX: stickToInt16(pad.leftThumbstick.xAxis.value),
            thumbLY: stickToInt16(pad.leftThumbstick.yAxis.value),
            thumbRX: stickToInt16(pad.rightThumbstick.xAxis.value),
            thumbRY: stickToInt16(pad.rightThumbstick.yAxis.value)
        )
    }
}

import AppKit
import CoreVideo
import Metal
import NNStreamCoreBridge
import QuartzCore
import SwiftUI

private let kMetalShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VertexUniforms {
    float2 scale;
};

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VertexOut nnVertexShader(uint vid [[vertex_id]],
                                constant VertexUniforms &vu [[buffer(0)]]) {
    const float2 pos[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    const float2 uv[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };
    VertexOut out;
    out.position = float4(pos[vid] * vu.scale, 0.0, 1.0);
    out.texCoord = uv[vid];
    return out;
}

struct RenderUniforms {
    uint isHdr10;
    float sdrWhiteNits;
    float brightnessScale;
};

static inline float3 pqToNits(float3 pq) {
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;
    float3 p = pow(max(pq, 0.0), 1.0 / m2);
    float3 num = max(p - c1, 0.0);
    float3 den = max(c2 - c3 * p, 1e-6);
    return pow(num / den, 1.0 / m1) * 10000.0;
}

static inline float3 srgbToLinear(float3 c) {
    float3 low = c / 12.92;
    float3 high = pow((c + 0.055) / 1.055, 2.4);
    return select(high, low, c <= 0.04045);
}

fragment float4 nnFragmentShader(VertexOut in [[stage_in]],
                                 texture2d<float, access::sample> texY [[texture(0)]],
                                 texture2d<float, access::sample> texUV [[texture(1)]],
                                 constant RenderUniforms &u [[buffer(0)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float y = texY.sample(s, in.texCoord).r;
    float2 uv = texUV.sample(s, in.texCoord).rg;

    float3 rgb;
    if (u.isHdr10 != 0) {
        // Exact 10-bit P010 video-range unpacking ([64..940] Y, [64..960] Cb/Cr shifted << 6 in r16Unorm)
        float y10 = clamp((y * 65535.0 / 64.0 - 64.0) / 876.0, 0.0, 1.0);
        float cb10 = (uv.x * 65535.0 / 64.0 - 512.0) / 896.0;
        float cr10 = (uv.y * 65535.0 / 64.0 - 512.0) / 896.0;
        // BT.2020 YCbCr -> PQ RGB -> absolute nits -> EDR normalized by Windows actual SDR white level.
        rgb.r = y10 + 1.4746 * cr10;
        rgb.g = y10 - 0.16455 * cb10 - 0.57135 * cr10;
        rgb.b = y10 + 1.8814 * cb10;
        float whiteRef = max(u.sdrWhiteNits, 40.0);
        rgb = (pqToNits(clamp(rgb, 0.0, 1.0)) / whiteRef) * u.brightnessScale;
        // Convert BT.2020 linear primaries to Display P3 linear for Apple Studio Display XDR
        float3x3 bt2020ToP3 = float3x3(
            float3( 1.34357825, -0.06529745,  0.00282179),
            float3(-0.28217967,  1.07578792, -0.01959849),
            float3(-0.06139858, -0.01049046,  1.01677671)
        );
        rgb = max(bt2020ToP3 * rgb, 0.0);
        return float4(rgb, 1.0);
    } else {
        // BT.709 8-bit SDR -> exact sRGB linear -> Display P3 linear (1:1 match with native macOS)
        float yNorm = clamp((y - (16.0 / 255.0)) * (255.0 / 219.0), 0.0, 1.0);
        float cb = (uv.x - 0.5) * (255.0 / 224.0);
        float cr = (uv.y - 0.5) * (255.0 / 224.0);
        rgb.r = yNorm + 1.5748 * cr;
        rgb.g = yNorm - 0.1873 * cb - 0.4681 * cr;
        rgb.b = yNorm + 1.8556 * cb;
        rgb = srgbToLinear(clamp(rgb, 0.0, 1.0)) * u.brightnessScale;
        float3x3 bt709ToP3 = float3x3(
            float3(0.8224621, 0.0331941, 0.0170827),
            float3(0.1775380, 0.9668058, 0.0723974),
            float3(0.0000000, 0.0000000, 0.9105199)
        );
        rgb = max(bt709ToP3 * rgb, 0.0);
        return float4(rgb, 1.0);
    }
}
"""

private struct VertexUniformsSwift {
    var scaleX: Float
    var scaleY: Float
}

private struct RenderUniformsSwift {
    var isHdr10: UInt32
    var sdrWhiteNits: Float
    var brightnessScale: Float
}

private final class DisplayLinkDriver: NSObject, CAMetalDisplayLinkDelegate {
    private weak var metalLayer: CAMetalLayer?
    private let onTick: (CAMetalDisplayLink.Update) -> Void
    private let stateLock = NSLock()
    private var thread: Thread?
    private var cfRunLoop: CFRunLoop?
    private var displayLink: CAMetalDisplayLink?
    private var stopped = false
    private var pendingRange: CAFrameRateRange
    private var pendingDrawables: Int

    init(metalLayer: CAMetalLayer,
         preferredRange: CAFrameRateRange,
         maximumDrawableCount: Int,
         onTick: @escaping (CAMetalDisplayLink.Update) -> Void) {
        self.metalLayer = metalLayer
        self.pendingRange = preferredRange
        self.pendingDrawables = maximumDrawableCount
        self.onTick = onTick
        super.init()
    }

    func start() {
        stateLock.lock()
        guard thread == nil && !stopped else {
            stateLock.unlock()
            return
        }
        let worker = Thread { [weak self] in
            self?.runLoopMain()
        }
        worker.name = "nn.stream.displaylink"
        worker.qualityOfService = .userInteractive
        self.thread = worker
        stateLock.unlock()
        worker.start()
    }

    func updateConfiguration(preferredRange: CAFrameRateRange, maximumDrawableCount: Int) {
        stateLock.lock()
        pendingRange = preferredRange
        pendingDrawables = maximumDrawableCount
        let rl = cfRunLoop
        let isStopped = stopped
        stateLock.unlock()

        guard let rl = rl, !isStopped else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let range = self.pendingRange
            let drawables = self.pendingDrawables
            let link = self.displayLink
            let alreadyStopped = self.stopped
            self.stateLock.unlock()
            guard !alreadyStopped else { return }
            if let layer = self.metalLayer, layer.maximumDrawableCount != drawables {
                layer.maximumDrawableCount = drawables
            }
            link?.preferredFrameLatency = 1.0
            link?.preferredFrameRateRange = range
        }
        CFRunLoopWakeUp(rl)
    }

    func stop() {
        stateLock.lock()
        guard !stopped else {
            stateLock.unlock()
            return
        }
        stopped = true
        let rl = cfRunLoop
        stateLock.unlock()

        guard let rl = rl else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let link = self.displayLink
            self.displayLink = nil
            self.stateLock.unlock()
            link?.invalidate()
            CFRunLoopStop(rl)
        }
        CFRunLoopWakeUp(rl)
    }

    private func runLoopMain() {
        autoreleasepool {
            let rl = CFRunLoopGetCurrent()
            let runLoop = RunLoop.current

            stateLock.lock()
            if stopped {
                stateLock.unlock()
                return
            }
            guard let layer = metalLayer else {
                stopped = true
                stateLock.unlock()
                return
            }
            let range = pendingRange
            let drawables = pendingDrawables
            cfRunLoop = rl
            stateLock.unlock()

            if layer.maximumDrawableCount != drawables {
                layer.maximumDrawableCount = drawables
            }
            let link = CAMetalDisplayLink(metalLayer: layer)
            link.delegate = self
            link.preferredFrameLatency = 1.0
            link.preferredFrameRateRange = range
            link.add(to: runLoop, forMode: .common)

            let keepAlivePort = Port()
            runLoop.add(keepAlivePort, forMode: .default)

            stateLock.lock()
            if stopped {
                stateLock.unlock()
                link.invalidate()
                runLoop.remove(keepAlivePort, forMode: .default)
                stateLock.lock()
                cfRunLoop = nil
                stateLock.unlock()
                return
            }
            displayLink = link
            stateLock.unlock()

            CFRunLoopRun()

            stateLock.lock()
            let remainingLink = displayLink
            displayLink = nil
            cfRunLoop = nil
            stateLock.unlock()
            remainingLink?.invalidate()
            runLoop.remove(keepAlivePort, forMode: .default)
        }
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        onTick(update)
    }
}

/// Zero-copy Metal CAMetalLayer renderer driven by macOS 14 CAMetalDisplayLink
/// with bounded FIFO Frame Pacing and integrated dual-mode ultra-low-latency mouse + keyboard capture.
final class MetalStreamNSView: NSView {
    weak var core: NNStreamClientCore?
    var swapCommandToCtrl = false
    var autoRelativeMouseEnabled: Bool = true {
        didSet {
            guard oldValue != autoRelativeMouseEnabled else { return }
            if !autoRelativeMouseEnabled {
                cancelDeferredRelativeLock()
                if relativeMouseMode {
                    setRelativeMouseMode(false, keepHiddenIfRemoteHidden: true)
                }
            } else if !remoteCursorVisible && !relativeMouseMode && !isLeftMouseDown &&
                      NSApp.isActive && window?.isKeyWindow == true {
                setRelativeMouseMode(true)
            }
        }
    }
    var onRelativeModeChanged: ((Bool) -> Void)?
    var onRequestCloseConfirm: (() -> Void)?
    var onRequestToggleFullScreen: (() -> Void)?
    var onWindowAttached: ((NSWindow) -> Void)?
    var onMouseInteraction: (() -> Void)?

    private let colorLock = NSLock()
    private var sdrWhiteNits: Float = 80.0
    private var brightnessScale: Float = 1.0
    private var preserveAspectRatio: Bool = true
    private var renderPreserveAspectRatio: Bool = true

    func updateColorCalibration(sdrWhiteNits: Float, brightnessScale: Float) {
        colorLock.lock()
        self.sdrWhiteNits = max(40.0, sdrWhiteNits)
        self.brightnessScale = max(0.5, min(2.0, brightnessScale))
        colorLock.unlock()
        markNeedsRedrawLastFrame()
    }

    func setPreserveAspectRatio(_ enabled: Bool) {
        let changed = (preserveAspectRatio != enabled)
        preserveAspectRatio = enabled
        colorLock.lock()
        renderPreserveAspectRatio = enabled
        colorLock.unlock()
        if changed {
            markNeedsRedrawLastFrame()
        }
    }

    func setFramePacingEnabled(_ enabled: Bool) {
        frameLock.lock()
        let changed = (framePacingEnabled != enabled)
        framePacingEnabled = enabled
        consecutiveDeepTicks = 0
        frameLock.unlock()
        if changed || displayLinkDriver != nil {
            refreshDisplayLinkConfiguration()
        }
    }

    func startStreaming(targetFps: Int) {
        isStreamingActive = true
        streamTargetFps = max(30, targetFps)
        frameLock.lock()
        frameQueue.removeAll(keepingCapacity: true)
        lastPresentedFrame = nil
        needsRedrawLastFrame = false
        consecutiveDeepTicks = 0
        resetRenderStatsLocked(windowStart: 0)
        frameLock.unlock()
        if window != nil {
            ensureDisplayLinkRunning()
        }
    }

    func updateStreamTargetFps(_ targetFps: Int) {
        let clamped = max(30, targetFps)
        guard streamTargetFps != clamped else { return }
        streamTargetFps = clamped
        refreshDisplayLinkConfiguration()
    }

    func stopStreaming() {
        isStreamingActive = false
        stopDisplayLink()
        frameLock.lock()
        frameQueue.removeAll(keepingCapacity: false)
        lastPresentedFrame = nil
        needsRedrawLastFrame = false
        consecutiveDeepTicks = 0
        resetRenderStatsLocked(windowStart: 0)
        frameLock.unlock()
    }

    private func markNeedsRedrawLastFrame() {
        frameLock.lock()
        needsRedrawLastFrame = true
        frameLock.unlock()
    }

    private func computeFrameRateRange() -> CAFrameRateRange {
        let screenMax = Float(max(60, window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 120))
        let target = Float(max(30, streamTargetFps))
        let clamped = min(target, screenMax)
        return CAFrameRateRange(minimum: clamped, maximum: max(clamped, screenMax), preferred: clamped)
    }

    private func currentMaximumDrawableCount() -> Int {
        frameLock.lock()
        let pacing = framePacingEnabled
        frameLock.unlock()
        return pacing ? 3 : 2
    }

    private func ensureDisplayLinkRunning() {
        let range = computeFrameRateRange()
        let drawables = currentMaximumDrawableCount()
        if let existing = displayLinkDriver {
            existing.updateConfiguration(preferredRange: range, maximumDrawableCount: drawables)
            return
        }
        let driver = DisplayLinkDriver(
            metalLayer: metalLayer,
            preferredRange: range,
            maximumDrawableCount: drawables
        ) { [weak self] update in
            self?.handleDisplayLinkUpdate(update)
        }
        displayLinkDriver = driver
        driver.start()
    }

    private func refreshDisplayLinkConfiguration() {
        guard let driver = displayLinkDriver else { return }
        driver.updateConfiguration(
            preferredRange: computeFrameRateRange(),
            maximumDrawableCount: currentMaximumDrawableCount()
        )
    }

    private func stopDisplayLink() {
        displayLinkDriver?.stop()
        displayLinkDriver = nil
    }

    private struct QueuedFrame {
        let pixelBuffer: CVPixelBuffer
        let isHdr10: Bool
        let captureTsUs: UInt64
        let enqueuedTime: CFTimeInterval
        let hostEncodeMs: Double
        let decodeMs: Double
    }

    private let metalLayer = CAMetalLayer()
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?

    private let frameLock = NSLock()
    private var frameQueue: [QueuedFrame] = []
    private var lastPresentedFrame: QueuedFrame?
    private var needsRedrawLastFrame = false
    private var framePacingEnabled = true
    private var consecutiveDeepTicks = 0
    private var isStreamingActive = false
    private var streamTargetFps = 120
    private var displayLinkDriver: DisplayLinkDriver?

    // Presentation cadence telemetry (guarded by frameLock for enqueued/dropped counters).
    private var statsWindowStart: CFTimeInterval = 0
    private var statsEnqueued: Int = 0
    private var statsPresented: Int = 0
    private var statsDropped: Int = 0
    private var statsRepeatedVSyncs: Int = 0
    private var lastDisplayTargetTs: CFTimeInterval = 0
    private var lastPresentTargetTs: CFTimeInterval = 0
    private var smoothedDisplayPeriod: CFTimeInterval = 0
    private var presentGapsMs: [Double] = []
    private var statsMaxCapGapMs: Double = 0
    private var statsMaxHostEncMs: Double = 0
    private var statsMaxDecMs: Double = 0
    private var lastStallLogTs: CFTimeInterval = 0

    private var relativeMouseMode = false
    private var localCursorHidden = false
    private var currentRemoteCursor: NSCursor = .arrow
    private var remoteCursorVisible = true
    private var isLeftMouseDown = false
    private var leftMouseDownStartedInAbsoluteMode = false
    private var pressedMouseButtons: Set<UInt8> = []
    private var deferredRelativeLockWorkItem: DispatchWorkItem?
    private var pendingWarpNormalizedPos: CGPoint?
    private var activeModifierFlags: NSEvent.ModifierFlags = []
    private var pressedRemoteKeys: [UInt16: WinKeyMapping] = [:]
    private var commandPressedKeys: Set<UInt16> = []
    private var focusObservers: [NSObjectProtocol] = []
    private var localKeyMonitor: Any?

    private struct CachedCursorShape {
        var bgra: Data
        var width: Int
        var height: Int
        var hotX: CGFloat
        var hotY: CGFloat
    }
    private var cachedCursorShape: CachedCursorShape?
    private var lastAppliedCursorScale: CGFloat = 0
    private var videoWidth: Int = 0
    private var videoHeight: Int = 0
    private var lastRenderedVideoWidth: Int = 0
    private var lastRenderedVideoHeight: Int = 0

    override init(frame frameRect: NSRect) {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            fatalError("Metal device unavailable")
        }
        self.device = dev
        self.commandQueue = queue

        let lib = try! dev.makeLibrary(source: kMetalShaderSource, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "nnVertexShader")
        desc.fragmentFunction = lib.makeFunction(name: "nnFragmentShader")
        desc.colorAttachments[0].pixelFormat = .rgba16Float
        self.pipelineState = try! dev.makeRenderPipelineState(descriptor: desc)

        super.init(frame: frameRect)

        wantsLayer = true
        metalLayer.device = dev
        metalLayer.pixelFormat = .rgba16Float
        metalLayer.wantsExtendedDynamicRangeContent = true
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.displaySyncEnabled = true
        layer = metalLayer

        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        stopStreaming()
        removeFocusObservers()
        removeLocalKeyMonitor()
    }

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resignFirstResponder() -> Bool {
        releaseAllPressedKeys()
        releaseAllPressedMouseButtons()
        return super.resignFirstResponder()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeFocusObservers()
        removeLocalKeyMonitor()
        updateDrawableSize()
        if let win = window {
            win.acceptsMouseMovedEvents = true
            win.toolbar = nil
            win.tabbingMode = .disallowed
            win.makeFirstResponder(self)
            installFocusObservers()
            installLocalKeyMonitor()
            if isStreamingActive {
                ensureDisplayLinkRunning()
            }
            onWindowAttached?(win)
        } else {
            stopDisplayLink()
        }
    }

    private func removeLocalKeyMonitor() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }

    private func installLocalKeyMonitor() {
        guard localKeyMonitor == nil else { return }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            return self.handleLocalKeyDownMonitor(event)
        }
    }

    /// Intercepts Command shortcuts *before* NSApp.mainMenu can hijack them (e.g. File -> Close Cmd+W
    /// or Edit/File shortcuts when streaming). Runs strictly inside this app process (no Accessibility permission needed).
    private func handleLocalKeyDownMonitor(_ event: NSEvent) -> NSEvent? {
        guard let core = core, core.isConnected,
              let win = window,
              NSApp.isActive,
              event.window === win,
              NSApp.keyWindow === win,
              win.attachedSheet == nil,
              NSApp.modalWindow == nil,
              !(win.firstResponder is NSTextView) else {
            return event
        }

        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let kc = event.keyCode

        // Intercept Cmd+W while streaming and prompt before disconnecting unless swapCommandToCtrl is enabled
        // (when enabled, Cmd+W forwards to Windows as Ctrl+W to close tabs; disconnect stays on Option+Cmd+E or close button).
        if !swapCommandToCtrl && mods == [.command] && kc == 0x0D {
            releaseAllPressedKeys()
            releaseAllPressedMouseButtons()
            setRelativeMouseMode(false)
            onRequestCloseConfirm?()
            return nil
        }

        // Handle Control+Command+F (Toggle Fullscreen) directly so it works reliably while streaming
        // even when the menu bar is auto-hidden or SwiftUI omits the default View menu.
        if mods == [.control, .command] && kc == 0x03 {
            releaseAllPressedKeys()
            if !event.isARepeat {
                onRequestToggleFullScreen?()
            }
            return nil
        }

        // Allow explicitly reserved local macOS / nnStream shortcuts to pass through to AppKit / mainMenu.
        if isLocalMacShortcut(event: event) {
            releaseAllPressedKeys()
            return event
        }

        // Forward all other Command+key combinations directly to Windows before mainMenu intercepts or beeps.
        if mods.contains(.command) {
            if win.firstResponder !== self {
                win.makeFirstResponder(self)
            }
            if forwardCommandKeyDown(event) {
                return nil
            }
        }

        return event
    }

    /// Restores FPS relative mouse lock if the remote cursor is currently hidden (e.g. after cancelling an alert).
    func restoreRelativeMouseIfNeeded() {
        if !remoteCursorVisible && !relativeMouseMode && NSApp.isActive && window?.isKeyWindow == true {
            if autoRelativeMouseEnabled && !isLeftMouseDown {
                setRelativeMouseMode(true)
            } else if !autoRelativeMouseEnabled {
                setLocalCursorHidden(true)
            }
        }
    }

    private func removeFocusObservers() {
        let nc = NotificationCenter.default
        for obs in focusObservers {
            nc.removeObserver(obs)
        }
        focusObservers.removeAll()
    }

    private func installFocusObservers() {
        guard let win = window else { return }
        let nc = NotificationCenter.default
        let releaseNames: [(Notification.Name, Any?)] = [
            (NSWindow.didResignKeyNotification, win),
            (NSWindow.willEnterFullScreenNotification, win),
            (NSWindow.willExitFullScreenNotification, win),
            (NSApplication.didResignActiveNotification, nil),
        ]
        for (name, obj) in releaseNames {
            let obs = nc.addObserver(forName: name, object: obj, queue: .main) { [weak self] _ in
                self?.releaseAllPressedKeys()
                self?.releaseAllPressedMouseButtons()
            }
            focusObservers.append(obs)
        }
        // Only unlock mouse capture when switching away from nnStream to another Mac app,
        // NOT during fullscreen transitions (which would falsely unhide the macOS cursor over a game!).
        let appResign = nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.releaseAllPressedMouseButtons()
            self.cancelDeferredRelativeLock()
            self.setRelativeMouseMode(false)
        }
        focusObservers.append(appResign)

        let becameKey = nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: win, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.reconcileModifiers(with: NSEvent.modifierFlags)
            if !self.remoteCursorVisible && !self.relativeMouseMode && NSApp.isActive {
                if self.autoRelativeMouseEnabled && !self.isLeftMouseDown {
                    self.setRelativeMouseMode(true)
                } else if !self.autoRelativeMouseEnabled {
                    self.setLocalCursorHidden(true)
                }
            }
        }
        focusObservers.append(becameKey)

        let appActive = nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            if !self.remoteCursorVisible && !self.relativeMouseMode && self.window?.isKeyWindow == true {
                if self.autoRelativeMouseEnabled && !self.isLeftMouseDown {
                    self.setRelativeMouseMode(true)
                } else if !self.autoRelativeMouseEnabled {
                    self.setLocalCursorHidden(true)
                }
            }
        }
        focusObservers.append(appActive)

        let screenChanged = nc.addObserver(forName: NSWindow.didChangeScreenNotification, object: win, queue: .main) { [weak self] _ in
            self?.refreshDisplayLinkConfiguration()
        }
        focusObservers.append(screenChanged)
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        let winPxW = max(1, bounds.width * scale)
        let winPxH = max(1, bounds.height * scale)
        let targetSize: CGSize
        if videoWidth > 0 && videoHeight > 0 {
            let downscale = min(1.0, max(CGFloat(videoWidth) / winPxW, CGFloat(videoHeight) / winPxH))
            let targetW = max(1, (winPxW * downscale).rounded())
            let targetH = max(1, (winPxH * downscale).rounded())
            targetSize = CGSize(width: targetW, height: targetH)
        } else {
            targetSize = CGSize(width: winPxW.rounded(), height: winPxH.rounded())
        }
        if metalLayer.drawableSize != targetSize {
            metalLayer.drawableSize = targetSize
            markNeedsRedrawLastFrame()
        }
        refreshScaledCursorIfNeeded()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .cursorUpdate, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    // MARK: - Zero-Copy CAMetalDisplayLink & Bounded FIFO Frame Pacing

    func enqueueFrame(_ pixelBuffer: CVPixelBuffer,
                      isHdr10: Bool,
                      captureTsUs: UInt64 = 0,
                      hostEncodeMs: Double = 0,
                      decodeMs: Double = 0) {
        let now = CACurrentMediaTime()
        let frame = QueuedFrame(
            pixelBuffer: pixelBuffer,
            isHdr10: isHdr10,
            captureTsUs: captureTsUs,
            enqueuedTime: now,
            hostEncodeMs: hostEncodeMs,
            decodeMs: decodeMs
        )
        frameLock.lock()
        statsEnqueued += 1
        if framePacingEnabled {
            while frameQueue.count >= 2 {
                frameQueue.removeFirst()
                statsDropped += 1
            }
            frameQueue.append(frame)
        } else {
            if !frameQueue.isEmpty {
                statsDropped += frameQueue.count
                frameQueue.removeAll(keepingCapacity: true)
            }
            frameQueue.append(frame)
        }
        frameLock.unlock()
    }

    private func resetRenderStatsLocked(windowStart: CFTimeInterval) {
        statsWindowStart = windowStart
        statsEnqueued = 0
        statsPresented = 0
        statsDropped = 0
        statsRepeatedVSyncs = 0
        lastDisplayTargetTs = 0
        lastPresentTargetTs = 0
        smoothedDisplayPeriod = 0
        presentGapsMs.removeAll(keepingCapacity: true)
        statsMaxCapGapMs = 0
        statsMaxHostEncMs = 0
        statsMaxDecMs = 0
        lastStallLogTs = 0
    }

    private func handleDisplayLinkUpdate(_ update: CAMetalDisplayLink.Update) {
        let targetTs = update.targetPresentationTimestamp
        var selectedFrame: QueuedFrame?
        var isRedraw = false
        var statsLogMessage: String?
        var stallLogMessage: String?

        frameLock.lock()
        if lastDisplayTargetTs > 0 {
            let period = targetTs - lastDisplayTargetTs
            if period >= 0.002 && period <= 0.05 {
                if smoothedDisplayPeriod <= 0 {
                    smoothedDisplayPeriod = period
                } else {
                    smoothedDisplayPeriod = smoothedDisplayPeriod * 0.9 + period * 0.1
                }
            }
        }
        lastDisplayTargetTs = targetTs

        if statsWindowStart <= 0 {
            statsWindowStart = targetTs
        }

        if !frameQueue.isEmpty {
            if framePacingEnabled {
                if frameQueue.count >= 2 {
                    consecutiveDeepTicks += 1
                    if consecutiveDeepTicks >= 6 {
                        frameQueue.removeFirst()
                        statsDropped += 1
                        consecutiveDeepTicks = 0
                    }
                } else {
                    consecutiveDeepTicks = 0
                }
                selectedFrame = frameQueue.removeFirst()
            } else {
                consecutiveDeepTicks = 0
                if frameQueue.count > 1 {
                    statsDropped += frameQueue.count - 1
                }
                selectedFrame = frameQueue.removeLast()
                frameQueue.removeAll(keepingCapacity: true)
            }
            let prevFrame = lastPresentedFrame
            needsRedrawLastFrame = false
            lastPresentedFrame = selectedFrame
            statsPresented += 1

            if let frame = selectedFrame {
                if frame.hostEncodeMs > statsMaxHostEncMs {
                    statsMaxHostEncMs = frame.hostEncodeMs
                }
                if frame.decodeMs > statsMaxDecMs {
                    statsMaxDecMs = frame.decodeMs
                }
                let capGapMs: Double
                if let prev = prevFrame, frame.captureTsUs > prev.captureTsUs {
                    capGapMs = Double(frame.captureTsUs - prev.captureTsUs) / 1000.0
                } else {
                    capGapMs = 0.0
                }
                if capGapMs > 0 && capGapMs < 250.0 && capGapMs > statsMaxCapGapMs {
                    statsMaxCapGapMs = capGapMs
                }
                let enqGapMs: Double
                if let prev = prevFrame {
                    enqGapMs = (frame.enqueuedTime - prev.enqueuedTime) * 1000.0
                } else {
                    enqGapMs = 0.0
                }

                if lastPresentTargetTs > 0 {
                    let gapSec = targetTs - lastPresentTargetTs
                    let gapMs = gapSec * 1000.0
                    if gapMs > 0 && gapMs < 250.0 {
                        presentGapsMs.append(gapMs)
                        if smoothedDisplayPeriod > 0 &&
                            gapSec > smoothedDisplayPeriod * 1.45 &&
                            gapSec < smoothedDisplayPeriod * 4.5 {
                            statsRepeatedVSyncs += 1
                        }
                    }
                    if gapMs >= 50.0 && gapMs < 1000.0 && targetTs - lastStallLogTs >= 0.5 {
                        lastStallLogTs = targetTs
                        let prevEnc = prevFrame?.hostEncodeMs ?? 0.0
                        stallLogMessage = String(
                            format: "[Stall] presGap=%.1fms capGap=%.1fms enqGap=%.1fms hostEnc=%.1fms prevHostEnc=%.1fms dec=%.1fms qAfter=%d",
                            gapMs,
                            capGapMs,
                            enqGapMs,
                            frame.hostEncodeMs,
                            prevEnc,
                            frame.decodeMs,
                            frameQueue.count
                        )
                    }
                }
            }
            lastPresentTargetTs = targetTs
        } else if needsRedrawLastFrame, let cached = lastPresentedFrame {
            consecutiveDeepTicks = 0
            needsRedrawLastFrame = false
            selectedFrame = cached
            isRedraw = true
        } else {
            consecutiveDeepTicks = 0
        }

        if targetTs - statsWindowStart >= 10.0 {
            let enq = statsEnqueued
            let pres = statsPresented
            let drop = statsDropped
            let dup = statsRepeatedVSyncs
            let pacing = framePacingEnabled
            let period = smoothedDisplayPeriod
            let gaps = presentGapsMs
            let maxCap = statsMaxCapGapMs
            let maxEnc = statsMaxHostEncMs
            let maxDec = statsMaxDecMs

            statsWindowStart = targetTs
            statsEnqueued = 0
            statsPresented = 0
            statsDropped = 0
            statsRepeatedVSyncs = 0
            presentGapsMs.removeAll(keepingCapacity: true)
            statsMaxCapGapMs = 0
            statsMaxHostEncMs = 0
            statsMaxDecMs = 0

            if enq >= 10 {
                let sorted = gaps.sorted()
                let p95: Double
                let p99: Double
                let maxMs: Double
                if !sorted.isEmpty {
                    let idx95 = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))
                    let idx99 = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.99))
                    p95 = sorted[idx95]
                    p99 = sorted[idx99]
                    maxMs = sorted[sorted.count - 1]
                } else {
                    p95 = 0
                    p99 = 0
                    maxMs = 0
                }
                let isAnomalous = (maxMs >= 50.0 || p99 > 20.0 || (pres > 0 && drop > 25))
                if isAnomalous {
                    let displayHz = period > 0 ? Int((1.0 / period).rounded()) : 0
                    let p95Str = String(format: "%.1f", p95)
                    let p99Str = String(format: "%.1f", p99)
                    let maxStr = String(format: "%.1f", maxMs)
                    let maxCapStr = String(format: "%.1f", maxCap)
                    let maxEncStr = String(format: "%.1f", maxEnc)
                    let maxDecStr = String(format: "%.1f", maxDec)
                    statsLogMessage = "[RenderStats] mode=\(pacing ? "pacing" : "low_latency") enq=\(enq) pres=\(pres) drop=\(drop) dup=\(dup) p95=\(p95Str)ms p99=\(p99Str)ms max=\(maxStr)ms maxCap=\(maxCapStr)ms maxEnc=\(maxEncStr)ms maxDec=\(maxDecStr)ms displayHz=\(displayHz)"
                }
            }
        }
        frameLock.unlock()

        if let stall = stallLogMessage {
            ClientLogger.shared.warn(stall)
        }
        if let msg = statsLogMessage {
            ClientLogger.shared.info(msg)
        }

        guard let frame = selectedFrame else {
            return
        }
        _ = isRedraw

        autoreleasepool {
            guard let cache = textureCache else { return }

            let pb = frame.pixelBuffer
            let hdr10 = frame.isHdr10

            let yW = CVPixelBufferGetWidthOfPlane(pb, 0)
            let yH = CVPixelBufferGetHeightOfPlane(pb, 0)
            let uvW = CVPixelBufferGetWidthOfPlane(pb, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(pb, 1)
            if yW != lastRenderedVideoWidth || yH != lastRenderedVideoHeight {
                lastRenderedVideoWidth = yW
                lastRenderedVideoHeight = yH
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.videoWidth = yW
                    self.videoHeight = yH
                    self.updateDrawableSize()
                }
            }

            let yFmt: MTLPixelFormat = hdr10 ? .r16Unorm : .r8Unorm
            let uvFmt: MTLPixelFormat = hdr10 ? .rg16Unorm : .rg8Unorm

            var yTexRef: CVMetalTexture?
            var uvTexRef: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pb, nil, yFmt, yW, yH, 0, &yTexRef) == kCVReturnSuccess,
                  CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pb, nil, uvFmt, uvW, uvH, 1, &uvTexRef) == kCVReturnSuccess,
                  let yTex = yTexRef.flatMap({ CVMetalTextureGetTexture($0) }),
                  let uvTex = uvTexRef.flatMap({ CVMetalTextureGetTexture($0) }),
                  let cmdBuf = commandQueue.makeCommandBuffer() else {
                return
            }

            let drawable = update.drawable
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = drawable.texture
            rpd.colorAttachments[0].loadAction = .clear
            rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
            rpd.colorAttachments[0].storeAction = .store

            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) {
                colorLock.lock()
                var uniforms = RenderUniformsSwift(
                    isHdr10: hdr10 ? 1 : 0,
                    sdrWhiteNits: sdrWhiteNits,
                    brightnessScale: brightnessScale
                )
                let keepAspect = renderPreserveAspectRatio
                colorLock.unlock()

                var scaleX: Float = 1.0
                var scaleY: Float = 1.0
                let texW = drawable.texture.width
                let texH = drawable.texture.height
                if keepAspect && yW > 0 && yH > 0 && texW > 0 && texH > 0 {
                    let videoAspect = Float(yW) / Float(yH)
                    let drawableAspect = Float(texW) / Float(texH)
                    if drawableAspect > videoAspect + 1e-4 {
                        scaleX = videoAspect / drawableAspect
                    } else if videoAspect > drawableAspect + 1e-4 {
                        scaleY = drawableAspect / videoAspect
                    }
                }
                var vertexUniforms = VertexUniformsSwift(scaleX: scaleX, scaleY: scaleY)

                enc.setRenderPipelineState(pipelineState)
                enc.setVertexBytes(&vertexUniforms, length: MemoryLayout<VertexUniformsSwift>.size, index: 0)
                enc.setFragmentTexture(yTex, index: 0)
                enc.setFragmentTexture(uvTex, index: 1)
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<RenderUniformsSwift>.size, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                enc.endEncoding()
            }

            cmdBuf.present(drawable)
            cmdBuf.commit()
        }
    }

    // MARK: - Local Zero-Latency Hardware Cursor & Relative FPS Mouse Mode

    func applyRemoteCursorPosition(normX: UInt16, normY: UInt16) {
        DispatchQueue.main.async { [weak self] in
            self?.pendingWarpNormalizedPos = CGPoint(
                x: CGFloat(normX) / 65535.0,
                y: CGFloat(normY) / 65535.0
            )
        }
    }

    func applyRemoteCursor(visible: Bool,
                           hasBitmap: Bool,
                           width: UInt16,
                           height: UInt16,
                           hotspotX: Int16,
                           hotspotY: Int16,
                           bgraData: Data?) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.remoteCursorVisible = visible

            if !visible {
                if NSApp.isActive {
                    if !self.autoRelativeMouseEnabled {
                        self.cancelDeferredRelativeLock()
                        self.setLocalCursorHidden(true)
                    } else if !self.relativeMouseMode && self.isLeftMouseDown && self.leftMouseDownStartedInAbsoluteMode {
                        // Games like Golden Spatula / TFT hide the OS cursor while dragging a piece in 2D space.
                        // Keep 1:1 absolute mapping and only hide the local cursor until left mouse release confirms
                        // whether this was a drag or a 3D camera lock.
                        self.cancelDeferredRelativeLock()
                        self.setLocalCursorHidden(true)
                    } else if !self.relativeMouseMode {
                        self.setRelativeMouseMode(true)
                    }
                }
            } else {
                self.cancelDeferredRelativeLock()
                if self.relativeMouseMode {
                    self.setRelativeMouseMode(false)
                } else {
                    self.pendingWarpNormalizedPos = nil
                    self.setLocalCursorHidden(false)
                }
            }

            if hasBitmap, let data = bgraData, width > 0, height > 0 {
                let shape = CachedCursorShape(
                    bgra: data,
                    width: Int(width),
                    height: Int(height),
                    hotX: CGFloat(hotspotX),
                    hotY: CGFloat(hotspotY)
                )
                self.cachedCursorShape = shape
                let scale = self.currentCursorPointScale(cursorPixelSize: max(shape.width, shape.height))
                if let cursor = Self.makeCursor(bgra: shape.bgra,
                                                width: shape.width,
                                                height: shape.height,
                                                hotX: shape.hotX,
                                                hotY: shape.hotY,
                                                pointScale: scale) {
                    self.lastAppliedCursorScale = scale
                    self.currentRemoteCursor = cursor
                    if !self.relativeMouseMode && !self.localCursorHidden {
                        cursor.set()
                    }
                }
            }
        }
    }

    private func currentCursorPointScale(cursorPixelSize: Int) -> CGFloat {
        let backing = max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        let vw = CGFloat(videoWidth)
        let vh = CGFloat(videoHeight)
        let rawScale: CGFloat
        if vw > 0, vh > 0, bounds.width > 0, bounds.height > 0 {
            rawScale = min(bounds.width / vw, bounds.height / vh)
        } else {
            rawScale = 1.0 / backing
        }
        // Keep cursor box at least 24pt (~15pt arrow) in smaller windows and never enlarge beyond 1.0 pt/px.
        let minScale = max(24.0 / max(16.0, CGFloat(cursorPixelSize)), 0.35)
        return max(minScale, min(1.0, rawScale))
    }

    private func refreshScaledCursorIfNeeded() {
        guard let shape = cachedCursorShape else { return }
        let scale = currentCursorPointScale(cursorPixelSize: max(shape.width, shape.height))
        guard abs(scale - lastAppliedCursorScale) > 0.02 else { return }
        if let cursor = Self.makeCursor(bgra: shape.bgra,
                                        width: shape.width,
                                        height: shape.height,
                                        hotX: shape.hotX,
                                        hotY: shape.hotY,
                                        pointScale: scale) {
            lastAppliedCursorScale = scale
            currentRemoteCursor = cursor
            if !relativeMouseMode && !localCursorHidden {
                cursor.set()
            }
        }
    }

    private func cancelDeferredRelativeLock() {
        deferredRelativeLockWorkItem?.cancel()
        deferredRelativeLockWorkItem = nil
    }

    private func setLocalCursorHidden(_ hidden: Bool) {
        guard localCursorHidden != hidden else { return }
        localCursorHidden = hidden
        if hidden {
            NSCursor.hide()
        } else {
            NSCursor.unhide()
            currentRemoteCursor.set()
        }
    }

    private func videoContentRect() -> CGRect {
        guard preserveAspectRatio,
              videoWidth > 0, videoHeight > 0,
              bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let videoAspect = CGFloat(videoWidth) / CGFloat(videoHeight)
        let viewAspect = bounds.width / bounds.height
        if viewAspect > videoAspect + 1e-4 {
            let drawW = bounds.height * videoAspect
            return CGRect(x: (bounds.width - drawW) * 0.5, y: 0, width: drawW, height: bounds.height)
        } else if videoAspect > viewAspect + 1e-4 {
            let drawH = bounds.width / videoAspect
            return CGRect(x: 0, y: (bounds.height - drawH) * 0.5, width: bounds.width, height: drawH)
        }
        return bounds
    }

    private func warpLocalCursor(toNormalized ptNorm: CGPoint) {
        let rect = videoContentRect()
        guard let win = window,
              rect.width > 0,
              rect.height > 0,
              let primaryScreen = NSScreen.screens.first else {
            return
        }
        let nx = max(0.0, min(1.0, ptNorm.x))
        let ny = max(0.0, min(1.0, ptNorm.y))
        let viewPt = NSPoint(
            x: rect.minX + nx * rect.width,
            y: rect.minY + (1.0 - ny) * rect.height
        )
        let winPt = convert(viewPt, to: nil)
        let screenPt = win.convertPoint(toScreen: winPt)
        let cgPt = CGPoint(x: screenPt.x, y: primaryScreen.frame.height - screenPt.y)
        CGWarpMouseCursorPosition(cgPt)
    }

    func resetCursorState() {
        cancelDeferredRelativeLock()
        releaseAllPressedMouseButtons()
        pendingWarpNormalizedPos = nil
        remoteCursorVisible = true
        cachedCursorShape = nil
        lastAppliedCursorScale = 0
        currentRemoteCursor = .arrow
        setRelativeMouseMode(false)
    }

    func setRelativeMouseMode(_ enabled: Bool, keepHiddenIfRemoteHidden: Bool = false) {
        cancelDeferredRelativeLock()
        if enabled {
            pendingWarpNormalizedPos = nil
            if !relativeMouseMode {
                relativeMouseMode = true
                CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
                setLocalCursorHidden(true)
                onRelativeModeChanged?(true)
            } else {
                setLocalCursorHidden(true)
            }
        } else {
            if relativeMouseMode {
                relativeMouseMode = false
                if let warpPt = pendingWarpNormalizedPos {
                    pendingWarpNormalizedPos = nil
                    warpLocalCursor(toNormalized: warpPt)
                }
                CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
                onRelativeModeChanged?(false)
            }
            if keepHiddenIfRemoteHidden && !remoteCursorVisible && NSApp.isActive {
                setLocalCursorHidden(true)
            } else {
                setLocalCursorHidden(false)
            }
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        if !relativeMouseMode && !localCursorHidden {
            currentRemoteCursor.set()
        }
    }

    private static func makeCursor(bgra: Data,
                                   width: Int,
                                   height: Int,
                                   hotX: CGFloat,
                                   hotY: CGFloat,
                                   pointScale: CGFloat) -> NSCursor? {
        let pixelCount = width * height
        guard pixelCount > 0, bgra.count >= pixelCount * 4 else { return nil }

        // Guard against fully-transparent cursor bitmaps (which would make the cursor invisible!)
        // and premultiply BGRA cleanly for CoreGraphics premultipliedFirst.
        var premul = Data(count: pixelCount * 4)
        var hasVisiblePixel = false
        bgra.withUnsafeBytes { srcRaw in
            premul.withUnsafeMutableBytes { dstRaw in
                let src = srcRaw.bindMemory(to: UInt8.self)
                let dst = dstRaw.bindMemory(to: UInt8.self)
                for i in 0..<pixelCount {
                    let base = i * 4
                    let a = src[base + 3]
                    if a == 0 {
                        dst[base + 0] = 0
                        dst[base + 1] = 0
                        dst[base + 2] = 0
                        dst[base + 3] = 0
                    } else {
                        hasVisiblePixel = true
                        if a == 255 {
                            dst[base + 0] = src[base + 0]
                            dst[base + 1] = src[base + 1]
                            dst[base + 2] = src[base + 2]
                            dst[base + 3] = 255
                        } else {
                            let ai = UInt16(a)
                            dst[base + 0] = UInt8((UInt16(src[base + 0]) * ai + 127) / 255)
                            dst[base + 1] = UInt8((UInt16(src[base + 1]) * ai + 127) / 255)
                            dst[base + 2] = UInt8((UInt16(src[base + 2]) * ai + 127) / 255)
                            dst[base + 3] = a
                        }
                    }
                }
            }
        }
        guard hasVisiblePixel else {
            return nil
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
        guard let provider = CGDataProvider(data: premul as CFData),
              let cgImg = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else { return nil }
        let ptW = max(8.0, CGFloat(width) * pointScale)
        let ptH = max(8.0, CGFloat(height) * pointScale)
        let img = NSImage(cgImage: cgImg, size: NSSize(width: ptW, height: ptH))
        let clampedHotX = max(0, min(CGFloat(width - 1), hotX)) * pointScale
        let clampedHotY = max(0, min(CGFloat(height - 1), hotY)) * pointScale
        return NSCursor(image: img, hotSpot: NSPoint(x: clampedHotX, y: clampedHotY))
    }

    // MARK: - Mouse & Keyboard Events

    private func sendMouseMotion(_ event: NSEvent) {
        guard let core = core, core.isConnected, NSApp.isActive else { return }
        if relativeMouseMode {
            // Raw unaccelerated delta directly from HID event.
            let dx = Int16(clamping: Int(event.deltaX.rounded()))
            let dy = Int16(clamping: Int(event.deltaY.rounded()))
            if dx != 0 || dy != 0 {
                core.sendMouseRelDx(dx, dy: dy)
            }
        } else {
            let pt = convert(event.locationInWindow, from: nil)
            let rect = videoContentRect()
            guard rect.width > 0, rect.height > 0 else { return }
            let nx = max(0.0, min(1.0, (pt.x - rect.minX) / rect.width))
            // Flip Y because AppKit origin is bottom-left while Windows screen origin is top-left.
            let ny = max(0.0, min(1.0, 1.0 - ((pt.y - rect.minY) / rect.height)))
            core.sendMouseAbsX(UInt16((nx * 65535.0).rounded()),
                               y: UInt16((ny * 65535.0).rounded()))
        }
    }

    override func mouseMoved(with event: NSEvent) { sendMouseMotion(event) }
    override func mouseDragged(with event: NSEvent) { sendMouseMotion(event) }
    override func rightMouseDragged(with event: NSEvent) { sendMouseMotion(event) }
    override func otherMouseDragged(with event: NSEvent) { sendMouseMotion(event) }

    private func sendMouseButton(_ button: UInt8, pressed: Bool) {
        if pressed {
            pressedMouseButtons.insert(button)
        } else {
            pressedMouseButtons.remove(button)
        }
        core?.sendMouseButton(button, pressed: pressed)
    }

    func releaseAllPressedMouseButtons() {
        isLeftMouseDown = false
        leftMouseDownStartedInAbsoluteMode = false
        let held = pressedMouseButtons
        pressedMouseButtons.removeAll()
        guard !held.isEmpty, let core = core, core.isConnected else { return }
        for btn in held {
            core.sendMouseButton(btn, pressed: false)
        }
    }

    override func mouseDown(with event: NSEvent) {
        onMouseInteraction?()
        window?.makeFirstResponder(self)
        reconcileModifiers(with: event.modifierFlags)
        isLeftMouseDown = true
        leftMouseDownStartedInAbsoluteMode = !relativeMouseMode
        cancelDeferredRelativeLock()
        if !remoteCursorVisible && !relativeMouseMode {
            if autoRelativeMouseEnabled {
                setRelativeMouseMode(true)
            } else {
                setLocalCursorHidden(true)
            }
        }
        sendMouseButton(1, pressed: true)
    }

    override func mouseUp(with event: NSEvent) {
        let wasDragInAbsoluteMode = isLeftMouseDown && leftMouseDownStartedInAbsoluteMode && !relativeMouseMode
        isLeftMouseDown = false
        leftMouseDownStartedInAbsoluteMode = false
        sendMouseButton(1, pressed: false)

        if wasDragInAbsoluteMode && !remoteCursorVisible && autoRelativeMouseEnabled && NSApp.isActive {
            cancelDeferredRelativeLock()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.deferredRelativeLockWorkItem = nil
                if !self.remoteCursorVisible && !self.relativeMouseMode && !self.isLeftMouseDown &&
                   self.autoRelativeMouseEnabled && NSApp.isActive && self.window?.isKeyWindow == true {
                    self.setRelativeMouseMode(true)
                }
            }
            deferredRelativeLockWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120), execute: item)
        }
    }
    override func rightMouseDown(with event: NSEvent) {
        onMouseInteraction?()
        window?.makeFirstResponder(self)
        reconcileModifiers(with: event.modifierFlags)
        sendMouseButton(2, pressed: true)
    }
    override func rightMouseUp(with event: NSEvent) { sendMouseButton(2, pressed: false) }
    override func otherMouseDown(with event: NSEvent) {
        onMouseInteraction?()
        window?.makeFirstResponder(self)
        reconcileModifiers(with: event.modifierFlags)
        let btn: UInt8 = event.buttonNumber == 2 ? 3 : (event.buttonNumber == 3 ? 4 : 5)
        sendMouseButton(btn, pressed: true)
    }
    override func otherMouseUp(with event: NSEvent) {
        let btn: UInt8 = event.buttonNumber == 2 ? 3 : (event.buttonNumber == 3 ? 4 : 5)
        sendMouseButton(btn, pressed: false)
    }

    override func scrollWheel(with event: NSEvent) {
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 8.0 : 120.0
        let dx = Int16(clamping: Int((event.scrollingDeltaX * scale).rounded()))
        let dy = Int16(clamping: Int((event.scrollingDeltaY * scale).rounded()))
        if dx != 0 || dy != 0 {
            core?.sendMouseWheelDx(dx, dy: dy)
        }
    }

    private static let modifierMacKeyCodes: Set<UInt16> = [0x36, 0x37, 0x38, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E]

    private func sendMappedKey(macKeyCode: UInt16, mapping: WinKeyMapping, pressed: Bool) {
        guard let core = core, core.isConnected else {
            if !pressed {
                pressedRemoteKeys.removeValue(forKey: macKeyCode)
            }
            return
        }
        if pressed {
            pressedRemoteKeys[macKeyCode] = mapping
            core.sendKeyScancode(mapping.scancode, vkCode: mapping.vk, pressed: true, extended: mapping.extended)
        } else {
            let releaseMap = pressedRemoteKeys.removeValue(forKey: macKeyCode) ?? mapping
            core.sendKeyScancode(releaseMap.scancode, vkCode: releaseMap.vk, pressed: false, extended: releaseMap.extended)
        }
    }

    /// Release any remote keys we sent DOWN that were never released (e.g. Cmd+Tab, screenshot, fullscreen, focus loss).
    func releaseAllPressedKeys() {
        let held = pressedRemoteKeys
        pressedRemoteKeys.removeAll()
        commandPressedKeys.removeAll()
        activeModifierFlags = []
        guard !held.isEmpty, let core = core, core.isConnected else { return }

        // If LWin/RWin is being canceled due to macOS focus loss or local shortcut,
        // emit a harmless unassigned VK (0xFF) tap before Win KEYUP so Windows doesn't pop up the Start Menu.
        let hasHeldWinKey = held.values.contains { $0.vk == 0x5B || $0.vk == 0x5C }
        if hasHeldWinKey {
            core.sendKeyScancode(0, vkCode: 0xFF, pressed: true, extended: false)
            core.sendKeyScancode(0, vkCode: 0xFF, pressed: false, extended: false)
        }

        // Release regular keys first, then modifier keys.
        for (code, mapping) in held where !Self.modifierMacKeyCodes.contains(code) {
            core.sendKeyScancode(mapping.scancode, vkCode: mapping.vk, pressed: false, extended: mapping.extended)
        }
        for (code, mapping) in held where Self.modifierMacKeyCodes.contains(code) {
            core.sendKeyScancode(mapping.scancode, vkCode: mapping.vk, pressed: false, extended: mapping.extended)
        }
    }

    /// Releases non-modifier keys that were pressed while Command was held down,
    /// compensating for macOS AppKit suppressing keyUp events while Command is pressed.
    private func releaseCommandPressedKeys() {
        guard !commandPressedKeys.isEmpty else { return }
        let keys = commandPressedKeys
        commandPressedKeys.removeAll()
        for code in keys {
            if let heldMap = pressedRemoteKeys.removeValue(forKey: code),
               let core = core, core.isConnected {
                core.sendKeyScancode(heldMap.scancode, vkCode: heldMap.vk, pressed: false, extended: heldMap.extended)
            }
        }
    }

    /// Self-heal any modifier key currently held in macOS flags that Windows doesn't yet know is DOWN
    /// (e.g. after Cmd+Tab back to the stream window, local shortcut reset, or transient responder shift).
    private func ensureModifiersPressed(for flags: NSEvent.ModifierFlags) {
        let checks: [(NSEvent.ModifierFlags, UInt16, UInt16)] = [
            (.command, 0x37, 0x36),
            (.control, 0x3B, 0x3E),
            (.option, 0x3A, 0x3D),
            (.shift, 0x38, 0x3C),
        ]
        for (flag, leftCode, rightCode) in checks where flags.contains(flag) {
            if pressedRemoteKeys[leftCode] == nil && pressedRemoteKeys[rightCode] == nil {
                if let mapped = InputKeyMap.map(macKeyCode: leftCode, swapCommandToCtrl: swapCommandToCtrl) {
                    sendMappedKey(macKeyCode: leftCode, mapping: mapped, pressed: true)
                }
            }
        }
    }

    private func forwardCommandKeyDown(_ event: NSEvent) -> Bool {
        let kc = event.keyCode
        reconcileModifiers(with: event.modifierFlags)
        ensureModifiersPressed(for: event.modifierFlags)
        guard let mapped = InputKeyMap.map(macKeyCode: kc, swapCommandToCtrl: swapCommandToCtrl) else {
            return false
        }
        // macOS suppresses keyUp while Command is held. If this is a fresh non-repeat press of a key
        // already tracked as pressed, release it first so Windows receives KF_REPEAT = 0 (critical for Ctrl+W / Ctrl+T).
        if !event.isARepeat && pressedRemoteKeys[kc] != nil {
            sendMappedKey(macKeyCode: kc, mapping: mapped, pressed: false)
        }
        if !Self.modifierMacKeyCodes.contains(kc) {
            commandPressedKeys.insert(kc)
        }
        sendMappedKey(macKeyCode: kc, mapping: mapped, pressed: true)
        return true
    }

    /// Self-heal any modifier key whose physical macOS state is now UP while Windows still thinks it is DOWN.
    private func reconcileModifiers(with flags: NSEvent.ModifierFlags) {
        if !flags.contains(.command) {
            releaseCommandPressedKeys()
        }
        let checks: [(NSEvent.ModifierFlags, [UInt16])] = [
            (.command, [0x37, 0x36]),
            (.control, [0x3B, 0x3E]),
            (.option, [0x3A, 0x3D]),
            (.shift, [0x38, 0x3C]),
        ]
        var releasedWinMask = false
        for (flag, codes) in checks where !flags.contains(flag) {
            for code in codes {
                if let heldMap = pressedRemoteKeys.removeValue(forKey: code) {
                    if (heldMap.vk == 0x5B || heldMap.vk == 0x5C), !releasedWinMask, let core = core, core.isConnected {
                        core.sendKeyScancode(0, vkCode: 0xFF, pressed: true, extended: false)
                        core.sendKeyScancode(0, vkCode: 0xFF, pressed: false, extended: false)
                        releasedWinMask = true
                    }
                    core?.sendKeyScancode(heldMap.scancode, vkCode: heldMap.vk, pressed: false, extended: heldMap.extended)
                }
            }
        }
        activeModifierFlags = flags
    }

    private func isLocalMacShortcut(event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let kc = event.keyCode
        // Local Option+Command+{G, O, I, R, E} (Mouse Lock / HUD / Stats / IDR / Disconnect)
        if mods == [.option, .command] && (kc == 0x05 || kc == 0x1F || kc == 0x22 || kc == 0x0F || kc == 0x0E) { return true }
        // Native macOS Control+Command+F (Toggle Fullscreen)
        if mods == [.control, .command] && kc == 0x03 { return true }
        // Essential macOS App shortcuts: Cmd+Q (Quit -> handled by AppDelegate guard), and Cmd+H/M unless swapped to Ctrl+H/M.
        if mods == [.command] {
            if kc == 0x0C { return true }
            if !swapCommandToCtrl && (kc == 0x04 || kc == 0x2E) { return true }
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              let core = core, core.isConnected,
              window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }

        if isLocalMacShortcut(event: event) {
            // Release any modifier keys already forwarded (e.g. LWin from pressing Command)
            // before macOS intercepts the shortcut, preventing stuck modifiers on Windows.
            releaseAllPressedKeys()
            return false
        }

        // Forward Command+key combinations (e.g. Cmd+T/W/C/V when swapCommandToCtrl is enabled)
        // directly to Windows instead of letting AppKit beep or swallow them.
        if event.modifierFlags.contains(.command) {
            if forwardCommandKeyDown(event) {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        reconcileModifiers(with: event.modifierFlags)
        ensureModifiersPressed(for: event.modifierFlags)
        guard let mapped = InputKeyMap.map(macKeyCode: event.keyCode, swapCommandToCtrl: swapCommandToCtrl) else {
            return
        }
        sendMappedKey(macKeyCode: event.keyCode, mapping: mapped, pressed: true)
    }

    override func keyUp(with event: NSEvent) {
        reconcileModifiers(with: event.modifierFlags)
        let kc = event.keyCode
        commandPressedKeys.remove(kc)
        guard let mapped = InputKeyMap.map(macKeyCode: kc, swapCommandToCtrl: swapCommandToCtrl) else {
            return
        }
        if pressedRemoteKeys[kc] != nil {
            sendMappedKey(macKeyCode: kc, mapping: mapped, pressed: false)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        let newFlags = event.modifierFlags
        if !newFlags.contains(.command) {
            releaseCommandPressedKeys()
        }
        let keyCode = event.keyCode
        guard let mapped = InputKeyMap.map(macKeyCode: keyCode, swapCommandToCtrl: swapCommandToCtrl) else {
            reconcileModifiers(with: newFlags)
            return
        }
        let isDown: Bool
        switch keyCode {
        case 0x38, 0x3C: isDown = newFlags.contains(.shift)
        case 0x3B, 0x3E: isDown = newFlags.contains(.control)
        case 0x3A, 0x3D: isDown = newFlags.contains(.option)
        case 0x37, 0x36: isDown = newFlags.contains(.command)
        case 0x39: isDown = newFlags.contains(.capsLock)
        default: isDown = false
        }
        sendMappedKey(macKeyCode: keyCode, mapping: mapped, pressed: isDown)
        reconcileModifiers(with: newFlags)
    }
}

struct MetalStreamView: NSViewRepresentable {
    let viewRef: MetalStreamNSView

    func makeNSView(context: Context) -> MetalStreamNSView {
        viewRef
    }

    func updateNSView(_ nsView: MetalStreamNSView, context: Context) {}
}

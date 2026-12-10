import AudioToolbox
import CoreAudio
import Foundation
import os

/// Adaptive jitter-buffered CoreAudio output player for 48kHz stereo 16-bit lossless PCM.
/// - Reorders out-of-order UDP packets by sequence number (`seq`) in a pre-allocated 64-slot ring (320ms).
/// - Estimates network jitter from sender timestamps (`timestamp_us`, RFC 3550 EWMA + 2s P95-min peak):
///   stays at ~15ms on LAN, expands up to 85ms under cellular/VPN jitter, and decays smoothly when stable.
/// - Supports arbitrary CoreAudio render sizes (e.g. 512 frames ≈ 10.67ms) via intra-slot byte offset.
/// - Smooths packet loss (3-block ramped PLC decay -> re-buffer pre-roll) and host/client clock drift
///   (crossfaded 5ms skip or comfort-repeat) with zero heap allocations on the real-time audio thread.
final class AudioPlayer {
    private enum PlaybackState {
        case buffering
        case playing
    }

    // Fixed 5ms PCM16 stereo packet geometry (48kHz * 5ms = 240 stereo frames = 480 Int16 = 960 bytes).
    private let slotFrames = 240
    private let slotSamples = 480 // 240 * 2 channels
    private let slotBytes = 960   // 480 * 2 bytes
    private let crossfadeFrames = 72 // 1.5ms linear crossfade at splice boundaries

    // 64 pre-allocated 5ms slots = 320ms reorder window (power of 2 for bitmask indexing).
    private let slotCount = 64
    private let slotMask: UInt32 = 63

    // Adaptive target buffer bounds in 5ms slots:
    // 25ms (wired LAN: safely covers 10ms WASAPI batches + ~10.67ms CoreAudio 512-frame callbacks) /
    // 35ms (Bluetooth e.g. AirPods) .. 85ms (high jitter WAN/cellular).
    private let wiredMinTargetSlots = 5
    private let bluetoothMinTargetSlots = 7
    private let maxTargetSlots = 17
    private let maxExtraHeadroomSlots = 8 // Allow +40ms above target before gentle catch-up
    private let maxConsecutivePlcSlots = 3 // 15ms smooth fade to silence before re-buffering
    private let slowDriftTriggerBlocks = 200 // ~1.0s sustained low water -> insert 1 crossfaded block

    // 2-second relative transit delay sliding window (400 * 5ms = 2.0s) for P95 - min peak jitter.
    private let transitWindowCapacity = 400
    private let jitterUpdateStride = 20 // Recompute P95 every 20 packets (~100ms) on UDP thread

    // Audio route hot-swap control (serialized on `controlQueue`, never called under `lock`).
    private let controlQueue = DispatchQueue(label: "com.nnstream.audio.control", qos: .userInitiated)
    private let controlQueueKey = DispatchSpecificKey<UInt8>()
    private let routeDebounceSeconds: TimeInterval = 0.20
    private let restartRetryDelays: [TimeInterval] = [0.35, 0.70, 1.20, 2.00]
    private var isStarted = false
    private var lifecycleGeneration: UInt64 = 0
    private var configuredSampleRate: Double = 48000
    private var configuredChannels: UInt32 = 2
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var devicePropertyListenerBlock: AudioObjectPropertyListenerBlock?
    private var observedDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var activeDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var activeDeviceName: String = "none"
    private var activeDeviceSampleRate: Double = 0
    private var activeDeviceOutputChannels: UInt32 = 0
    private var pendingRestartWorkItem: DispatchWorkItem?
    private var pendingRestartForce = false
    private var pendingRestartReasons: [String] = []

    private var audioUnit: AudioComponentInstance?
    private var lock = os_unfair_lock()
    private var running = false

    // Pre-allocated real-time audio storage (accessed only under `lock`).
    private let slotBuffer: UnsafeMutablePointer<UInt8>
    private let slotSeq: UnsafeMutablePointer<UInt32>
    private let slotValid: UnsafeMutablePointer<Bool>
    private let lastGoodBlock: UnsafeMutablePointer<Int16>
    private let currentBlock: UnsafeMutablePointer<Int16>
    private let crossfadeSource: UnsafeMutablePointer<Int16>

    // Playback state machine (accessed only under `lock`).
    private var state: PlaybackState = .buffering
    private var hasSeqSync = false
    private var playSeq: UInt32 = 0
    private var highestReceivedSeq: UInt32 = 0
    private var activeMinTargetSlots = 5
    private var targetSlots = 5
    private var currentBlockValid = false
    private var slotByteOffset = 0
    private var hasLastGoodBlock = false
    private var consecutivePlcSlots = 0
    private var needFadeIn = true
    private var hasCrossfadeSource = false
    private var lowWaterStreakBlocks = 0

    // Diagnostic counters (incremented under `lock`, flushed at most once per 5s on UDP thread).
    private var statUnderrunPlcBlocks: UInt32 = 0
    private var statLostPlcBlocks: UInt32 = 0
    private var statRebufferCount: UInt32 = 0
    private var statSkipBlocks: UInt32 = 0
    private var statLateDroppedPackets: UInt32 = 0
    private var lastDiagFlushUs: UInt64 = 0

    // Jitter estimator state (accessed only from the single UDP receiver thread & reset in start()).
    private let transitWindow: UnsafeMutablePointer<Int64>
    private let transitSortScratch: UnsafeMutablePointer<Int64>
    private var hasJitterBaseline = false
    private var baseSendUs: UInt64 = 0
    private var baseRecvUs: UInt64 = 0
    private var prevRelTransitUs: Int64 = 0
    private var ewmaJitterMs: Double = 0.0
    private var p95PeakJitterMs: Double = 0.0
    private var smoothedTargetDelayMs: Double = 25.0
    private var transitWindowPos = 0
    private var transitWindowCount = 0
    private var packetsSinceJitterUpdate = 0

    init() {
        slotBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: slotCount * slotBytes)
        slotBuffer.initialize(repeating: 0, count: slotCount * slotBytes)
        slotSeq = UnsafeMutablePointer<UInt32>.allocate(capacity: slotCount)
        slotSeq.initialize(repeating: 0, count: slotCount)
        slotValid = UnsafeMutablePointer<Bool>.allocate(capacity: slotCount)
        slotValid.initialize(repeating: false, count: slotCount)

        lastGoodBlock = UnsafeMutablePointer<Int16>.allocate(capacity: slotSamples)
        lastGoodBlock.initialize(repeating: 0, count: slotSamples)
        currentBlock = UnsafeMutablePointer<Int16>.allocate(capacity: slotSamples)
        currentBlock.initialize(repeating: 0, count: slotSamples)
        crossfadeSource = UnsafeMutablePointer<Int16>.allocate(capacity: crossfadeFrames * 2)
        crossfadeSource.initialize(repeating: 0, count: crossfadeFrames * 2)

        transitWindow = UnsafeMutablePointer<Int64>.allocate(capacity: transitWindowCapacity)
        transitWindow.initialize(repeating: 0, count: transitWindowCapacity)
        transitSortScratch = UnsafeMutablePointer<Int64>.allocate(capacity: transitWindowCapacity)
        transitSortScratch.initialize(repeating: 0, count: transitWindowCapacity)

        controlQueue.setSpecific(key: controlQueueKey, value: 1)
    }

    deinit {
        stop()
        slotBuffer.deallocate()
        slotSeq.deallocate()
        slotValid.deallocate()
        lastGoodBlock.deallocate()
        currentBlock.deallocate()
        crossfadeSource.deallocate()
        transitWindow.deallocate()
        transitSortScratch.deallocate()
    }

    func start(sampleRate: Double = 48000, channels: UInt32 = 2) {
        onControlQueueSync {
            stopOnControlQueue()

            configuredSampleRate = sampleRate
            configuredChannels = channels
            isStarted = true
            lifecycleGeneration &+= 1

            resetJitterEstimator()
            installDefaultOutputListenerOnControlQueue()

            let deviceID = queryDefaultOutputDeviceID()
            attachDeviceListenersOnControlQueue(deviceID: deviceID)
            startAudioUnitOnControlQueue(
                preserveTargetSlots: false,
                retryAttempt: 0,
                reason: "initial_start"
            )
        }
    }

    func stop() {
        onControlQueueSync {
            stopOnControlQueue()
        }
    }

    // MARK: - Audio Route Hot-Swap & Lifecycle (controlQueue Only)

    private func onControlQueueSync(_ block: () -> Void) {
        if DispatchQueue.getSpecific(key: controlQueueKey) != nil {
            block()
        } else {
            controlQueue.sync(execute: block)
        }
    }

    private func stopOnControlQueue() {
        lifecycleGeneration &+= 1
        isStarted = false
        pendingRestartWorkItem?.cancel()
        pendingRestartWorkItem = nil
        pendingRestartForce = false
        pendingRestartReasons.removeAll()

        removeDeviceListenersOnControlQueue()
        removeDefaultOutputListenerOnControlQueue()
        teardownAudioUnitOnControlQueue()

        activeDeviceID = AudioDeviceID(kAudioObjectUnknown)
        activeDeviceName = "none"
        activeDeviceSampleRate = 0
        activeDeviceOutputChannels = 0
    }

    private func teardownAudioUnitOnControlQueue() {
        os_unfair_lock_lock(&lock)
        running = false
        let au = audioUnit
        audioUnit = nil
        os_unfair_lock_unlock(&lock)

        if let au = au {
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
        }
    }

    private func startAudioUnitOnControlQueue(
        preserveTargetSlots: Bool,
        retryAttempt: Int,
        reason: String
    ) {
        guard isStarted else { return }

        teardownAudioUnitOnControlQueue()

        os_unfair_lock_lock(&lock)
        resetPlaybackStateLocked(preserveTargetSlots: preserveTargetSlots)
        os_unfair_lock_unlock(&lock)

        let deviceID = queryDefaultOutputDeviceID()
        attachDeviceListenersOnControlQueue(deviceID: deviceID)

        if deviceID == AudioDeviceID(kAudioObjectUnknown) {
            activeDeviceID = AudioDeviceID(kAudioObjectUnknown)
            activeDeviceName = "none"
            activeDeviceSampleRate = 0
            activeDeviceOutputChannels = 0
            ClientLogger.shared.warn("Audio output unavailable (\(reason)): waiting for default output device")
            return
        }

        let devName = queryDeviceName(deviceID)
        let devRate = queryDeviceSampleRate(deviceID)
        let devChannels = queryDeviceOutputChannelCount(deviceID)
        let devIsBluetooth = queryDeviceIsBluetooth(deviceID)
        let floorSlots = devIsBluetooth ? bluetoothMinTargetSlots : wiredMinTargetSlots

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_DefaultOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        guard let comp = AudioComponentFindNext(nil, &desc) else {
            ClientLogger.shared.error("Audio output unit component not found (\(reason))")
            return
        }
        var unit: AudioComponentInstance?
        let newStatus = AudioComponentInstanceNew(comp, &unit)
        guard newStatus == noErr, let au = unit else {
            ClientLogger.shared.error("AudioComponentInstanceNew failed (\(reason)): status=\(newStatus)")
            scheduleRetryOnControlQueue(nextAttempt: retryAttempt + 1, reason: reason)
            return
        }

        let bytesPerFrame = configuredChannels * 2 // 16-bit PCM
        var asbd = AudioStreamBasicDescription(
            mSampleRate: configuredSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: configuredChannels,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        let fmtStatus = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &asbd,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )

        var cb = AURenderCallbackStruct(
            inputProc: { inRefCon, _, _, _, _, ioData in
                let player = Unmanaged<AudioPlayer>.fromOpaque(inRefCon).takeUnretainedValue()
                return player.renderCallback(ioData: ioData)
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )

        let cbStatus = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &cb,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )

        let initStatus = (fmtStatus == noErr && cbStatus == noErr) ? AudioUnitInitialize(au) : (fmtStatus != noErr ? fmtStatus : cbStatus)
        let startStatus = (initStatus == noErr) ? AudioOutputUnitStart(au) : initStatus
        guard startStatus == noErr else {
            if initStatus == noErr {
                AudioUnitUninitialize(au)
            }
            AudioComponentInstanceDispose(au)
            ClientLogger.shared.warn(
                "Audio output start failed (\(reason), device='\(devName)' id=\(deviceID) rate=\(Int(devRate))Hz): status=\(startStatus)"
            )
            scheduleRetryOnControlQueue(nextAttempt: retryAttempt + 1, reason: reason)
            return
        }

        os_unfair_lock_lock(&lock)
        activeMinTargetSlots = floorSlots
        targetSlots = preserveTargetSlots ? max(floorSlots, targetSlots) : floorSlots
        audioUnit = au
        running = true
        os_unfair_lock_unlock(&lock)

        activeDeviceID = deviceID
        activeDeviceName = devName
        activeDeviceSampleRate = devRate
        activeDeviceOutputChannels = devChannels
        ClientLogger.shared.info(
            "Audio output active (\(reason)): device='\(devName)' id=\(deviceID) rate=\(Int(devRate))Hz outCh=\(devChannels) bt=\(devIsBluetooth) minBuf=\(floorSlots * 5)ms"
        )
    }

    private func scheduleRetryOnControlQueue(nextAttempt: Int, reason: String) {
        guard isStarted, nextAttempt <= restartRetryDelays.count else {
            return
        }
        let delay = restartRetryDelays[nextAttempt - 1]
        let gen = lifecycleGeneration
        pendingRestartWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isStarted, self.lifecycleGeneration == gen else { return }
            self.pendingRestartWorkItem = nil
            self.startAudioUnitOnControlQueue(
                preserveTargetSlots: true,
                retryAttempt: nextAttempt,
                reason: "\(reason)_retry\(nextAttempt)"
            )
        }
        pendingRestartWorkItem = work
        controlQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleRouteRestartOnControlQueue(reason: String, force: Bool) {
        guard isStarted else { return }
        if force {
            pendingRestartForce = true
        }
        if !pendingRestartReasons.contains(reason) {
            pendingRestartReasons.append(reason)
        }
        pendingRestartWorkItem?.cancel()
        let gen = lifecycleGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isStarted, self.lifecycleGeneration == gen else { return }
            let reasons = self.pendingRestartReasons.isEmpty ? reason : self.pendingRestartReasons.joined(separator: "+")
            let shouldForce = self.pendingRestartForce
            self.pendingRestartWorkItem = nil
            self.pendingRestartForce = false
            self.pendingRestartReasons.removeAll()

            let newDeviceID = self.queryDefaultOutputDeviceID()
            let newRate = (newDeviceID != AudioDeviceID(kAudioObjectUnknown)) ? self.queryDeviceSampleRate(newDeviceID) : 0
            let newChannels = (newDeviceID != AudioDeviceID(kAudioObjectUnknown)) ? self.queryDeviceOutputChannelCount(newDeviceID) : 0

            os_unfair_lock_lock(&self.lock)
            let isCurrentlyRunning = self.running
            os_unfair_lock_unlock(&self.lock)

            let topologyChanged = (newDeviceID != self.activeDeviceID)
                || (abs(newRate - self.activeDeviceSampleRate) > 1.0)
                || (newChannels != self.activeDeviceOutputChannels)

            if !shouldForce && isCurrentlyRunning && !topologyChanged {
                return
            }

            let oldName = self.activeDeviceName
            let newName = (newDeviceID != AudioDeviceID(kAudioObjectUnknown))
                ? self.queryDeviceName(newDeviceID)
                : "none"
            ClientLogger.shared.info(
                "Audio route change (\(reasons)): '\(oldName)' (\(Int(self.activeDeviceSampleRate))Hz/\(self.activeDeviceOutputChannels)ch) -> '\(newName)' (\(Int(newRate))Hz/\(newChannels)ch)"
            )

            self.startAudioUnitOnControlQueue(
                preserveTargetSlots: true,
                retryAttempt: 0,
                reason: "hot_swap:\(reasons)"
            )
        }
        pendingRestartWorkItem = work
        controlQueue.asyncAfter(deadline: .now() + routeDebounceSeconds, execute: work)
    }

    private func installDefaultOutputListenerOnControlQueue() {
        removeDefaultOutputListenerOnControlQueue()

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleRouteRestartOnControlQueue(reason: "default_device", force: true)
        }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            controlQueue,
            block
        )
        if status == noErr {
            defaultOutputListenerBlock = block
        } else {
            ClientLogger.shared.warn("Failed to register default audio output listener: status=\(status)")
        }
    }

    private func removeDefaultOutputListenerOnControlQueue() {
        guard let block = defaultOutputListenerBlock else { return }
        defaultOutputListenerBlock = nil
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            controlQueue,
            block
        )
    }

    private func attachDeviceListenersOnControlQueue(deviceID: AudioDeviceID) {
        guard deviceID != observedDeviceID else { return }
        removeDeviceListenersOnControlQueue()
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return }

        let block: AudioObjectPropertyListenerBlock = { [weak self] numAddresses, addresses in
            guard let self = self else { return }
            var sawAlive = false
            var sawSampleRate = false
            var sawStreamConfig = false
            for i in 0..<Int(numAddresses) {
                switch addresses[i].mSelector {
                case kAudioDevicePropertyDeviceIsAlive:
                    sawAlive = true
                case kAudioDevicePropertyNominalSampleRate:
                    sawSampleRate = true
                case kAudioDevicePropertyStreamConfiguration:
                    sawStreamConfig = true
                default:
                    break
                }
            }
            if sawAlive {
                self.scheduleRouteRestartOnControlQueue(reason: "device_alive", force: true)
            }
            if sawSampleRate {
                self.scheduleRouteRestartOnControlQueue(reason: "sample_rate", force: false)
            }
            if sawStreamConfig {
                self.scheduleRouteRestartOnControlQueue(reason: "stream_config", force: false)
            }
        }

        let properties = observedDevicePropertyAddresses()
        var registeredAny = false
        for var addr in properties {
            if AudioObjectAddPropertyListenerBlock(deviceID, &addr, controlQueue, block) == noErr {
                registeredAny = true
            }
        }
        if registeredAny {
            observedDeviceID = deviceID
            devicePropertyListenerBlock = block
        }
    }

    private func removeDeviceListenersOnControlQueue() {
        guard observedDeviceID != AudioDeviceID(kAudioObjectUnknown),
              let block = devicePropertyListenerBlock else {
            observedDeviceID = AudioDeviceID(kAudioObjectUnknown)
            devicePropertyListenerBlock = nil
            return
        }
        let devID = observedDeviceID
        observedDeviceID = AudioDeviceID(kAudioObjectUnknown)
        devicePropertyListenerBlock = nil

        for var addr in observedDevicePropertyAddresses() {
            AudioObjectRemovePropertyListenerBlock(devID, &addr, controlQueue, block)
        }
    }

    private func observedDevicePropertyAddresses() -> [AudioObjectPropertyAddress] {
        [
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
        ]
    }

    private func queryDefaultOutputDeviceID() -> AudioDeviceID {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        return (status == noErr) ? deviceID : AudioDeviceID(kAudioObjectUnknown)
    }

    private func queryDeviceName(_ deviceID: AudioDeviceID) -> String {
        var nameRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &nameRef)
        if status == noErr, let str = nameRef?.takeRetainedValue() as String? {
            return str
        }
        return "Device#\(deviceID)"
    }

    private func queryDeviceSampleRate(_ deviceID: AudioDeviceID) -> Double {
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate)
        return (status == noErr) ? rate : 0
    }

    private func queryDeviceOutputChannelCount(_ deviceID: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let ablPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        var totalChannels: UInt32 = 0
        for buf in buffers {
            totalChannels += buf.mNumberChannels
        }
        return totalChannels
    }

    private func queryDeviceIsBluetooth(_ deviceID: AudioDeviceID) -> Bool {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport)
        guard status == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth ||
               transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// Enqueues a single 5ms stereo PCM16 packet from the UDP receiver thread.
    /// `isRecovered` suppresses jitter stats for FEC-recovered packets whose arrival is inherently delayed.
    func enqueuePCM16(_ data: Data, seq: UInt32, timestampUs: UInt64, isRecovered: Bool = false) {
        guard data.count == slotBytes else { return }

        os_unfair_lock_lock(&lock)
        let currentMinSlots = activeMinTargetSlots
        let isRunningNow = running
        os_unfair_lock_unlock(&lock)
        guard isRunningNow else { return }

        // Update jitter estimator outside the audio lock (single-producer UDP thread).
        let nowUs = DispatchTime.now().uptimeNanoseconds / 1000
        var updatedTargetSlots: Int? = nil
        if !isRecovered && timestampUs > 0 {
            updatedTargetSlots = updateJitterEstimator(
                sendUs: timestampUs,
                recvUs: nowUs,
                minSlots: currentMinSlots
            )
        }

        var diagLogMessage: String? = nil

        os_unfair_lock_lock(&lock)
        if running {
            if let newTarget = updatedTargetSlots {
                targetSlots = max(activeMinTargetSlots, newTarget)
            }

            var acceptPacket = true
            if !hasSeqSync {
                clearSlotsLocked()
                playSeq = seq
                highestReceivedSeq = seq
                hasSeqSync = true
                state = .buffering
                currentBlockValid = false
                slotByteOffset = 0
                consecutivePlcSlots = 0
                lowWaterStreakBlocks = 0
                needFadeIn = true
                hasCrossfadeSource = false
            } else {
                let diff = seqDiff(seq, playSeq)
                if diff < -Int32(slotCount) || diff >= Int32(slotCount) {
                    // Large sequence discontinuity (e.g. host restarted audio capture) -> clean resync.
                    clearSlotsLocked()
                    playSeq = seq
                    highestReceivedSeq = seq
                    state = .buffering
                    currentBlockValid = false
                    slotByteOffset = 0
                    consecutivePlcSlots = 0
                    lowWaterStreakBlocks = 0
                    needFadeIn = true
                    hasCrossfadeSource = false
                } else if diff < 0 {
                    // Packet arrived after its playback time slot already passed.
                    statLateDroppedPackets &+= 1
                    acceptPacket = false
                }
            }

            if acceptPacket {
                let idx = Int(seq & slotMask)
                if !(slotValid[idx] && slotSeq[idx] == seq) {
                    data.withUnsafeBytes { raw in
                        guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        slotBuffer.advanced(by: idx * slotBytes).update(from: src, count: slotBytes)
                    }
                    slotSeq[idx] = seq
                    slotValid[idx] = true

                    if seqDiff(seq, highestReceivedSeq) > 0 {
                        highestReceivedSeq = seq
                    }
                }
            }

            if lastDiagFlushUs == 0 {
                lastDiagFlushUs = nowUs
            } else if nowUs >= lastDiagFlushUs + 5_000_000 {
                lastDiagFlushUs = nowUs
                let uPlc = statUnderrunPlcBlocks
                let lPlc = statLostPlcBlocks
                let rebuf = statRebufferCount
                let skips = statSkipBlocks
                let late = statLateDroppedPackets
                statUnderrunPlcBlocks = 0
                statLostPlcBlocks = 0
                statRebufferCount = 0
                statSkipBlocks = 0
                statLateDroppedPackets = 0
                if uPlc > 0 || lPlc > 0 || rebuf > 0 || skips > 0 || late > 0 {
                    let tMs = targetSlots * 5
                    diagLogMessage =
                        "[AudioStats] underrun_plc=\(uPlc) lost_plc=\(lPlc) rebuffer=\(rebuf) skip=\(skips) late_drop=\(late) target=\(tMs)ms"
                }
            }
        }
        os_unfair_lock_unlock(&lock)

        if let msg = diagLogMessage {
            ClientLogger.shared.warn(msg)
        }
    }

    // MARK: - Jitter Estimator (UDP Receiver Thread Only)

    private func resetJitterEstimator() {
        hasJitterBaseline = false
        baseSendUs = 0
        baseRecvUs = 0
        prevRelTransitUs = 0
        ewmaJitterMs = 0.0
        p95PeakJitterMs = 0.0
        smoothedTargetDelayMs = Double(wiredMinTargetSlots * 5)
        transitWindowPos = 0
        transitWindowCount = 0
        packetsSinceJitterUpdate = 0
    }

    private func updateJitterEstimator(sendUs: UInt64, recvUs: UInt64, minSlots: Int) -> Int? {
        if !hasJitterBaseline {
            baseSendUs = sendUs
            baseRecvUs = recvUs
            prevRelTransitUs = 0
            hasJitterBaseline = true
            transitWindow[0] = 0
            transitWindowPos = 1
            transitWindowCount = 1
            packetsSinceJitterUpdate = 1
            return nil
        }

        let dRecv = Int64(bitPattern: recvUs &- baseRecvUs)
        let dSend = Int64(bitPattern: sendUs &- baseSendUs)
        let relTransitUs = dRecv - dSend

        // Re-anchor if clocks jumped by > 2 seconds (e.g. sender capture reinitialized).
        if abs(relTransitUs - prevRelTransitUs) > 2_000_000 {
            baseSendUs = sendUs
            baseRecvUs = recvUs
            prevRelTransitUs = 0
            transitWindow[0] = 0
            transitWindowPos = 1
            transitWindowCount = 1
            packetsSinceJitterUpdate = 1
            return nil
        }

        // RFC 3550 EWMA jitter from consecutive relative transit time deltas (eliminates fixed clock offset
        // and WASAPI 10ms dual-packet send batching).
        let deltaMs = Double(abs(relTransitUs - prevRelTransitUs)) / 1000.0
        ewmaJitterMs += (deltaMs - ewmaJitterMs) / 16.0
        prevRelTransitUs = relTransitUs

        transitWindow[transitWindowPos] = relTransitUs
        transitWindowPos += 1
        if transitWindowPos >= transitWindowCapacity {
            transitWindowPos = 0
        }
        if transitWindowCount < transitWindowCapacity {
            transitWindowCount += 1
        }

        packetsSinceJitterUpdate += 1
        guard packetsSinceJitterUpdate >= jitterUpdateStride else {
            return nil
        }
        packetsSinceJitterUpdate = 0

        // Compute 2-second peak jitter = P95 - min using pre-allocated scratch buffer (zero heap alloc).
        let n = transitWindowCount
        if n >= 4 {
            transitSortScratch.update(from: transitWindow, count: n)
            var scratchBuf = UnsafeMutableBufferPointer(start: transitSortScratch, count: n)
            scratchBuf.sort()
            let minVal = scratchBuf[0]
            let p95Idx = min(n - 1, (n * 95) / 100)
            let p95Val = scratchBuf[p95Idx]
            p95PeakJitterMs = Double(max(0, p95Val - minVal)) / 1000.0
        } else {
            p95PeakJitterMs = 0.0
        }

        let jitterMarginMs = max(2.5 * ewmaJitterMs, p95PeakJitterMs)
        let minDelayMs = Double(minSlots * 5)
        let maxDelayMs = Double(maxTargetSlots * 5)
        let rawTargetMs = min(maxDelayMs, max(minDelayMs, minDelayMs + jitterMarginMs))

        // Fast attack on jitter spikes (or Bluetooth floor raise), gentle decay (~5ms/s) when calmer.
        if rawTargetMs >= smoothedTargetDelayMs {
            smoothedTargetDelayMs = rawTargetMs
        } else {
            smoothedTargetDelayMs = max(rawTargetMs, smoothedTargetDelayMs - 0.5)
        }

        let slots = Int((smoothedTargetDelayMs / 5.0).rounded())
        return max(minSlots, min(maxTargetSlots, slots))
    }

    // MARK: - Playback State Machine & CoreAudio Render Callback

    private func resetPlaybackStateLocked(preserveTargetSlots: Bool = false) {
        clearSlotsLocked()
        state = .buffering
        hasSeqSync = false
        playSeq = 0
        highestReceivedSeq = 0
        if preserveTargetSlots {
            targetSlots = max(activeMinTargetSlots, targetSlots)
        } else {
            targetSlots = activeMinTargetSlots
        }
        currentBlockValid = false
        slotByteOffset = 0
        hasLastGoodBlock = false
        consecutivePlcSlots = 0
        needFadeIn = true
        hasCrossfadeSource = false
        lowWaterStreakBlocks = 0
        statUnderrunPlcBlocks = 0
        statLostPlcBlocks = 0
        statRebufferCount = 0
        statSkipBlocks = 0
        statLateDroppedPackets = 0
        lastDiagFlushUs = 0
        memset(lastGoodBlock, 0, slotBytes)
        memset(currentBlock, 0, slotBytes)
        memset(crossfadeSource, 0, crossfadeFrames * 4)
    }

    private func clearSlotsLocked() {
        for i in 0..<slotCount {
            slotValid[i] = false
        }
    }

    @inline(__always)
    private func seqDiff(_ a: UInt32, _ b: UInt32) -> Int32 {
        return Int32(bitPattern: a &- b)
    }

    /// Counts how many valid packets currently reside in [playSeq .. highestReceivedSeq].
    private func countValidQueuedSlotsLocked() -> Int {
        guard hasSeqSync else { return 0 }
        let span = Int(seqDiff(highestReceivedSeq, playSeq)) + 1
        if span <= 0 { return 0 }
        let limit = min(span, slotCount)
        var count = 0
        for offset in 0..<limit {
            let s = playSeq &+ UInt32(offset)
            let idx = Int(s & slotMask)
            if slotValid[idx] && slotSeq[idx] == s {
                count += 1
            }
        }
        return count
    }

    /// Populates `currentBlock` with the next 5ms (960 bytes) of PCM16 audio, or returns false if buffering.
    private func prepareNextBlockLocked() -> Bool {
        if state == .buffering {
            guard hasSeqSync else { return false }
            // Advance playSeq past any leading missing slots so playback always begins on a valid packet.
            while seqDiff(highestReceivedSeq, playSeq) >= 0 {
                let idx = Int(playSeq & slotMask)
                if slotValid[idx] && slotSeq[idx] == playSeq {
                    break
                }
                playSeq &+= 1
            }

            let span = Int(seqDiff(highestReceivedSeq, playSeq)) + 1
            let validCount = countValidQueuedSlotsLocked()
            guard span >= targetSlots && validCount >= max(2, targetSlots - 1) else {
                return false
            }

            // If a burst already stacked well past targetSlots during pre-roll, trim playSeq
            // forward so we start playing right at targetSlots latency.
            if span > targetSlots + 2 {
                let newPlaySeq = highestReceivedSeq &- UInt32(targetSlots - 1)
                var s = playSeq
                while seqDiff(newPlaySeq, s) > 0 {
                    let idx = Int(s & slotMask)
                    if slotValid[idx] && slotSeq[idx] == s {
                        slotValid[idx] = false
                    }
                    s &+= 1
                }
                playSeq = newPlaySeq
            }

            state = .playing
            consecutivePlcSlots = 0
            lowWaterStreakBlocks = 0
            needFadeIn = true
            hasCrossfadeSource = false
        }

        // Playing state: inspect current queue depth ahead of playSeq.
        let queuedSpan = hasSeqSync ? max(0, Int(seqDiff(highestReceivedSeq, playSeq)) + 1) : 0
        let maxAllowedSlots = targetSlots + maxExtraHeadroomSlots

        // 1. Fast-host drift / burst catch-up: smoothly skip 1 slot (5ms) with crossfade.
        if queuedSpan > maxAllowedSlots {
            statSkipBlocks &+= 1
            lowWaterStreakBlocks = 0
            captureCrossfadeTailFromCurrentOrLastLocked()
            if queuedSpan > targetSlots + 24 {
                // Extreme backlog recovery (> +120ms): jump cleanly back to targetSlots.
                let newPlaySeq = highestReceivedSeq &- UInt32(targetSlots - 1)
                var s = playSeq
                while seqDiff(newPlaySeq, s) > 0 {
                    let idx = Int(s & slotMask)
                    if slotValid[idx] && slotSeq[idx] == s {
                        slotValid[idx] = false
                    }
                    s &+= 1
                }
                playSeq = newPlaySeq
            } else {
                // Normal smooth catch-up: skip only 1 single 5ms slot per block.
                let skipIdx = Int(playSeq & slotMask)
                if slotValid[skipIdx] && slotSeq[skipIdx] == playSeq {
                    slotValid[skipIdx] = false
                }
                playSeq &+= 1
            }
            needFadeIn = true
        }

        // 2. Proactive water-level expansion (when jitter raises targetSlots) & slow-host clock drift
        //    compensation: if queue stays strictly below targetSlots while packets arrive cleanly,
        //    insert 1 crossfaded 5ms repeat block before hitting a real underrun.
        let postCatchupSpan = hasSeqSync ? max(0, Int(seqDiff(highestReceivedSeq, playSeq)) + 1) : 0
        let currentIdx = Int(playSeq & slotMask)
        let currentPresent = hasSeqSync && slotValid[currentIdx] && slotSeq[currentIdx] == playSeq
        if currentPresent && consecutivePlcSlots == 0 && postCatchupSpan < targetSlots && hasLastGoodBlock {
            lowWaterStreakBlocks += 1
            let deficit = targetSlots - postCatchupSpan
            let triggerBlocks = (deficit >= 3) ? 30 : slowDriftTriggerBlocks
            if lowWaterStreakBlocks >= triggerBlocks {
                lowWaterStreakBlocks = 0
                synthesizeClockDriftComfortBlockLocked()
                currentBlockValid = true
                slotByteOffset = 0
                return true
            }
        } else {
            lowWaterStreakBlocks = 0
        }

        // 3. Normal playback: consume `playSeq` if present.
        if currentPresent {
            let srcRaw = slotBuffer.advanced(by: currentIdx * slotBytes)
            memcpy(currentBlock, srcRaw, slotBytes)
            memcpy(lastGoodBlock, srcRaw, slotBytes)
            slotValid[currentIdx] = false
            hasLastGoodBlock = true

            if needFadeIn {
                applyCrossfadeInToCurrentBlockLocked()
                needFadeIn = false
                hasCrossfadeSource = false
            }

            playSeq &+= 1
            consecutivePlcSlots = 0
            currentBlockValid = true
            slotByteOffset = 0
            return true
        }

        // 4. Missing slot: smooth exponential decay PLC for up to 3 blocks (15ms), then re-buffer.
        //    Distinguish true packet loss (newer packets already arrived -> advance playSeq past the gap)
        //    from a transient underrun (no newer packet yet -> hold playSeq so packets arriving 1ms later
        //    are played smoothly instead of being discarded as late).
        let hasNewerPacket = hasSeqSync && seqDiff(highestReceivedSeq, playSeq) > 0
        consecutivePlcSlots += 1
        lowWaterStreakBlocks = 0

        if consecutivePlcSlots <= maxConsecutivePlcSlots && hasLastGoodBlock {
            if hasNewerPacket {
                statLostPlcBlocks &+= 1
            } else {
                statUnderrunPlcBlocks &+= 1
            }
            let startGain: Float
            let endGain: Float
            switch consecutivePlcSlots {
            case 1:
                startGain = 1.00
                endGain = 0.75
            case 2:
                startGain = 0.75
                endGain = 0.40
            default:
                startGain = 0.40
                endGain = 0.00
            }
            synthesizePlcBlockLocked(startGain: startGain, endGain: endGain)
            saveTailOfCurrentBlockForCrossfadeLocked()
            needFadeIn = true
            if hasNewerPacket {
                playSeq &+= 1
            }
            currentBlockValid = true
            slotByteOffset = 0
            return true
        }

        // 4th consecutive missing block (after 15ms fade to zero): transition to pre-roll buffering.
        statRebufferCount &+= 1
        state = .buffering
        needFadeIn = true
        hasCrossfadeSource = false
        currentBlockValid = false
        slotByteOffset = 0
        if hasSeqSync && seqDiff(highestReceivedSeq, playSeq) < 0 {
            // Playback cursor ran past all received packets -> re-anchor on the next packet.
            hasSeqSync = false
            clearSlotsLocked()
        }
        return false
    }

    private func captureCrossfadeTailFromCurrentOrLastLocked() {
        let skippedIdx = Int(playSeq & slotMask)
        if slotValid[skippedIdx] && slotSeq[skippedIdx] == playSeq {
            // Blend from the beginning of the skipped slot (which was about to play) into the next slot.
            memcpy(crossfadeSource, slotBuffer.advanced(by: skippedIdx * slotBytes), crossfadeFrames * 4)
            hasCrossfadeSource = true
        } else if hasLastGoodBlock {
            let tailStartSample = (slotFrames - crossfadeFrames) * 2
            memcpy(crossfadeSource, lastGoodBlock.advanced(by: tailStartSample), crossfadeFrames * 4)
            hasCrossfadeSource = true
        } else {
            hasCrossfadeSource = false
        }
    }

    private func saveTailOfCurrentBlockForCrossfadeLocked() {
        let tailStartSample = (slotFrames - crossfadeFrames) * 2
        memcpy(crossfadeSource, currentBlock.advanced(by: tailStartSample), crossfadeFrames * 4)
        hasCrossfadeSource = true
    }

    private func applyCrossfadeInToCurrentBlockLocked() {
        let invN = 1.0 / Float(crossfadeFrames)
        if hasCrossfadeSource {
            for f in 0..<crossfadeFrames {
                let wIn = Float(f + 1) * invN
                let wOut = 1.0 - wIn
                let i0 = f * 2
                let i1 = i0 + 1
                let l = Float(crossfadeSource[i0]) * wOut + Float(currentBlock[i0]) * wIn
                let r = Float(crossfadeSource[i1]) * wOut + Float(currentBlock[i1]) * wIn
                currentBlock[i0] = clampInt16(l)
                currentBlock[i1] = clampInt16(r)
            }
        } else {
            // Clean 1.5ms fade-in from silence (e.g. exiting buffering).
            for f in 0..<crossfadeFrames {
                let wIn = Float(f + 1) * invN
                let i0 = f * 2
                let i1 = i0 + 1
                currentBlock[i0] = clampInt16(Float(currentBlock[i0]) * wIn)
                currentBlock[i1] = clampInt16(Float(currentBlock[i1]) * wIn)
            }
        }
    }

    private func synthesizePlcBlockLocked(startGain: Float, endGain: Float) {
        let invN = 1.0 / Float(slotFrames)
        let delta = endGain - startGain
        for f in 0..<slotFrames {
            let g = startGain + delta * (Float(f + 1) * invN)
            let i0 = f * 2
            let i1 = i0 + 1
            currentBlock[i0] = clampInt16(Float(lastGoodBlock[i0]) * g)
            currentBlock[i1] = clampInt16(Float(lastGoodBlock[i1]) * g)
        }
    }

    /// Repeats `lastGoodBlock` with a 1.5ms crossfade at its start and saves its tail for the next real block.
    private func synthesizeClockDriftComfortBlockLocked() {
        memcpy(currentBlock, lastGoodBlock, slotBytes)
        let tailStartSample = (slotFrames - crossfadeFrames) * 2
        memcpy(crossfadeSource, lastGoodBlock.advanced(by: tailStartSample), crossfadeFrames * 4)
        hasCrossfadeSource = true
        applyCrossfadeInToCurrentBlockLocked()
        saveTailOfCurrentBlockForCrossfadeLocked()
        needFadeIn = true
    }

    @inline(__always)
    private func clampInt16(_ v: Float) -> Int16 {
        if v >= 32767.0 { return 32767 }
        if v <= -32768.0 { return -32768 }
        return Int16(v)
    }

    private func renderCallback(ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let abl = ioData else { return noErr }
        let buf = abl.pointee.mBuffers
        guard let dst = buf.mData?.assumingMemoryBound(to: UInt8.self) else { return noErr }
        let reqBytes = Int(buf.mDataByteSize)
        guard reqBytes > 0 else { return noErr }

        var written = 0

        os_unfair_lock_lock(&lock)
        if running {
            let blockRaw = UnsafeRawPointer(currentBlock).assumingMemoryBound(to: UInt8.self)
            while written < reqBytes {
                if !currentBlockValid || slotByteOffset >= slotBytes {
                    if !prepareNextBlockLocked() {
                        break
                    }
                }
                let avail = slotBytes - slotByteOffset
                let toCopy = min(reqBytes - written, avail)
                dst.advanced(by: written).update(from: blockRaw.advanced(by: slotByteOffset), count: toCopy)
                slotByteOffset += toCopy
                written += toCopy
                if slotByteOffset >= slotBytes {
                    currentBlockValid = false
                    slotByteOffset = 0
                }
            }
        }
        os_unfair_lock_unlock(&lock)

        if written < reqBytes {
            memset(dst.advanced(by: written), 0, reqBytes - written)
        }
        return noErr
    }
}

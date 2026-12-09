import AudioToolbox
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

    // Adaptive target buffer bounds in 5ms slots: 15ms (LAN) .. 85ms (high jitter WAN/cellular).
    private let minTargetSlots = 3
    private let maxTargetSlots = 17
    private let maxExtraHeadroomSlots = 8 // Allow +40ms above target before gentle catch-up
    private let maxConsecutivePlcSlots = 3 // 15ms smooth fade to silence before re-buffering
    private let slowDriftTriggerBlocks = 200 // ~1.0s sustained low water -> insert 1 crossfaded block

    // 2-second relative transit delay sliding window (400 * 5ms = 2.0s) for P95 - min peak jitter.
    private let transitWindowCapacity = 400
    private let jitterUpdateStride = 20 // Recompute P95 every 20 packets (~100ms) on UDP thread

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
    private var targetSlots = 3
    private var currentBlockValid = false
    private var slotByteOffset = 0
    private var hasLastGoodBlock = false
    private var consecutivePlcSlots = 0
    private var needFadeIn = true
    private var hasCrossfadeSource = false
    private var lowWaterStreakBlocks = 0

    // Jitter estimator state (accessed only from the single UDP receiver thread & reset in start()).
    private let transitWindow: UnsafeMutablePointer<Int64>
    private let transitSortScratch: UnsafeMutablePointer<Int64>
    private var hasJitterBaseline = false
    private var baseSendUs: UInt64 = 0
    private var baseRecvUs: UInt64 = 0
    private var prevRelTransitUs: Int64 = 0
    private var ewmaJitterMs: Double = 0.0
    private var p95PeakJitterMs: Double = 0.0
    private var smoothedTargetDelayMs: Double = 15.0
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
        stop()

        resetJitterEstimator()
        os_unfair_lock_lock(&lock)
        resetPlaybackStateLocked()
        os_unfair_lock_unlock(&lock)

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_DefaultOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        guard let comp = AudioComponentFindNext(nil, &desc) else { return }
        var unit: AudioComponentInstance?
        guard AudioComponentInstanceNew(comp, &unit) == noErr, let au = unit else { return }

        let bytesPerFrame = channels * 2 // 16-bit PCM
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        AudioUnitSetProperty(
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

        AudioUnitSetProperty(
            au,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &cb,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )

        guard AudioUnitInitialize(au) == noErr, AudioOutputUnitStart(au) == noErr else {
            AudioComponentInstanceDispose(au)
            return
        }

        os_unfair_lock_lock(&lock)
        audioUnit = au
        running = true
        os_unfair_lock_unlock(&lock)
    }

    func stop() {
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

    /// Enqueues a single 5ms stereo PCM16 packet from the UDP receiver thread.
    /// `isRecovered` suppresses jitter stats for FEC-recovered packets whose arrival is inherently delayed.
    func enqueuePCM16(_ data: Data, seq: UInt32, timestampUs: UInt64, isRecovered: Bool = false) {
        guard data.count == slotBytes else { return }

        // Update jitter estimator outside the audio lock (single-producer UDP thread).
        var updatedTargetSlots: Int? = nil
        if !isRecovered && timestampUs > 0 {
            let recvUs = DispatchTime.now().uptimeNanoseconds / 1000
            updatedTargetSlots = updateJitterEstimator(sendUs: timestampUs, recvUs: recvUs)
        }

        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        guard running else { return }

        if let newTarget = updatedTargetSlots {
            targetSlots = newTarget
        }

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
                return
            }
        }

        let idx = Int(seq & slotMask)
        if slotValid[idx] && slotSeq[idx] == seq {
            // Duplicate packet (e.g. both original and recovered arrived).
            return
        }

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

    // MARK: - Jitter Estimator (UDP Receiver Thread Only)

    private func resetJitterEstimator() {
        hasJitterBaseline = false
        baseSendUs = 0
        baseRecvUs = 0
        prevRelTransitUs = 0
        ewmaJitterMs = 0.0
        p95PeakJitterMs = 0.0
        smoothedTargetDelayMs = Double(minTargetSlots * 5)
        transitWindowPos = 0
        transitWindowCount = 0
        packetsSinceJitterUpdate = 0
    }

    private func updateJitterEstimator(sendUs: UInt64, recvUs: UInt64) -> Int? {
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
        let minDelayMs = Double(minTargetSlots * 5)
        let maxDelayMs = Double(maxTargetSlots * 5)
        let rawTargetMs = min(maxDelayMs, max(minDelayMs, minDelayMs + jitterMarginMs))

        // Fast attack on jitter spikes, gentle decay (~5ms/s = 0.5ms per 100ms tick) when network calms.
        if rawTargetMs >= smoothedTargetDelayMs {
            smoothedTargetDelayMs = rawTargetMs
        } else {
            smoothedTargetDelayMs = max(rawTargetMs, smoothedTargetDelayMs - 0.5)
        }

        let slots = Int((smoothedTargetDelayMs / 5.0).rounded())
        return max(minTargetSlots, min(maxTargetSlots, slots))
    }

    // MARK: - Playback State Machine & CoreAudio Render Callback

    private func resetPlaybackStateLocked() {
        clearSlotsLocked()
        state = .buffering
        hasSeqSync = false
        playSeq = 0
        highestReceivedSeq = 0
        targetSlots = minTargetSlots
        currentBlockValid = false
        slotByteOffset = 0
        hasLastGoodBlock = false
        consecutivePlcSlots = 0
        needFadeIn = true
        hasCrossfadeSource = false
        lowWaterStreakBlocks = 0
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
        consecutivePlcSlots += 1
        lowWaterStreakBlocks = 0

        if consecutivePlcSlots <= maxConsecutivePlcSlots && hasLastGoodBlock {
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
            playSeq &+= 1
            currentBlockValid = true
            slotByteOffset = 0
            return true
        }

        // 4th consecutive missing block (after 15ms fade to zero): transition to pre-roll buffering.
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

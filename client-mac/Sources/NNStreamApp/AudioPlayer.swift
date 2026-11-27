import AudioToolbox
import Foundation
import os

/// Ultra-low-latency CoreAudio AudioUnit output player for 48kHz stereo 16-bit lossless PCM.
/// Uses an adaptive ~15–35ms jitter ring buffer that auto-trims excess delay so audio stays locked to video.
final class AudioPlayer {
    private var audioUnit: AudioComponentInstance?
    private var running = false

    // Ring buffer storing interleaved Int16 stereo bytes (~100ms capacity = 19200 bytes).
    private let capacityBytes = 48000 * 4 / 10 // 100ms
    private let maxBufferedBytes = 48000 * 4 * 35 / 1000 // Trim back to 15ms if > 35ms queued
    private let targetTrimBytes = 48000 * 4 * 15 / 1000

    private var ring: UnsafeMutablePointer<UInt8>
    private var readPos = 0
    private var writePos = 0
    private var availableBytes = 0
    private var lock = os_unfair_lock()

    init() {
        ring = UnsafeMutablePointer<UInt8>.allocate(capacity: capacityBytes)
        ring.initialize(repeating: 0, count: capacityBytes)
    }

    deinit {
        stop()
        ring.deallocate()
    }

    func start(sampleRate: Double = 48000, channels: UInt32 = 2) {
        stop()

        os_unfair_lock_lock(&lock)
        readPos = 0
        writePos = 0
        availableBytes = 0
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

        audioUnit = au
        running = true
    }

    func stop() {
        running = false
        if let au = audioUnit {
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            audioUnit = nil
        }
    }

    func enqueuePCM16(_ data: Data) {
        guard running, !data.isEmpty else { return }
        let incoming = data.count

        os_unfair_lock_lock(&lock)
        // Drop oldest audio if buffer exceeds 35ms so latency never drifts.
        if availableBytes + incoming > maxBufferedBytes {
            let keep = min(availableBytes, targetTrimBytes)
            let drop = availableBytes - keep
            readPos = (readPos + drop) % capacityBytes
            availableBytes -= drop
        }

        let writable = min(incoming, capacityBytes - availableBytes)
        if writable > 0 {
            data.withUnsafeBytes { raw in
                guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let firstPart = min(writable, capacityBytes - writePos)
                ring.advanced(by: writePos).update(from: src, count: firstPart)
                let secondPart = writable - firstPart
                if secondPart > 0 {
                    ring.update(from: src.advanced(by: firstPart), count: secondPart)
                }
                writePos = (writePos + writable) % capacityBytes
                availableBytes += writable
            }
        }
        os_unfair_lock_unlock(&lock)
    }

    private func renderCallback(ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let abl = ioData else { return noErr }
        let buf = abl.pointee.mBuffers
        guard let dst = buf.mData?.assumingMemoryBound(to: UInt8.self) else { return noErr }
        let reqBytes = Int(buf.mDataByteSize)

        os_unfair_lock_lock(&lock)
        let toRead = min(reqBytes, availableBytes)
        if toRead > 0 {
            let firstPart = min(toRead, capacityBytes - readPos)
            dst.update(from: ring.advanced(by: readPos), count: firstPart)
            let secondPart = toRead - firstPart
            if secondPart > 0 {
                dst.advanced(by: firstPart).update(from: ring, count: secondPart)
            }
            readPos = (readPos + toRead) % capacityBytes
            availableBytes -= toRead
        }
        os_unfair_lock_unlock(&lock)

        if toRead < reqBytes {
            memset(dst.advanced(by: toRead), 0, reqBytes - toRead)
        }
        return noErr
    }
}

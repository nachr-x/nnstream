import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Low-latency hardware HEVC (8-bit NV12 & 10-bit P010 HDR) decoder backed by Apple VideoToolbox.
final class VideoDecoder {
    typealias DecodedFrameCallback = (CVPixelBuffer, Bool, Double, Int, Double, UInt64) -> Void
    typealias RequestIdrCallback = () -> Void

    private let decodeQueue = DispatchQueue(label: "nn.stream.videotoolbox", qos: .userInteractive)
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private var currentHdr10 = false
    private var awaitingIdr = false
    private var consecutiveDecodeErrors = 0
    private var lastIdrRequestTime: CFAbsoluteTime = 0
    private var lastDecodeErrorLogTime: CFAbsoluteTime = 0
    private let onFrame: DecodedFrameCallback
    private let onRequestIdr: RequestIdrCallback

    init(onFrame: @escaping DecodedFrameCallback, onRequestIdr: @escaping RequestIdrCallback) {
        self.onFrame = onFrame
        self.onRequestIdr = onRequestIdr
    }

    deinit {
        invalidate()
    }

    func invalidate() {
        decodeQueue.sync {
            if let s = session {
                VTDecompressionSessionInvalidate(s)
                session = nil
            }
            formatDescription = nil
            vps = nil
            sps = nil
            pps = nil
            awaitingIdr = false
            consecutiveDecodeErrors = 0
            lastIdrRequestTime = 0
            lastDecodeErrorLogTime = 0
        }
    }

    func decodeAnnexB(_ annexB: Data, isIdr: Bool, isHdr10: Bool, hostEncodeMs: Double, captureTsUs: UInt64 = 0) {
        decodeQueue.async { [weak self] in
            self?.decodeAnnexBInternal(annexB, isIdr: isIdr, isHdr10: isHdr10, hostEncodeMs: hostEncodeMs, captureTsUs: captureTsUs)
        }
    }

    private func decodeAnnexBInternal(_ annexB: Data, isIdr: Bool, isHdr10: Bool, hostEncodeMs: Double, captureTsUs: UInt64) {
        let nalus = splitAnnexBNALUs(annexB)
        guard !nalus.isEmpty else { return }

        var paramSetsChanged = false
        var hasIdrNalu = false
        var vclNalus: [Data] = []
        vclNalus.reserveCapacity(nalus.count)

        for nalu in nalus {
            guard !nalu.isEmpty else { continue }
            // HEVC NAL unit type is bits [6..1] of first byte.
            let nalType = (nalu[0] >> 1) & 0x3F
            switch nalType {
            case 19, 20, 21: // IDR_W_RADL, IDR_N_LP, CRA_NUT
                hasIdrNalu = true
                vclNalus.append(nalu)
            case 32: // VPS
                if vps != nalu {
                    vps = nalu
                    paramSetsChanged = true
                }
            case 33: // SPS
                if sps != nalu {
                    sps = nalu
                    paramSetsChanged = true
                }
            case 34: // PPS
                if pps != nalu {
                    pps = nalu
                    paramSetsChanged = true
                }
            default:
                vclNalus.append(nalu)
            }
        }

        if paramSetsChanged || session == nil || currentHdr10 != isHdr10 {
            if let vps = vps, let sps = sps, let pps = pps {
                recreateSession(vps: vps, sps: sps, pps: pps, hdr10: isHdr10)
            }
        }

        let frameIsIdr = isIdr || hasIdrNalu
        guard let session = session, let fmt = formatDescription else {
            requestIdrThrottled()
            return
        }
        guard !vclNalus.isEmpty else {
            return
        }
        if awaitingIdr {
            if !frameIsIdr {
                requestIdrThrottled()
                return
            }
            awaitingIdr = false
            consecutiveDecodeErrors = 0
            ClientLogger.shared.info("VideoToolbox recovered on IDR keyframe")
        }

        // Convert Annex-B NALUs into 4-byte length-prefixed HVCC sample buffer.
        var totalSize = 0
        for n in vclNalus { totalSize += 4 + n.count }
        var hvccBuffer = Data(capacity: totalSize)
        for n in vclNalus {
            var bigLen = UInt32(n.count).bigEndian
            withUnsafeBytes(of: &bigLen) { hvccBuffer.append(contentsOf: $0) }
            hvccBuffer.append(n)
        }

        var blockBuffer: CMBlockBuffer?
        let status = hvccBuffer.withUnsafeBytes { rawPtr -> OSStatus in
            guard let base = rawPtr.baseAddress else { return -1 }
            var bb: CMBlockBuffer?
            let s1 = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: totalSize,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: totalSize,
                flags: 0,
                blockBufferOut: &bb
            )
            guard s1 == kCMBlockBufferNoErr, let created = bb else { return s1 }
            let s2 = CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: created,
                offsetIntoDestination: 0,
                dataLength: totalSize
            )
            blockBuffer = created
            return s2
        }

        guard status == kCMBlockBufferNoErr, let bb = blockBuffer else { return }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = totalSize
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: fmt,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sb = sampleBuffer else { return }

        let submitStart = CFAbsoluteTimeGetCurrent()
        var infoFlags = VTDecodeInfoFlags()
        let decodeFlags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]

        let hdrFlag = isHdr10
        let frameByteCount = annexB.count
        let encodeMs = hostEncodeMs
        let frameCaptureTsUs = captureTsUs
        let cb = onFrame
        VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sb,
            flags: decodeFlags,
            infoFlagsOut: &infoFlags
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard status == noErr, let pixelBuffer = imageBuffer else {
                if status != noErr, let self = self {
                    self.decodeQueue.async {
                        self.awaitingIdr = true
                        self.consecutiveDecodeErrors += 1
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - self.lastDecodeErrorLogTime >= 3.0 {
                            self.lastDecodeErrorLogTime = now
                            ClientLogger.shared.warn("VideoToolbox decode frame error: OSStatus=\(status), requesting IDR")
                        }
                        if status == kVTInvalidSessionErr || self.consecutiveDecodeErrors >= 3 {
                            if let vps = self.vps, let sps = self.sps, let pps = self.pps {
                                ClientLogger.shared.warn(
                                    "Recreating VideoToolbox session after decode failure (OSStatus=\(status), errors=\(self.consecutiveDecodeErrors))"
                                )
                                self.recreateSession(vps: vps, sps: sps, pps: pps, hdr10: self.currentHdr10)
                            }
                            self.consecutiveDecodeErrors = 0
                        }
                        self.requestIdrThrottled()
                    }
                }
                return
            }
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - submitStart) * 1000.0
            cb(pixelBuffer, hdrFlag, elapsedMs, frameByteCount, encodeMs, frameCaptureTsUs)
        }
    }

    private func requestIdrThrottled() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastIdrRequestTime >= 0.25 else { return }
        lastIdrRequestTime = now
        onRequestIdr()
    }

    private func recreateSession(vps: Data, sps: Data, pps: Data, hdr10: Bool) {
        if let old = session {
            VTDecompressionSessionInvalidate(old)
            session = nil
        }

        var fmtDesc: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { vPtr in
            sps.withUnsafeBytes { sPtr in
                pps.withUnsafeBytes { pPtr in
                    let pointers: [UnsafePointer<UInt8>] = [
                        vPtr.bindMemory(to: UInt8.self).baseAddress!,
                        sPtr.bindMemory(to: UInt8.self).baseAddress!,
                        pPtr.bindMemory(to: UInt8.self).baseAddress!
                    ]
                    let sizes = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: pointers,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &fmtDesc
                    )
                }
            }
        }
        guard status == noErr, let desc = fmtDesc else {
            ClientLogger.shared.error("CMVideoFormatDescriptionCreateFromHEVCParameterSets failed: OSStatus=\(status)")
            return
        }

        let pixelFormat: OSType = hdr10
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        let decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true,
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true
        ]

        var newSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: desc,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard createStatus == noErr, let created = newSession else {
            ClientLogger.shared.error("VTDecompressionSessionCreate failed: OSStatus=\(createStatus) hdr10=\(hdr10)")
            return
        }

        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        formatDescription = desc
        session = created
        currentHdr10 = hdr10
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        ClientLogger.shared.info("VideoToolbox hardware decoder ready: \(dims.width)x\(dims.height) hdr10=\(hdr10)")
    }

    private func splitAnnexBNALUs(_ data: Data) -> [Data] {
        var result: [Data] = []
        let count = data.count
        guard count >= 4 else { return result }

        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var i = 0
            var naluStart = -1

            while i + 2 < count {
                let is4Byte = (i + 3 < count) &&
                    bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1
                let is3Byte = !is4Byte &&
                    bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1

                if is4Byte || is3Byte {
                    if naluStart >= 0 && i > naluStart {
                        result.append(data.subdata(in: naluStart..<i))
                    }
                    naluStart = i + (is4Byte ? 4 : 3)
                    i = naluStart
                } else {
                    i += 1
                }
            }
            if naluStart >= 0 && naluStart < count {
                result.append(data.subdata(in: naluStart..<count))
            }
        }
        return result
    }
}

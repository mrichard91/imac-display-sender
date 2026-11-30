import CoreMedia
import Foundation
import IDPCore
import IDPProtocol
import VideoToolbox

enum EncoderError: LocalizedError {
    case createFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .createFailed(let status):
            return "Could not create a hardware HEVC encoder (VideoToolbox error \(status))"
        }
    }
}

/// Hardware HEVC encoder producing Annex-B access units for FRAME messages
/// (PROTOCOL §6.2, PLAN S4): real-time, no reordering, keyframes only on
/// request, VPS/SPS/PPS in-band on every keyframe.
final class Encoder: @unchecked Sendable {
    /// Emits a complete framed FRAME packet (20-byte header + Annex-B AU).
    typealias Output = (Data) -> Void
    /// Called once per frame submitted with `forceKeyframe`, after its output
    /// (if any) went to `Output`: true if it came out as a keyframe, false if
    /// it failed, was dropped or came out as a delta frame.
    typealias ForcedKeyframeOutcome = (Encoder, Bool) -> Void

    let size: PixelSize
    private let session: VTCompressionSession
    private let onOutput: Output
    private let onForcedKeyframe: ForcedKeyframeOutcome
    private let state = Locked(State())
    /// Serializes `VTCompressionSessionEncodeFrame` with `VTCompressionSessionInvalidate`.
    private let sessionLock = NSLock()

    private struct State {
        var lastPtsUs: UInt64?
        var inFlight = 0
        var invalidated = false
    }

    init(size: PixelSize, bitrateKbps: UInt32, expectedFps: Int = 60, onOutput: @escaping Output,
         onForcedKeyframe: @escaping ForcedKeyframeOutcome) throws {
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(size.width), height: Int32(size.height),
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let created else { throw EncoderError.createFailed(status) }

        self.size = size
        self.session = created
        self.onOutput = onOutput
        self.onForcedKeyframe = onForcedKeyframe

        set(kVTCompressionPropertyKey_RealTime, true)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, false)
        // TCP never loses data, so periodic keyframes are pure cost (§6.4).
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, Int32.max)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 0)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, max(24, min(120, expectedFps)))
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, true)
        set(kVTCompressionPropertyKey_MaxFrameDelayCount, 0)
        setBitrate(kbps: bitrateKbps)
        VTCompressionSessionPrepareToEncodeFrames(session)
        Log.info(.vt, "HEVC hardware encoder ready at \(size), \(bitrateKbps / 1000) Mbit/s")
    }

    deinit {
        invalidate()
    }

    /// Frames submitted but not yet output; counted toward backpressure.
    var inFlight: Int { state.value.inFlight }

    /// Updates the target live: average plus a 1.5× per-second cap.
    func setBitrate(kbps: UInt32) {
        let bitsPerSecond = Int(kbps) * 1_000
        set(kVTCompressionPropertyKey_AverageBitRate, bitsPerSecond)
        let limits = [Double(bitsPerSecond) * 1.5 / 8, 1.0] as CFArray
        set(kVTCompressionPropertyKey_DataRateLimits, limits)
    }

    /// Encodes `imageBuffer` stamped `presentationTime` (host clock).
    func encode(_ imageBuffer: CVImageBuffer, presentationTime: CMTime, forceKeyframe: Bool) {
        let properties: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil
        sessionLock.lock()
        let shouldEncode = state.withLock { state -> Bool in
            guard !state.invalidated else { return false }
            state.inFlight += 1
            return true
        }
        guard shouldEncode else {
            sessionLock.unlock()
            return
        }
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: imageBuffer,
            presentationTimeStamp: presentationTime,
            duration: .invalid, frameProperties: properties, infoFlagsOut: nil
        ) { [weak self] status, _, encoded in
            self?.handleOutput(status: status, sampleBuffer: encoded, forced: forceKeyframe)
        }
        sessionLock.unlock()
        if status != noErr {
            state.withLock { $0.inFlight -= 1 }
            Log.error(.vt, "encode failed: \(status)")
            if forceKeyframe { onForcedKeyframe(self, false) }
        }
    }

    /// Blocks until every submitted frame has been output.
    func flush() {
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }

    func invalidate() {
        sessionLock.lock()
        let first = state.withLock { state -> Bool in
            defer { state.invalidated = true }
            return !state.invalidated
        }
        if first {
            VTCompressionSessionInvalidate(session)
        }
        sessionLock.unlock()
    }

    // MARK: Output

    private func handleOutput(status: OSStatus, sampleBuffer: CMSampleBuffer?, forced: Bool) {
        var deliveredKeyframe = false
        defer {
            state.withLock { $0.inFlight -= 1 }
            if forced {
                if !deliveredKeyframe { Log.warn(.vt, "forced keyframe was not produced; requesting another") }
                onForcedKeyframe(self, deliveredKeyframe)
            }
        }
        guard status == noErr, let sampleBuffer else {
            if status != noErr { Log.error(.vt, "encoder output error \(status)") }
            return
        }
        do {
            let ptsUs = monotonicPts(for: sampleBuffer)
            let (packet, isKeyframe) = try Self.framedPacket(from: sampleBuffer, ptsUs: ptsUs)
            onOutput(packet)
            deliveredKeyframe = isKeyframe
        } catch {
            Log.error(.vt, "could not convert encoder output to Annex-B: \(error)")
        }
    }

    /// pts_us from the capture timestamp. It must strictly increase (§6.2).
    /// With reordering off it always does; if not, nudge it rather than drop
    /// an encoded frame, which would corrupt the picture (§8).
    private func monotonicPts(for sampleBuffer: CMSampleBuffer) -> UInt64 {
        let cmPts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let scaled = CMTimeConvertScale(cmPts, timescale: 1_000_000, method: .default)
        let captured = scaled.flags.contains(.valid) && scaled.value > 0
            ? UInt64(scaled.value)
            : Monotonic.microseconds()
        return state.withLock { state in
            var pts = captured
            if let last = state.lastPtsUs, pts <= last {
                Log.error(.vt, "non-increasing pts \(pts) after \(last); using \(last + 1)")
                pts = last + 1
            }
            state.lastPtsUs = pts
            return pts
        }
    }

    /// Length-prefixed sample → pre-framed Annex-B FRAME packet (20-byte header + AU),
    /// with parameter sets on keyframes.
    static func framedPacket(from sampleBuffer: CMSampleBuffer, ptsUs: UInt64) throws -> (Data, Bool) {
        let isKeyframe = isKeyframeSample(sampleBuffer)

        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let block = CMSampleBufferGetDataBuffer(sampleBuffer)
        else { throw AnnexB.ConversionError.truncatedNAL(offset: 0) }

        var setCount = 0
        var nalLengthSize: Int32 = 4
        CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &setCount, nalUnitHeaderLengthOut: &nalLengthSize)

        var parameterSets: [UnsafeBufferPointer<UInt8>] = []
        if isKeyframe, setCount > 0 {
            parameterSets.reserveCapacity(setCount)
            // VPS, SPS, PPS in that order (indices 0, 1, 2).
            for index in 0..<setCount {
                var pointer: UnsafePointer<UInt8>?
                var length = 0
                let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &length, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if status == noErr, let pointer {
                    parameterSets.append(UnsafeBufferPointer(start: pointer, count: length))
                }
            }
        }

        let total = CMBlockBufferGetDataLength(block)
        let frameHeader = FrameHeader(ptsUs: ptsUs, isKeyframe: isKeyframe)
        var pointer: UnsafeMutablePointer<CChar>?
        if CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: total),
           CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil,
                                       dataPointerOut: &pointer) == noErr,
           let pointer {
            // Borrow the encoder's bytes; convert directly into the final framed packet.
            var packet = try AnnexB.fromLengthPrefixed(
                UnsafeRawBufferPointer(start: pointer, count: total),
                nalLengthSize: Int(nalLengthSize),
                parameterSets: parameterSets,
                leadingReserve: FrameHeader.framedPrefixSize)
            let auLength = packet.count - FrameHeader.framedPrefixSize
            packet.withUnsafeMutableBytes { frameHeader.writeFramedPrefix(into: $0, accessUnitLength: auLength) }
            return (packet, isKeyframe)
        }

        if nalLengthSize == 4 {
            let parameterBytes = parameterSets.reduce(0) { $0 + 4 + $1.count }
            let auLength = parameterBytes + total
            var packet = Data(count: FrameHeader.framedPrefixSize + auLength)
            try packet.withUnsafeMutableBytes { outRaw in
                frameHeader.writeFramedPrefix(into: outRaw, accessUnitLength: auLength)
                guard let dstBase = outRaw.baseAddress else { return }
                var writeOffset = FrameHeader.framedPrefixSize
                for set in parameterSets {
                    dstBase.advanced(by: writeOffset).storeBytes(of: UInt32(0x0000_0001).bigEndian, as: UInt32.self)
                    writeOffset += 4
                    if let src = set.baseAddress, set.count > 0 {
                        memcpy(dstBase + writeOffset, src, set.count)
                        writeOffset += set.count
                    }
                }
                if total > 0 {
                    _ = CMBlockBufferCopyDataBytes(
                        block, atOffset: 0, dataLength: total, destination: dstBase + writeOffset)
                    try AnnexB.convert4ByteLengthsInPlace(
                        UnsafeMutableRawBufferPointer(start: dstBase + writeOffset, count: total))
                }
            }
            return (packet, isKeyframe)
        }

        var copy = Data(count: total)
        if total > 0 {
            copy.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: raw.baseAddress!)
            }
        }
        var packet = try copy.withUnsafeBytes { raw in
            try AnnexB.fromLengthPrefixed(
                raw, nalLengthSize: Int(nalLengthSize), parameterSets: parameterSets,
                leadingReserve: FrameHeader.framedPrefixSize)
        }
        let auLength = packet.count - FrameHeader.framedPrefixSize
        packet.withUnsafeMutableBytes { frameHeader.writeFramedPrefix(into: $0, accessUnitLength: auLength) }
        return (packet, isKeyframe)
    }

    private static func isKeyframeSample(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
              CFArrayGetCount(attachments) > 0,
              let rawDict = CFArrayGetValueAtIndex(attachments, 0)
        else { return true }
        let dict = unsafeBitCast(rawDict, to: CFDictionary.self)
        let key = Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()
        guard let value = CFDictionaryGetValue(dict, key) else { return true }
        let cfValue = unsafeBitCast(value, to: CFTypeRef.self)
        if CFGetTypeID(cfValue) == CFBooleanGetTypeID() {
            return !CFBooleanGetValue(unsafeBitCast(cfValue, to: CFBoolean.self))
        }
        return true
    }

    private func set(_ key: CFString, _ value: Any) {
        let status = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        if status != noErr {
            Log.warn(.vt, "encoder property \(key) not applied (\(status))")
        }
    }
}

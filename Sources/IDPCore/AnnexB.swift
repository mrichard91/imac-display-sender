import Foundation

/// Converts VideoToolbox's length-prefixed (HVCC) NAL units into an Annex-B
/// access unit (PROTOCOL §6.2).
public enum AnnexB {
    public static let startCode = Data([0, 0, 0, 1])

    public enum ConversionError: Error, Equatable {
        case invalidLengthSize(Int)
        case truncatedNAL(offset: Int)
    }

    /// Replaces each `nalLengthSize`-byte big-endian length with a 4-byte start
    /// code. `parameterSets` (VPS, SPS, PPS for a keyframe) are prepended, each
    /// with its own start code.
    public static func fromLengthPrefixed(
        _ data: Data, nalLengthSize: Int, parameterSets: [Data] = []
    ) throws -> Data {
        try data.withUnsafeBytes { raw in
            let slices = parameterSets.map { data -> UnsafeBufferPointer<UInt8> in
                data.withUnsafeBytes { $0.bindMemory(to: UInt8.self) }
            }
            // Keep pointers alive while copying by converting via contiguous array when parameterSets is non-empty.
            _ = slices
            return try fromLengthPrefixedData(raw, nalLengthSize: nalLengthSize, parameterSets: parameterSets, leadingReserve: 0)
        }
    }

    /// Single-allocation conversion that optionally reserves `leadingReserve`
    /// bytes at the front of the returned `Data` (e.g. for a 20-byte FRAME prefix).
    public static func fromLengthPrefixed(
        _ raw: UnsafeRawBufferPointer,
        nalLengthSize: Int,
        parameterSets: [UnsafeBufferPointer<UInt8>],
        leadingReserve: Int = 0
    ) throws -> Data {
        guard [1, 2, 4].contains(nalLengthSize) else {
            throw ConversionError.invalidLengthSize(nalLengthSize)
        }
        let parameterBytes = parameterSets.reduce(0) { $0 + 4 + $1.count }
        let (nalCount, payloadBytes) = try measureNALs(raw, nalLengthSize: nalLengthSize)
        let totalSize = leadingReserve + parameterBytes + nalCount * 4 + payloadBytes
        var output = Data(count: totalSize)
        output.withUnsafeMutableBytes { outRaw in
            guard let dstBase = outRaw.baseAddress else { return }
            var writeOffset = leadingReserve
            for set in parameterSets {
                writeStartCode(dstBase + writeOffset)
                writeOffset += 4
                if let src = set.baseAddress, set.count > 0 {
                    memcpy(dstBase + writeOffset, src, set.count)
                    writeOffset += set.count
                }
            }
            guard let srcBase = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let length = readLength(raw, at: offset, size: nalLengthSize)
                let start = offset + nalLengthSize
                writeStartCode(dstBase + writeOffset)
                writeOffset += 4
                memcpy(dstBase + writeOffset, srcBase + start, length)
                writeOffset += length
                offset = start + length
            }
        }
        return output
    }

    /// Validates and replaces 4-byte NAL length prefixes in `buffer` in place
    /// with 4-byte Annex-B start codes (`00 00 00 01`).
    public static func convert4ByteLengthsInPlace(_ buffer: UnsafeMutableRawBufferPointer) throws {
        var offset = 0
        while offset < buffer.count {
            guard offset + 4 <= buffer.count else {
                throw ConversionError.truncatedNAL(offset: offset)
            }
            let length = (Int(buffer[offset]) << 24)
                | (Int(buffer[offset + 1]) << 16)
                | (Int(buffer[offset + 2]) << 8)
                | Int(buffer[offset + 3])
            let start = offset + 4
            guard length > 0, start + length <= buffer.count else {
                throw ConversionError.truncatedNAL(offset: offset)
            }
            if let base = buffer.baseAddress {
                writeStartCode(base + offset)
            }
            offset = start + length
        }
    }

    private static func fromLengthPrefixedData(
        _ raw: UnsafeRawBufferPointer,
        nalLengthSize: Int,
        parameterSets: [Data],
        leadingReserve: Int
    ) throws -> Data {
        func recurse(_ index: Int, _ collected: inout [UnsafeBufferPointer<UInt8>]) throws -> Data {
            if index == parameterSets.count {
                return try fromLengthPrefixed(
                    raw, nalLengthSize: nalLengthSize, parameterSets: collected, leadingReserve: leadingReserve)
            }
            return try parameterSets[index].withUnsafeBytes { buf in
                collected.append(buf.bindMemory(to: UInt8.self))
                return try recurse(index + 1, &collected)
            }
        }
        var collected: [UnsafeBufferPointer<UInt8>] = []
        collected.reserveCapacity(parameterSets.count)
        return try recurse(0, &collected)
    }

    private static func measureNALs(_ raw: UnsafeRawBufferPointer, nalLengthSize: Int) throws -> (count: Int, payloadBytes: Int) {
        var offset = 0
        var count = 0
        var payloadBytes = 0
        while offset < raw.count {
            guard offset + nalLengthSize <= raw.count else {
                throw ConversionError.truncatedNAL(offset: offset)
            }
            let length = readLength(raw, at: offset, size: nalLengthSize)
            let start = offset + nalLengthSize
            guard length > 0, start + length <= raw.count else {
                throw ConversionError.truncatedNAL(offset: offset)
            }
            count += 1
            payloadBytes += length
            offset = start + length
        }
        return (count, payloadBytes)
    }

    @inline(__always)
    private static func readLength(_ raw: UnsafeRawBufferPointer, at offset: Int, size: Int) -> Int {
        var length = 0
        for index in 0..<size {
            length = length << 8 | Int(raw[offset + index])
        }
        return length
    }

    @inline(__always)
    private static func writeStartCode(_ dst: UnsafeMutableRawPointer) {
        dst.storeBytes(of: UInt32(0x0000_0001).bigEndian, as: UInt32.self)
    }

    /// Splits an Annex-B stream at 3- or 4-byte start codes. For tests and diagnostics.
    public static func nalUnits(in annexB: Data) -> [Data] {
        let bytes = [UInt8](annexB)
        var units: [Data] = []
        var unitStart: Int?
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                var codeStart = index
                if codeStart > 0, bytes[codeStart - 1] == 0 { codeStart -= 1 }
                if let start = unitStart { units.append(Data(bytes[start..<codeStart])) }
                unitStart = index + 3
                index += 3
            } else {
                index += 1
            }
        }
        if let start = unitStart, start <= bytes.count { units.append(Data(bytes[start...])) }
        return units
    }

    /// HEVC `nal_unit_type` from the first byte of a NAL unit header.
    public static func hevcNALType(_ nal: Data) -> UInt8? {
        nal.first.map { ($0 >> 1) & 0x3F }
    }
}

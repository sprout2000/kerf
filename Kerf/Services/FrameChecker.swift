import CoreMedia

/// Notices H.264 and HEVC frames that can't be decoded, without decoding them, as after a download
/// with gaps. Only finds what no intact frame can have, so not small damage, such as a few changed bytes.
enum FrameChecker {
    /// Whether the data of a compressed frame is damaged. Frames in other formats never seem to be.
    static func isDamaged(_ frame: CMSampleBuffer) -> Bool {
        guard let format = frame.formatDescription, let data = frame.dataBuffer else { return false }
        var lengthSize: Int32 = 0
        let isHEVC: Bool
        if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: &lengthSize) == noErr {
            isHEVC = false
        } else if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: &lengthSize) == noErr {
            isHEVC = true
        } else {
            return false
        }
        var whole: CMBlockBuffer?
        // Doesn't copy the data if it's in one piece already.
        guard CMBlockBufferCreateContiguous(
            allocator: nil, sourceBuffer: data, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: 0, flags: 0, blockBufferOut: &whole) == noErr, let whole else { return false }
        var length = 0
        var start: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(whole, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                          dataPointerOut: &start) == noErr else { return false }
        // The buffer owns the memory that `start` points to.
        return withExtendedLifetime(whole) {
            isDamaged(UnsafeRawBufferPointer(start: start, count: length), lengthSize: Int(lengthSize), isHEVC: isHEVC)
        }
    }

    /// `frame` consists of units that each start with their length, in `lengthSize` bytes.
    static func isDamaged(_ frame: UnsafeRawBufferPointer, lengthSize: Int, isHEVC: Bool) -> Bool {
        guard lengthSize > 0, !frame.isEmpty else { return false }
        var rest = frame[...]
        var hasUnits = false
        while rest.count >= lengthSize {
            let length = rest.prefix(lengthSize).reduce(0) { $0 << 8 | Int($1) }
            rest = rest.dropFirst(lengthSize)
            // Some files have zeros after the last unit.
            guard length > 0 else { continue }
            guard length <= rest.count, let header = rest.first, header & 0x80 == 0 else { return true }
            hasUnits = true
            let type = isHEVC ? header >> 1 & 0x3F : header & 0x1F
            let isPicture = isHEVC ? type < 32 : (1...5).contains(type)
            if isPicture, hasGap(UnsafeRawBufferPointer(rebasing: rest.prefix(length))) { return true }
            rest = rest.dropFirst(length)
        }
        return !hasUnits
    }

    /// Whether there are many zeros in a row before the end. Encoders never write even three: they
    /// would look like the start of a unit in a stream.
    private static func hasGap(_ unit: UnsafeRawBufferPointer) -> Bool {
        let size = MemoryLayout<UInt64>.size
        var offset = 0
        // Eight at a time, as this goes through the whole video.
        while offset + size <= unit.count {
            if unit.loadUnaligned(fromByteOffset: offset, as: UInt64.self) == 0 {
                return unit[(offset + size)...].contains { $0 != 0 }
            }
            offset += size
        }
        return false
    }
}

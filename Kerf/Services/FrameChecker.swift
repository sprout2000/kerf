import CoreMedia

/// Notices H.264 and HEVC frames that can't be decoded, without decoding them, as after a download
/// with gaps. Only finds what no intact frame can have, so not small damage, such as a few changed bytes.
enum FrameChecker {
    /// Whether the data of a compressed frame is damaged. Frames in other formats never seem to be.
    static func isDamaged(_ frame: CMSampleBuffer) -> Bool {
        guard let format = frame.formatDescription, let data = frame.dataBuffer else { return false }
        var lengthSize: Int32 = 0
        let isHEVC: Bool
        if let size = h264LengthSize(of: format) {
            lengthSize = size
            isHEVC = false
        } else if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: &lengthSize) == noErr {
            isHEVC = true
        } else {
            return false
        }
        // Only copies data that isn't in one piece.
        return (try? data.withContiguousStorage {
            isDamaged($0, lengthSize: Int(lengthSize), isHEVC: isHEVC)
        }) ?? false
    }

    /// How many bytes the length of each unit takes. Nil if it isn't H.264.
    private static func h264LengthSize(of format: CMFormatDescription) -> Int32? {
        var size: Int32 = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: &size)
        return status == noErr ? size : nil
    }

    /// Whether this is an H.264 frame other than an IDR frame. Even if it's marked as a keyframe, frames stored
    /// after it may then build on those before it.
    static func isH264WithoutIDR(_ frame: CMSampleBuffer) -> Bool {
        guard let format = frame.formatDescription, let data = frame.dataBuffer,
              let lengthSize = h264LengthSize(of: format), lengthSize > 0 else { return false }
        return (try? data.withContiguousStorage { frame in
            var rest = frame[...]
            while rest.count > Int(lengthSize) {
                let length = rest.prefix(Int(lengthSize)).reduce(0) { $0 << 8 | Int($1) }
                rest = rest.dropFirst(Int(lengthSize))
                // The type of its first unit with a picture. That of IDR frames is 5.
                if length > 0, let type = rest.first.map({ $0 & 0x1F }), (1...5).contains(type) { return type != 5 }
                rest = rest.dropFirst(length)
            }
            return false
        }) ?? false
    }

    /// `frame` consists of units that each start with their length, in `lengthSize` bytes.
    static func isDamaged(_ frame: UnsafeRawBufferPointer, lengthSize: Int, isHEVC: Bool) -> Bool {
        guard lengthSize > 0, !frame.isEmpty else { return false }
        var rest = frame[...]
        var hasPicture = false
        var padding = 0
        while rest.count >= lengthSize {
            let length = rest.prefix(lengthSize).reduce(0) { $0 << 8 | Int($1) }
            rest = rest.dropFirst(lengthSize)
            guard length > 0 else {
                padding += lengthSize
                if padding > maximumPadding { return true }
                continue
            }
            guard length <= rest.count, let header = rest.first, header & 0x80 == 0 else { return true }
            let type = isHEVC ? header >> 1 & 0x3F : header & 0x1F
            let isPicture = isHEVC ? type < 32 : (1...5).contains(type)
            if isPicture { hasPicture = true }
            // A gap may have begun before the header: H.264 has no units of type 0.
            if isPicture || header == 0, hasGap(UnsafeRawBufferPointer(rebasing: rest.prefix(length))) { return true }
            rest = rest.dropFirst(length)
        }
        // What is left is too short for another length.
        return padding > 0 && !hasPicture || rest.contains { $0 != 0 }
    }

    /// Some files may have a few zeros after units. More are a gap that goes on to the end.
    private static let maximumPadding = 64

    /// Whether there are many zeros in a row, other than padding at the end. Encoders never write even
    /// three: they would look like the start of a unit in a stream.
    private static func hasGap(_ unit: UnsafeRawBufferPointer) -> Bool {
        let size = MemoryLayout<UInt64>.size
        var offset = 0
        // Eight at a time, as this goes through the whole video.
        while offset + size <= unit.count {
            if unit.loadUnaligned(fromByteOffset: offset, as: UInt64.self) == 0 {
                return unit.count - offset > maximumPadding || unit[(offset + size)...].contains { $0 != 0 }
            }
            offset += size
        }
        return false
    }
}

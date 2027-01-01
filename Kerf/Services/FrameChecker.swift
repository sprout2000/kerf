import CoreMedia

/// Notices H.264 and HEVC frames that can't be decoded, without decoding them, as after a download
/// with gaps. Only finds what no intact frame can have, so not small damage, such as a few changed bytes.
enum FrameChecker {
    /// Whether the data of a compressed frame is damaged. Frames in other formats never seem to be.
    /// In a transport stream, many zeros can follow a unit, to keep the data rate. Exports keep them, but in other
    /// files, they can't be told from a gap.
    static func isDamaged(_ frame: CMSampleBuffer, inStream isStream: Bool) -> Bool {
        guard let format = frame.formatDescription, let data = frame.dataBuffer else { return false }
        let hevcSize = hevcLengthSize(of: format)
        guard let lengthSize = hevcSize ?? h264LengthSize(of: format) else { return false }
        // Only copies data that isn't in one piece.
        return (try? data.withContiguousStorage {
            isDamaged($0, lengthSize: Int(lengthSize), isHEVC: hevcSize != nil, isStream: isStream)
        }) ?? false
    }

    /// Whether frames contain their number, or something like it, so that they differ even if they look the same.
    static func hasNumberedFrames(_ format: CMFormatDescription) -> Bool {
        h264LengthSize(of: format) != nil || hevcLengthSize(of: format) != nil
    }

    /// How many bytes the length of each unit takes. Nil if it isn't HEVC.
    private static func hevcLengthSize(of format: CMFormatDescription) -> Int32? {
        var size: Int32 = 0
        let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: &size)
        return status == noErr ? size : nil
    }

    /// How many bytes the length of each unit takes. Nil if it isn't H.264.
    private static func h264LengthSize(of format: CMFormatDescription) -> Int32? {
        var size: Int32 = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: &size)
        return status == noErr ? size : nil
    }

    static func isH264(_ format: CMFormatDescription) -> Bool { h264LengthSize(of: format) != nil }

    /// Whether this is an H.264 frame other than an IDR frame. Even if it's marked as a keyframe, frames stored
    /// after it may then build on those before it.
    static func isH264WithoutIDR(_ frame: CMSampleBuffer) -> Bool {
        h264PictureStart(of: frame).map { $0[0] & 0x1F != 5 } ?? false
    }

    /// The first bytes of the first unit with a picture, without copying the rest of the frame. Nil if it isn't
    /// H.264, or has none.
    fileprivate static func h264PictureStart(of frame: CMSampleBuffer) -> [UInt8]? {
        guard let format = frame.formatDescription, let data = frame.dataBuffer,
              let lengthSize = h264LengthSize(of: format).map(Int.init), lengthSize > 0 else { return nil }
        let size = CMBlockBufferGetDataLength(data)
        func bytes(at offset: Int, count: Int) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: count)
            let status = CMBlockBufferCopyDataBytes(data, atOffset: offset, dataLength: count, destination: &bytes)
            return status == noErr ? bytes : nil
        }
        var offset = 0
        var padding = 0
        while offset + lengthSize < size, padding <= maximumPadding {
            guard let length = bytes(at: offset, count: lengthSize)?.reduce(0, { $0 << 8 | Int($1) }) else { return nil }
            offset += lengthSize
            guard length <= size - offset else { return nil }
            // A gap can be long, and this only reads a few bytes at a time.
            padding = length > 0 ? 0 : padding + lengthSize
            if length > 0 {
                guard let start = bytes(at: offset, count: min(length, 32)) else { return nil }
                if (1...5).contains(start[0] & 0x1F) { return start }
            }
            offset += length
        }
        return nil
    }

    /// `frame` consists of units that each start with their length, in `lengthSize` bytes.
    static func isDamaged(_ frame: UnsafeRawBufferPointer, lengthSize: Int, isHEVC: Bool,
                          isStream: Bool = false) -> Bool {
        guard lengthSize > 0, !frame.isEmpty else { return false }
        var rest = frame[...]
        var hasPicture = false, hasPadding = false
        /// Since the last unit.
        var padding = 0
        while rest.count >= lengthSize {
            let length = rest.prefix(lengthSize).reduce(0) { $0 << 8 | Int($1) }
            rest = rest.dropFirst(lengthSize)
            guard length > 0 else {
                hasPadding = true
                padding += lengthSize
                if padding > maximumPadding { return true }
                continue
            }
            guard length <= rest.count, let header = rest.first, header & 0x80 == 0 else { return true }
            let type = isHEVC ? header >> 1 & 0x3F : header & 0x1F
            let isPicture = isHEVC ? type < 32 : (1...5).contains(type)
            if isPicture { hasPicture = true }
            // A gap may have begun before the header: H.264 has no units of type 0, and in HEVC, the second byte
            // is never 0.
            let hasHeader = rest.prefix(min(length, 2)).contains { $0 != 0 }
            if isPicture || header == 0,
               hasGap(UnsafeRawBufferPointer(rebasing: rest.prefix(length)),
                      allowsLongPadding: isStream && isPicture && hasHeader) { return true }
            rest = rest.dropFirst(length)
            padding = 0
        }
        // What is left is too short for another length.
        return hasPadding && !hasPicture || rest.contains { $0 != 0 }
    }

    /// Some files may have a few zeros after units. More are a gap that goes on to the end.
    private static let maximumPadding = 64

    /// What a packet of a transport stream holds. The reader leaves out packets with only zeros, so a gap leaves no
    /// more than this at the end of a unit.
    private static let packetSize = 184

    /// Whether there are many zeros in a row, other than padding at the end. Encoders never write even
    /// three: they would look like the start of a unit in a stream.
    private static func hasGap(_ unit: UnsafeRawBufferPointer, allowsLongPadding: Bool) -> Bool {
        let size = MemoryLayout<UInt64>.size
        var offset = 0
        // Eight at a time, as this goes through the whole video.
        while offset + size <= unit.count {
            if unit.loadUnaligned(fromByteOffset: offset, as: UInt64.self) == 0 {
                let count = unit.count - offset
                return count > maximumPadding && !(allowsLongPadding && count > packetSize)
                    || unit[(offset + size)...].contains { $0 != 0 }
            }
            offset += size
        }
        return false
    }
}

/// Follows the numbers that H.264 frames have, to notice if frames that others build on are gone. Unlike the
/// times, they tell those from frames that were never recorded.
struct H264FrameNumbers {
    private var format: CMFormatDescription?
    /// How many bits the number takes. Nil if it isn't known.
    private var length: Int?
    /// That of the last frame that others may build on.
    private var last: Int?
    /// Whether another video, such as the next recording, has begun without a frame that could be read so far.
    private var startsVideo = false

    /// Whether frames before this one, in decoding order, are gone. Nil if the frame doesn't tell.
    mutating func followsLoss(_ frame: CMSampleBuffer, isSync: Bool) -> Bool? {
        guard let newFormat = frame.formatDescription else { return nil }
        if format.map({ !CFEqual($0, newFormat) }) ?? true {
            if let format, Self.sequences(in: format) != Self.sequences(in: newFormat) {
                // It has numbers of its own.
                startsVideo = true
                last = nil
            }
            format = newFormat
            length = Self.numberLength(in: newFormat.parameterSets.map { Array($0) })
        }
        guard let length, let start = FrameChecker.h264PictureStart(of: frame),
              let number = Self.number(in: start, length: length) else { return nil }
        let isIDR = start[0] & 0x1F == 5, isReference = start[0] & 0x60 != 0
        defer { if isReference { last = number } }
        // The video before can't have the frames that this one needs.
        if startsVideo {
            startsVideo = false
            return !isSync
        }
        guard !isIDR, let last else { return false }
        return number != last && number != (last + 1) % (1 << length)
    }

    private static func number(in unit: [UInt8], length: Int) -> Int? {
        var bits = Bits(unit.dropFirst())
        // The place in the picture, the type, and the parameters.
        return bits.skipVariables(3) ? bits.fixed(length) : nil
    }

    /// From all parameter sets. Nil if they differ: that is rare, so this doesn't find out which one a frame uses.
    static func numberLength(in sets: [[UInt8]]) -> Int? {
        let lengths = Set(sets.filter(isSequence).map { numberLength(in: $0) })
        return lengths.count == 1 ? lengths.first! : nil
    }

    private static func sequences(in format: CMFormatDescription) -> Set<[UInt8]> {
        Set(format.parameterSets.map { Array($0) }.filter(isSequence))
    }

    private static func isSequence(_ set: [UInt8]) -> Bool { set.first.map { $0 & 0x1F } == 7 }

    /// From a sequence parameter set. Nil if it's damaged, or has separate color planes, which hardly any video does.
    /// Also nil if the numbers may skip some that were never there.
    static func numberLength(in parameters: [UInt8]) -> Int? {
        guard parameters.count > 4 else { return nil }
        let profile = parameters[1]
        var bits = Bits(parameters.dropFirst(4))
        guard bits.variable() != nil else { return nil }
        // These profiles describe their colors first.
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
            guard let chroma = bits.variable(), chroma < 3 || bits.fixed(1) == 0,
                  bits.variable() != nil, bits.variable() != nil, bits.fixed(1) != nil,
                  let hasScaling = bits.fixed(1) else { return nil }
            for list in 0..<(hasScaling == 0 ? 0 : chroma == 3 ? 12 : 8) {
                guard let isPresent = bits.fixed(1) else { return nil }
                guard isPresent == 1 else { continue }
                var last = 8, next = 8
                for _ in 0..<(list < 6 ? 16 : 64) where next != 0 {
                    guard let code = bits.variable() else { return nil }
                    next = (last + (code % 2 == 1 ? (code + 1) / 2 : -code / 2) + 256) % 256
                    if next != 0 { last = next }
                }
            }
        }
        guard let length = bits.variable().map({ $0 + 4 }), length <= 16, let order = bits.variable() else { return nil }
        // How the order of the frames is stored.
        if order == 0 {
            guard bits.skipVariables(1) else { return nil }
        } else if order == 1 {
            guard bits.fixed(1) != nil, bits.skipVariables(2),
                  let count = bits.variable(), count < 256, bits.skipVariables(count) else { return nil }
        }
        // How many frames are kept for others.
        guard bits.skipVariables(1), bits.fixed(1) == 0 else { return nil }
        return length
    }

    private struct Bits {
        private var bytes: [UInt8] = []
        private var position = 0

        init(_ unit: ArraySlice<UInt8>) {
            var zeros = 0
            for byte in unit {
                // Only there so that the data doesn't look like the start of a unit.
                if zeros >= 2, byte == 3 { zeros = 0; continue }
                zeros = byte == 0 ? zeros + 1 : 0
                bytes.append(byte)
            }
        }

        mutating func fixed(_ count: Int) -> Int? {
            guard position + count <= bytes.count * 8 else { return nil }
            var value = 0
            for _ in 0..<count {
                value = value << 1 | Int(bytes[position / 8] >> (7 - position % 8) & 1)
                position += 1
            }
            return value
        }

        /// Whether there were that many.
        mutating func skipVariables(_ count: Int) -> Bool {
            for _ in 0..<count where variable() == nil { return false }
            return true
        }

        /// As many zeros as there are bits after the first 1.
        mutating func variable() -> Int? {
            var zeros = 0
            while true {
                guard let bit = fixed(1) else { return nil }
                if bit == 1 { break }
                zeros += 1
            }
            guard zeros < 32, let rest = fixed(zeros) else { return nil }
            return (1 << zeros) - 1 + rest
        }
    }
}

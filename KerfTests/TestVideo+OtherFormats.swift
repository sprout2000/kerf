import AppKit
import AVFoundation
import Testing

/// Formats that AVAssetWriter can't make.
extension TestVideo {
    /// A complete AVI file. Its frames are JPEG images.
    static func makeAVI(frames: Int, in folder: URL) throws -> URL {
        func bytes(_ values: [UInt32]) -> Data {
            var data = Data()
            for value in values { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
            return data
        }
        func chunk(_ id: String, _ parts: Data...) -> Data {
            let content = Data(parts.joined())
            return Data(id.utf8) + bytes([UInt32(content.count)]) + content + Data(count: content.count % 2)
        }

        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 160, pixelsHigh: 120, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let image = chunk("00dc", try #require(bitmap.representation(using: .jpeg, properties: [:])))
        var images = Data("movi".utf8), index = Data()
        for _ in 0..<frames {
            index += Data("00dc".utf8)
            index += bytes([0x10, UInt32(images.count), UInt32(image.count - 8)])
            images += image
        }
        let count = UInt32(frames)
        let header = bytes([33_333, 0, 0, 0x10, count, 0, 1, 0, 160, 120, 0, 0, 0, 0])
        // 30 frames per second.
        var stream = Data("vidsMJPG".utf8)
        stream += bytes([0, 0, 0, 1, 30, 0, count, 0, .max, 0, 0, 160 | 120 << 16])
        var format = bytes([40, 160, 120, 1 | 24 << 16])
        format += Data("MJPG".utf8)
        format += bytes([160 * 120 * 3, 0, 0, 0, 0])
        let streamHeaders = chunk("LIST", Data("strl".utf8), chunk("strh", stream), chunk("strf", format))
        let headers = chunk("LIST", Data("hdrl".utf8), chunk("avih", header), streamHeaders)
        let url = folder.appendingPathComponent("complete.avi")
        try chunk("RIFF", Data("AVI ".utf8), headers, chunk("LIST", images), chunk("idx1", index)).write(to: url)
        return url
    }

    /// Puts the H.264 frames of `video` into an MPEG transport stream, as TV recordings and camcorders do.
    static func makeTransportStream(from video: URL, in folder: URL) async throws -> URL {
        let asset = AVURLAsset(url: video)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let format = try #require(try await track.load(.formatDescriptions).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        try #require(reader.startReading())

        let videoID = 0x100, tableID = 0x1000
        let startCode = Data([0, 0, 0, 1])
        var parameterSets = Data()
        for index in 0..<2 {
            var bytes: UnsafePointer<UInt8>?
            var size = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            parameterSets += startCode + Data(bytes: try #require(bytes), count: size)
        }

        var stream = Data()
        var counters: [Int: UInt8] = [:]
        /// Splits `content` into packets of 188 bytes, the first with the clock if there is one.
        func addPackets(_ content: Data, id: Int, clock: Int64? = nil) {
            var rest = content[...]
            var isFirst = true
            while !rest.isEmpty {
                var extra = Data()
                if isFirst, let clock {
                    extra = Data([0x10, UInt8(clock >> 25 & 0xFF), UInt8(clock >> 17 & 0xFF), UInt8(clock >> 9 & 0xFF),
                                  UInt8(clock >> 1 & 0xFF), UInt8(clock & 1) << 7 | 0x7E, 0])
                }
                // The extra field starts with its length, and fills up the last packet.
                let room = 184 - (extra.isEmpty ? 0 : extra.count + 1)
                let padding = max(0, room - rest.count)
                var field = Data()
                if !extra.isEmpty || padding > 0 {
                    if extra.isEmpty, padding > 1 { extra = Data([0]) + Data(repeating: 0xFF, count: padding - 2) }
                    else { extra += Data(repeating: 0xFF, count: extra.isEmpty ? 0 : padding) }
                    field = Data([UInt8(extra.count)]) + extra
                }
                let payload = rest.prefix(184 - field.count)
                rest = rest.dropFirst(payload.count)
                let counter = counters[id, default: 0]
                counters[id] = (counter + 1) & 0xF
                stream += Data([0x47, (isFirst ? 0x40 : 0) | UInt8(id >> 8), UInt8(id & 0xFF),
                                (field.isEmpty ? 0x10 : 0x30) | counter])
                stream += field
                stream += payload
                isFirst = false
            }
        }
        func addTable(_ type: UInt8, _ content: [UInt8], id: Int) {
            var table = Data([type, 0xB0, UInt8(content.count + 9), 0, 1, 0xC1, 0, 0] + content)
            var checksum: UInt32 = .max
            for byte in table {
                checksum ^= UInt32(byte) << 24
                for _ in 0..<8 { checksum = checksum << 1 ^ (checksum >> 31 == 1 ? 0x04C1_1DB7 : 0) }
            }
            withUnsafeBytes(of: checksum.bigEndian) { table.append(contentsOf: $0) }
            addPackets(Data([0]) + table + Data(repeating: 0xFF, count: 183 - table.count), id: id)
        }
        func timestamp(_ mark: UInt8, _ time: Int64) -> Data {
            Data([mark << 4 | UInt8(time >> 30 & 7) << 1 | 1,
                  UInt8(time >> 22 & 0xFF), UInt8(time >> 15 & 0x7F) << 1 | 1,
                  UInt8(time >> 7 & 0xFF), UInt8(time & 0x7F) << 1 | 1])
        }

        while let sample = output.copyNextSampleBuffer() {
            guard sample.numSamples > 0, let buffer = sample.dataBuffer else { continue }
            let isSync = !(sample.sampleAttachments.first?[.notSync] as? Bool ?? false)
            if isSync {
                addTable(0, [0, 1, 0xE0 | UInt8(tableID >> 8), UInt8(tableID & 0xFF)], id: 0)
                addTable(2, [0xE0 | UInt8(videoID >> 8), UInt8(videoID & 0xFF), 0xF0, 0,
                             0x1B, 0xE0 | UInt8(videoID >> 8), UInt8(videoID & 0xFF), 0xF0, 0], id: tableID)
            }
            var frame = startCode + Data([9, 0xF0]) + (isSync ? parameterSets : Data())
            // Each part starts with its length instead of a start code.
            var rest = try buffer.dataBytes()[...]
            while rest.count > 4 {
                let length = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                frame += startCode + rest.dropFirst(4).prefix(length)
                rest = rest.dropFirst(4 + length)
            }
            // Starts at one second, as no time may be negative.
            let shown = Int64((sample.presentationTimeStamp.seconds + 1) * 90_000)
            let decoding = sample.decodeTimeStamp.isValid ? sample.decodeTimeStamp : sample.presentationTimeStamp
            let decoded = Int64((decoding.seconds + 1) * 90_000)
            let header = Data([0, 0, 1, 0xE0, 0, 0, 0x80, 0xC0, 10]) + timestamp(3, shown) + timestamp(1, decoded)
            addPackets(header + frame, id: videoID, clock: decoded - 9_000)
        }
        let url = folder.appendingPathComponent("complete.ts")
        try stream.write(to: url)
        return url
    }
}

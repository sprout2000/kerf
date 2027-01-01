import AppKit
import AVFoundation
import Testing
@testable import Kerf

/// Formats that AVAssetWriter can't make.
extension TestVideo {
    /// A complete AVI file with sound. Its frames are JPEG images.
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
        // As much as each frame lasts, in samples of 16 bits.
        let soundLength = 44_100 / 30
        let sound = chunk("01wb", Data(count: soundLength * 2))
        var content = Data("movi".utf8), index = Data()
        for _ in 0..<frames {
            for part in [image, sound] {
                index += part.prefix(4)
                index += bytes([0x10, UInt32(content.count), UInt32(part.count - 8)])
                content += part
            }
        }
        let count = UInt32(frames)
        let header = bytes([33_333, 0, 0, 0x10, count, 0, 2, 0, 160, 120, 0, 0, 0, 0])
        // 30 frames per second.
        var stream = Data("vidsMJPG".utf8)
        stream += bytes([0, 0, 0, 1, 30, 0, count, 0, .max, 0, 0, 160 | 120 << 16])
        var format = bytes([40, 160, 120, 1 | 24 << 16])
        format += Data("MJPG".utf8)
        format += bytes([160 * 120 * 3, 0, 0, 0, 0])
        let streamHeaders = chunk("LIST", Data("strl".utf8), chunk("strh", stream), chunk("strf", format))
        var soundStream = Data("auds".utf8)
        soundStream += bytes([0, 0, 0, 0, 2, 88_200, 0, count * UInt32(soundLength), 0, .max, 2, 0, 0])
        let soundFormat = bytes([1 | 1 << 16, 44_100, 88_200, 2 | 16 << 16])
        let soundHeaders = chunk("LIST", Data("strl".utf8), chunk("strh", soundStream), chunk("strf", soundFormat))
        let headers = chunk("LIST", Data("hdrl".utf8), chunk("avih", header), streamHeaders, soundHeaders)
        let url = folder.appendingPathComponent("complete.avi")
        try chunk("RIFF", Data("AVI ".utf8), headers, chunk("LIST", content), chunk("idx1", index)).write(to: url)
        return url
    }

    /// An H.264 video of 1 s by x264 with `open-gop`, which the system can't make. It has 30 frames and a keyframe
    /// every 10. Only the first can be played from.
    static func makeWithOpenKeyframes(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("open.mp4")
        try #require(Data(base64Encoded: openKeyframes, options: .ignoreUnknownCharacters)).write(to: url)
        return url
    }

    /// The same by x264 with `bluray-compat`, with a keyframe every 20 frames. The system gets some of the frames just before
    /// the second one wrong, without an error.
    static func makeWithMisreadFrames(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("misread.mp4")
        let compressed = try #require(NSData(base64Encoded: misreadFrames, options: .ignoreUnknownCharacters))
        try (compressed.decompressed(using: .zlib) as Data).write(to: url)
        return url
    }

    private static let misreadFrames = """
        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
        """

    private static let openKeyframes = """
        AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAACOJtZGF0AAACqwYF//+n3EXpvebZSLeWLNgg2SPu73gyNjQgLSBj
        b3JlIDE2NSByMzIyMiBiMzU2MDVhIC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyNSAtIGh0dHA6Ly93d3cu
        dmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDExMyBt
        ZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9
        MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTIgbG9va2Fo
        ZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0
        cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0zIGJfcHlyYW1pZD0yIGJfYWRhcHQ9MCBiX2JpYXM9MCBkaXJlY3Q9MSB3ZWlnaHRiPTEgb3Blbl9n
        b3A9MSB3ZWlnaHRwPTIga2V5aW50PTEwIGtleWludF9taW49NiBzY2VuZWN1dD0wIGludHJhX3JlZnJlc2g9MCByY19sb29rYWhlYWQ9MTAg
        cmM9Y3JmIG1idHJlZT0xIGNyZj00NS4wIHFjb21wPTAuNjAgcXBtaW49MCBxcG1heD02OSBxcHN0ZXA9NCBpcF9yYXRpbz0xLjQwIGFxPTE6
        MS4wMACAAAAA72WIhABXY51RnySxFduL3/LTG37iBpwuDBwf+CvrCvgaFXFWgf9quBNFBQgjS1ZXwu0JENtq0uWWbneCeX0WXTiwYw8v8xKp
        c+CgnBzgnvGcnumMZ8e+yWBH+gkNEhCvdtFb7xng9RoD1qarjGJ+htZdh9Xlnb+pQDDUIlWltcTVj5PI7iEg4LD7Bgj2O9/gv4By1b//OqU9
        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
        ZGF0YQAAAAEAAAAATGF2ZjYzLjE2LjEwMA==
        """

    /// A transport stream with 64×64 pixels, each 4/3 as wide as high, by x264. The system's encoder doesn't write
    /// this shape into the frames.
    static func makeTransportStreamWithWidePixels(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("wide.ts")
        let compressed = try #require(NSData(base64Encoded: widePixels, options: .ignoreUnknownCharacters))
        try compressed.decompressed(using: .zlib).write(to: url)
        return url
    }

    private static let widePixels = """
        c3cQFGBw+qDKwHiQgeE/438Gxj8NIh5CjGxubrkFqemcwalFZZnJqQaG5TXOp/4PLuDuwCDAwLCBF+x2BsYPDFobWTb9HxrAPQDodqYNQmC3P2T4
        wCANIkT3+oYNAbc7MhjEBDAwVPPUMdDEAmBkPmBgaGhgVWRgv5EIilvODyAyPYWBa80mDt92DgYGZgYwsaBiopEDSC7j9eHTSgeAjNSOFv7//75n
        zGcy7mp4MvWo8pp3Tfu0Jp9ObdooFtsIdLvhNGCq6VlAI7dTxdecchsRvnacZS3w/9/KuSZAtxtNArp9nsmgcjuyu1MZkd3tz5FyKpEf5HZToNuN
        JwLdvv7EYHI7stNXByI7vajC+eSUA+2wcDcBuf1gzGB1+8eFyG6fhHA7KNxNQW6/9GGQup3b/COy2zehut0M5PYnLYPV7XWOyG6/hOp2c5Dbv0kM
        VrcfmYjs9k+obrcAup2Rfc0gdTsv10Mkt88Wgri9HppXLUFul3QYrG4PNER2uxHY7W3//y3v7wAA
        """

    /// An AV1 video of 4 s by SVT-AV1 and FFmpeg, with 40 frames and a keyframe every 20. Its `sdtp` box says of frames
    /// that others need that they don't. Without it, the file is the same but exports are complete. If it does so
    /// `correctly`, only those that just show an earlier frame aren't needed: every second one after a keyframe.
    static func makeAV1(saysWhichFramesAreNeeded: Bool = true, correctly: Bool = false, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("av1.mp4")
        let compressed = try #require(NSData(base64Encoded: av1, options: .ignoreUnknownCharacters))
        var data = try compressed.decompressed(using: .zlib) as Data
        if !saysWhichFramesAreNeeded {
            data.replaceSubrange(try #require(data.range(of: Data("sdtp".utf8))), with: Data("free".utf8))
        }
        if correctly {
            // A byte for each frame follows the version and flags.
            let frames = try #require(data.range(of: Data("sdtp".utf8))).upperBound + 4
            for i in 0..<40 where i % 20 > 0 { data[frames + i] = i % 2 == 0 ? 0x18 : 0x14 }
        }
        try data.write(to: url)
        return url
    }

    private static let av1 = """
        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
        oBjakbqYenrgNXAFrwFSlXIN/g0=
        """

    /// An MP4 file whose sound the system can't read, as it says that it's MP3.
    static func makeWithUnreadableSound(in folder: URL) async throws -> URL {
        let movie = try await makeWithSound(seconds: 2, compressed: true, in: folder)
        let url = folder.appendingPathComponent("unreadable-sound.mp4")
        try await Exporter.export(asset: AVURLAsset(url: movie), timeRange: nil, to: url, fileType: .mp4) { _ in }
        var data = try Data(contentsOf: url)
        let description = try #require(data.range(of: Data("esds".utf8)))
        // The kind of the data: AAC, as sound.
        let kind = try #require(data.range(of: Data([0x40, 0x15]), in: description.upperBound..<data.count)
                                ?? data.range(of: Data([0x40, 0x14]), in: description.upperBound..<data.count))
        data[kind.lowerBound] = 0x6B
        try data.write(to: url)
        return url
    }

    /// The samples of the first track of this type, compressed unless there are settings to decode them.
    static func samples(of url: URL, _ type: AVMediaType, decodedAs settings: [String: Any]? = nil) async throws -> [CMSampleBuffer] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: type).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        try #require(reader.startReading())
        var samples: [CMSampleBuffer] = []
        while let sample = output.copyNextSampleBuffer() {
            if sample.numSamples > 0, sample.dataBuffer != nil || sample.imageBuffer != nil { samples.append(sample) }
        }
        return samples
    }

    /// The packets of an AAC file, each with the header that it needs in a stream, and when they're heard.
    private static func streamPackets(of sound: URL) async throws -> [(time: Double, data: Data)] {
        var packets: [(time: Double, data: Data)] = []
        for sample in try await samples(of: sound, .audio) {
            var rest = try #require(sample.dataBuffer).dataBytes()[...]
            for index in 0..<sample.numSamples {
                let size = CMSampleBufferGetSampleSize(sample, at: index)
                let length = size + 7
                // Low complexity, 44.1 kHz, mono.
                let header = Data([0xFF, 0xF1, 0x50, 0x40 | UInt8(length >> 11), UInt8(length >> 3 & 0xFF),
                                   UInt8(length & 7) << 5 | 0x1F, 0xFC])
                packets.append((Double(packets.count) * 1024 / 44_100, header + rest.prefix(size)))
                rest = rest.dropFirst(size)
            }
        }
        return packets
    }

    /// A transport stream of this length with a hole in its middle, in packets of 188 bytes. After a long one, the
    /// system stops reading the stream before its end, but reports no error.
    static func makeTransportStream(seconds: Int, damagedPackets: Int, in folder: URL) async throws -> URL {
        let video = try await make(seconds: Double(seconds), keyframeInterval: 30)
        defer { try? FileManager.default.removeItem(at: video) }
        let stream = try await makeTransportStream(from: video, seconds: seconds, in: folder)
        var data = try Data(contentsOf: stream)
        let start = data.count / 188 / 2 * 188
        data.replaceSubrange(start..<(start + damagedPackets * 188), with: Data(count: damagedPackets * 188))
        try data.write(to: stream)
        return stream
    }

    /// Puts the H.264 frames of `video` and `seconds` of AAC silence into an MPEG transport stream, as
    /// TV recordings and camcorders do. `lost` frames are left out, as after damage. The frames can be there twice,
    /// as with two cameras, or the second track can be empty.
    /// `soundType` is what the stream says the sound is: 0x0F for AAC, 0x82 for DTS, which the system can't read.
    /// `zerosAfterFrames` fill up the stream, as some encoders do to keep its data rate.
    static func makeTransportStream(from video: URL, seconds: Int = 2, lost: Set<Int> = [], videoTracks: Int = 1,
                                    isSecondEmpty: Bool = false, zerosAfterFrames: Int = 0, soundType: UInt8 = 0x0F,
                                    in folder: URL) async throws -> URL {
        let sound = folder.appendingPathComponent("sound.m4a")
        try writeSilence(seconds: seconds, compressed: true, to: sound)
        var packets = try await streamPackets(of: sound)[...]
        let frames = try await samples(of: video, .video)
        let format = try #require(frames.first?.formatDescription)

        let videoIDs = (0..<videoTracks).map { 0x110 + $0 }, soundID = 0x101, tableID = 0x1000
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

        for (index, sample) in frames.enumerated() where !lost.contains(index) {
            let isSync = !(sample.sampleAttachments.first?[.notSync] as? Bool ?? false)
            if isSync {
                addTable(0, [0, 1, 0xE0 | UInt8(tableID >> 8), UInt8(tableID & 0xFF)], id: 0)
                func place(_ id: Int) -> [UInt8] { [0xE0 | UInt8(id >> 8), UInt8(id & 0xFF), 0xF0, 0] }
                addTable(2, place(videoIDs[0]) + videoIDs.flatMap { [0x1B] + place($0) } + [soundType] + place(soundID),
                         id: tableID)
            }
            var frame = startCode + Data([9, 0xF0]) + (isSync ? parameterSets : Data())
            // Each part starts with its length instead of a start code.
            var rest = try #require(sample.dataBuffer).dataBytes()[...]
            while rest.count > 4 {
                let length = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                frame += startCode + rest.dropFirst(4).prefix(length)
                rest = rest.dropFirst(4 + length)
            }
            frame += Data(count: zerosAfterFrames)
            // Starts at one second, as no time may be negative.
            let shown = Int64((sample.presentationTimeStamp.seconds + 1) * 90_000)
            let decoding = sample.decodeTimeStamp.isValid ? sample.decodeTimeStamp : sample.presentationTimeStamp
            let decoded = Int64((decoding.seconds + 1) * 90_000)
            let header = Data([0, 0, 1, 0xE0, 0, 0, 0x80, 0xC0, 10]) + timestamp(3, shown) + timestamp(1, decoded)
            for id in isSecondEmpty ? [videoIDs[0]] : videoIDs { addPackets(header + frame, id: id, clock: id == videoIDs[0] ? decoded - 9_000 : nil) }
            while let packet = packets.first, packet.time <= decoding.seconds {
                let length = packet.data.count + 8
                let header = Data([0, 0, 1, 0xC0, UInt8(length >> 8), UInt8(length & 0xFF), 0x80, 0x80, 5])
                addPackets(header + timestamp(2, Int64((packet.time + 1) * 90_000)) + packet.data, id: soundID)
                packets.removeFirst()
            }
        }
        let url = folder.appendingPathComponent("complete.ts")
        try stream.write(to: url)
        return url
    }
}

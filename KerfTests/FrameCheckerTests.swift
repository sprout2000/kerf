import AVFoundation
import Testing
@testable import Kerf

struct FrameCheckerTests {
    private func isDamaged(_ frame: [UInt8], lengthSize: Int = 4, isHEVC: Bool = false, isStream: Bool = false) -> Bool {
        frame.withUnsafeBytes {
            FrameChecker.isDamaged($0, lengthSize: lengthSize, isHEVC: isHEVC, isStream: isStream)
        }
    }

    /// A unit after its length. Type 1 is a picture in both formats.
    private func unit(_ content: [UInt8], header: UInt8 = 1) -> [UInt8] {
        [0, 0, 0, UInt8(content.count + 1), header] + content
    }

    private let picture = [UInt8](repeating: 0x55, count: 40)
    private let zeros = [UInt8](repeating: 0, count: 20)

    @Test(arguments: [false, true])
    func intactFramesAreNotDamaged(isHEVC: Bool) {
        // 2 is also type 1 in HEVC, where the type starts one bit further left.
        let header: UInt8 = isHEVC ? 2 : 1
        #expect(!isDamaged(unit(picture, header: header), isHEVC: isHEVC))
        #expect(!isDamaged(unit([0xF0], header: 9) + unit(picture, header: header), isHEVC: isHEVC))
        #expect(!isDamaged([]))
        #expect(!isDamaged([2, 1, 0x55], lengthSize: 1))
    }

    @Test func lengthsThatDoNotFitAreDamage() {
        #expect(isDamaged(Array(unit(picture).dropLast())))
        #expect(isDamaged(unit(picture) + [0x55, 0x55, 0x55, 0x55, 0x55]))
        #expect(isDamaged(unit(picture) + [0x55]), "Too short for another length")
        #expect(!isDamaged(unit(picture) + [0]))
        #expect(isDamaged(unit(picture, header: 0x81)), "This bit is never set")
    }

    @Test(arguments: [false, true])
    func gapsAreDamage(isHEVC: Bool) {
        let header: UInt8 = isHEVC ? 2 : 1
        #expect(isDamaged(zeros), "Only zeros")
        #expect(isDamaged(unit(picture + zeros + picture, header: header), isHEVC: isHEVC))
    }

    /// Only the length is left, so the type is lost too.
    @Test(arguments: [false, true])
    func gapsFromTheStartOfAUnitAreDamage(isHEVC: Bool) {
        let gap = [UInt8](repeating: 0, count: 100)
        #expect(isDamaged(unit(gap, header: 0), isHEVC: isHEVC))
        #expect(isDamaged(unit(gap + picture, header: 0), isHEVC: isHEVC))
    }

    @Test func gapsThatGoOnToTheEndAreDamage() {
        let gap = [UInt8](repeating: 0, count: 100)
        #expect(isDamaged(unit(picture + gap)))
        #expect(isDamaged(unit(picture) + gap))
        #expect(isDamaged(unit(picture + gap) + unit(picture)))
        #expect(isDamaged(unit([0xF0], header: 9) + zeros), "No picture")
    }

    @Test func aFewZerosAtTheEndAreNotDamage() {
        #expect(!isDamaged(unit(picture) + zeros))
        #expect(!isDamaged(unit(picture + zeros)))
    }

    /// The reader leaves out packets with only zeros, so what a gap leaves is shorter than a packet.
    @Test func onlyLongPaddingInStreamsIsNotDamage() {
        func zeros(_ count: Int) -> [UInt8] { [UInt8](repeating: 0, count: count) }
        #expect(!isDamaged(unit(picture + zeros(200)), isStream: true))
        #expect(isDamaged(unit(picture + zeros(200))))
        #expect(isDamaged(unit(picture + zeros(100)), isStream: true))
        #expect(isDamaged(unit(picture + zeros(184)), isStream: true))
        #expect(isDamaged(unit(zeros(200), header: 0), isStream: true), "No picture")
        #expect(isDamaged(unit(picture + zeros(100) + picture), isStream: true))
    }

    /// The first byte of some intact pictures is 0 in HEVC, but not the second.
    @Test func onlyZerosInHEVCStreamsAreDamage() {
        let gap = [UInt8](repeating: 0, count: 200)
        #expect(isDamaged(unit(gap, header: 0), isHEVC: true, isStream: true))
        #expect(!isDamaged(unit([1] + picture + gap, header: 0), isHEVC: true, isStream: true))
    }

    /// Each recording in a stream counts from the start.
    @Test func frameNumbersAreNotComparedWithThoseOfAnotherVideo() async throws {
        let first = try await TestVideo.make(seconds: 1)
        defer { try? FileManager.default.removeItem(at: first) }
        let second = try await TestVideo.make(seconds: 1, width: 128)
        defer { try? FileManager.default.removeItem(at: second) }
        var numbers = H264FrameNumbers()
        let (old, new) = (try await TestVideo.samples(of: first, .video), try await TestVideo.samples(of: second, .video))
        for (i, sample) in old.prefix(3).enumerated() {
            #expect(numbers.followsLoss(sample, isSync: i == 0) == false)
        }
        var same = numbers, started = numbers
        #expect(same.followsLoss(old[6], isSync: false) == true, "The frames in between are gone")
        #expect(started.followsLoss(new[6], isSync: true) == false)
        #expect(started.followsLoss(new[7], isSync: false) == false)
        // Too short for its length.
        let broken = try CMSampleBuffer(dataBuffer: CMBlockBuffer(length: 8), formatDescription: new[5].formatDescription,
                                        numSamples: 1, sampleTimings: [], sampleSizes: [8])
        #expect(numbers.followsLoss(broken, isSync: false) == nil)
        #expect(numbers.followsLoss(new[6], isSync: false) == true, "Its keyframe is gone")
    }

    /// Each of them can have a few zeros after it.
    @Test func paddingDoesNotAddUpOverManySlices() {
        let slice = unit(picture) + [0, 0, 0, 0]
        #expect(!isDamaged(Array(repeatElement(slice, count: 30).joined())))
        #expect(isDamaged(slice + zeros + zeros + zeros + zeros + slice))
    }

    /// The number has 6 bits.
    private func parameters(profile: UInt8 = 66, lengthCode: String = "011", allowsGaps: Bool = false) -> [UInt8] {
        // The ID, colors if the profile has them, the length, the order, and how many frames to keep.
        let colors = profile == 100 ? "010" + "1" + "1" + "0" + "0" : ""
        var bits = "1" + colors + lengthCode + "011" + "010" + (allowsGaps ? "1" : "0") + "1"
        bits += String(repeating: "0", count: (8 - bits.count % 8) % 8 + 16)
        let bytes = stride(from: 0, to: bits.count, by: 8).map { UInt8(bits.dropFirst($0).prefix(8), radix: 2)! }
        return [0x67, profile, 0, 30] + bytes
    }

    @Test(arguments: [66, 100])
    func theLengthOfFrameNumbersIsFound(profile: UInt8) {
        #expect(H264FrameNumbers.numberLength(in: parameters(profile: profile)) == 6)
        #expect(H264FrameNumbers.numberLength(in: parameters(profile: profile, lengthCode: "1")) == 4)
        #expect(H264FrameNumbers.numberLength(in: [UInt8]()) == nil)
    }

    /// It isn't known which of them a frame uses.
    @Test func frameNumbersOfDifferentLengthsAreNotUsed() {
        let picture: [UInt8] = [0x68, 0xCE, 0x38, 0x80]
        #expect(H264FrameNumbers.numberLength(in: [parameters(), picture]) == 6)
        #expect(H264FrameNumbers.numberLength(in: [parameters(), parameters(profile: 100), picture]) == 6)
        #expect(H264FrameNumbers.numberLength(in: [parameters(), parameters(lengthCode: "1"), picture]) == nil)
        #expect(H264FrameNumbers.numberLength(in: [picture]) == nil)
    }

    /// Then missing numbers don't mean that frames are lost.
    @Test func frameNumbersThatMaySkipSomeAreNotUsed() {
        #expect(H264FrameNumbers.numberLength(in: parameters(allowsGaps: true)) == nil)
    }

    @Test func zerosOutsideOfPicturesAreNotDamage() {
        #expect(!isDamaged(unit(zeros + picture, header: 6) + unit(picture)))
    }
}

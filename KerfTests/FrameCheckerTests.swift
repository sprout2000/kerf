import Testing
@testable import Kerf

struct FrameCheckerTests {
    private func isDamaged(_ frame: [UInt8], lengthSize: Int = 4, isHEVC: Bool = false) -> Bool {
        frame.withUnsafeBytes { FrameChecker.isDamaged($0, lengthSize: lengthSize, isHEVC: isHEVC) }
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

    @Test func zerosOutsideOfPicturesAreNotDamage() {
        #expect(!isDamaged(unit(zeros + picture, header: 6) + unit(picture)))
    }
}

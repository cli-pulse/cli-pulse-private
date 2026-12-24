import XCTest
@testable import HelperKit

/// Terminal output arrives in pieces cut at any byte. Holding back the start
/// of an unfinished character must give the same text as decoding it in one go.
final class UTF8BoundaryTests: XCTestCase {

    /// Decode `bytes` in pieces of `size`, the way the drain loop does.
    private func decodeInPieces(_ bytes: [UInt8], size: Int) -> (text: String, mostHeld: Int) {
        var pending = Data()
        var text = ""
        var mostHeld = 0
        for start in stride(from: 0, to: bytes.count, by: size) {
            let ready = pending + Data(bytes[start..<min(start + size, bytes.count)])
            let held = UTF8Boundary.heldBack(ready)
            mostHeld = max(mostHeld, held)
            pending = Data(ready.suffix(held))
            text += String(decoding: ready.dropLast(held), as: UTF8.self)
        }
        return (text + String(decoding: pending, as: UTF8.self), mostHeld)
    }

    func testEverySplitGivesTheSameText() {
        let text = "漢字かな 한글 é ┌──┐│▌ 🧪👩‍💻 ok"
        let bytes = Array(text.utf8)
        for size in 1...bytes.count {
            let result = decodeInPieces(bytes, size: size)
            XCTAssertEqual(Array(result.text.utf8), bytes, "pieces of \(size) bytes")
            XCTAssertLessThanOrEqual(result.mostHeld, 3)
        }
    }

    func testOnlyAnUnfinishedCharacterIsHeld() {
        XCTAssertEqual(UTF8Boundary.heldBack(Data()), 0)
        XCTAssertEqual(UTF8Boundary.heldBack(Data("ok".utf8)), 0)
        for character in ["é", "中", "🧪"] {
            let bytes = Data(character.utf8)
            XCTAssertEqual(UTF8Boundary.heldBack(bytes), 0, "\(character) is complete")
            for cut in 1..<bytes.count {
                XCTAssertEqual(UTF8Boundary.heldBack(Data("a".utf8) + bytes.prefix(cut)), cut,
                               "\(cut) of the \(bytes.count) bytes of \(character)")
            }
        }
    }

    func testBytesThatCannotStartACharacterAreNotHeld() {
        for bytes: [UInt8] in [[0xFF], [0xC0], [0xC1], [0xF5], [0x80], [0x41, 0x80],
                               [0x80, 0x80, 0x80], [0xF0, 0x9F, 0xA7, 0xAA, 0x80], [0xE4, 0x41]] {
            XCTAssertEqual(UTF8Boundary.heldBack(Data(bytes)), 0, "\(bytes)")
        }
        // Whatever a program prints, the pieces read the same as the whole.
        let interesting: [UInt8] = [0x41, 0x80, 0x9F, 0xA0, 0xBF, 0xC0, 0xC3, 0xE0, 0xE4, 0xED, 0xF0, 0xF4, 0xF5, 0xFF]
        var state: UInt64 = 1
        for _ in 0..<2_000 {
            let bytes = (0..<12).map { _ -> UInt8 in
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return interesting[Int((state >> 33) % UInt64(interesting.count))]
            }
            let whole = Array(String(decoding: bytes, as: UTF8.self).utf8)
            for size in 1...5 {
                XCTAssertEqual(Array(decodeInPieces(bytes, size: size).text.utf8), whole, "\(bytes) in pieces of \(size)")
            }
        }
    }
}

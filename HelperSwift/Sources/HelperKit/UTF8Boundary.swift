import Foundation

/// Terminal output is read in pieces of a fixed size, so a read can end in the
/// middle of a UTF-8 character. Decoded on its own, such a piece turns the
/// character into replacement marks.
enum UTF8Boundary {
    /// How many bytes at the end of `data` begin a character that is not
    /// complete yet (0...3). Bytes that can never become one are not counted.
    static func heldBack(_ data: Data) -> Int {
        var back = 0
        for byte in data.reversed().prefix(3) {
            back += 1
            if byte & 0b1100_0000 == 0b1000_0000 { continue }   // continuation byte
            let length: Int
            switch byte {
            case 0xC2...0xDF: length = 2
            case 0xE0...0xEF: length = 3
            case 0xF0...0xF4: length = 4
            default: return 0
            }
            return back < length ? back : 0
        }
        return 0
    }
}

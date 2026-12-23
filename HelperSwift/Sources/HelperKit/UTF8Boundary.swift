import Foundation

/// Terminal output is read in pieces of a fixed size, so a read can end in the
/// middle of a UTF-8 character. Decoded on its own, such a piece turns the
/// character into replacement marks.
enum UTF8Boundary {
    /// How many bytes at the end of `data` may begin a character that is not
    /// complete yet (0...3). A byte that cannot start a character is not
    /// counted; an impossible pair such as E0 80 waits for the next bytes and
    /// decodes the same.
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

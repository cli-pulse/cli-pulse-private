#if os(macOS)
import Foundation

/// The short pieces of conversation text the session digest keeps (1.66): a
/// title, the last prompt, the last answer, the start of a compaction summary.
///
/// Every piece goes through `snippet`, which redacts BEFORE it truncates. The
/// redactor recognises a token by its shape and a minimum length
/// (`LANEgressRedactor.tokenShapePatterns`), so cutting first could leave the
/// first half of a key, too short to match, in the kept text. Redaction is
/// best effort: it catches the shapes it knows.
enum SessionDigestText {
    /// How much text past the limit is redacted along with it, so that a
    /// secret that starts inside the limit is seen whole. A JSON web token is
    /// the longest shape the redactor knows; this covers typical ones.
    static let redactionMargin = 4096

    /// How many characters of a word the window cuts must have been seen for
    /// it to stay: twice the longest minimum of the redactor's shapes
    /// (`github_pat_` and 20 more).
    static let cutWordKeptFrom = 64

    /// `raw` as one line of at most `limit` characters: whitespace runs become
    /// one space, known secret shapes are replaced, and a longer text ends in
    /// "…". nil when nothing is left.
    static func snippet(_ raw: String, limit: Int) -> String? {
        guard limit > 0 else { return nil }
        // Only the part that can still be shown is redacted, with a margin.
        let windowEnd = raw.index(raw.startIndex, offsetBy: limit + redactionMargin, limitedBy: raw.endIndex) ?? raw.endIndex
        let window = raw[..<windowEnd]
        let cutByWindow = windowEnd < raw.endIndex
        var oneLine = LANEgressRedactor.redact(String(window))
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        // A window that ends inside a word leaves its start, which could be
        // the start of a secret too short for the redactor to know: drop it.
        // (After a long run of whitespace that word can be within the limit.)
        // A longer piece was seen past every shape's minimum length, so it
        // stays: a long text with no spaces (Chinese, a URL) keeps its start.
        if cutByWindow, let last = window.last, !last.isWhitespace {
            let space = oneLine.lastIndex(of: " ")
            let wordStart = space.map { oneLine.index(after: $0) } ?? oneLine.startIndex
            if oneLine.distance(from: wordStart, to: oneLine.endIndex) < cutWordKeptFrom {
                oneLine = space.map { String(oneLine[..<$0]) } ?? ""
            }
        }
        guard !oneLine.isEmpty else { return nil }
        if oneLine.count <= limit, !cutByWindow { return oneLine }
        return String(oneLine.prefix(max(0, limit - 1))) + "…"
    }

    /// An identifier, path or enum value kept whole: nil when empty or
    /// longer than `max` characters, so that a corrupt or hostile record
    /// cannot put a large blob into the digest under a short field's name.
    static func field(_ raw: String?, max: Int) -> String? {
        guard let raw, !raw.isEmpty, raw.count <= max else { return nil }
        return raw
    }

    /// The longest path kept (`PATH_MAX`).
    static let pathLimit = 1024
    /// The longest session id, host id or enum value kept.
    static let idLimit = 128
}
#endif

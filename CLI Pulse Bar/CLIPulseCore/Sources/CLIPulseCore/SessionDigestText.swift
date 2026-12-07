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

    /// `raw` as one line of at most `limit` characters: whitespace runs become
    /// one space, known secret shapes are replaced, and a longer text ends in
    /// "…". nil when nothing is left.
    static func snippet(_ raw: String, limit: Int) -> String? {
        guard limit > 0 else { return nil }
        // Only the part that can still be shown is redacted, with a margin.
        let window = String(raw.prefix(limit + redactionMargin))
        let redacted = LANEgressRedactor.redact(window)
        let oneLine = redacted
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard !oneLine.isEmpty else { return nil }
        let cutByWindow = raw.count > window.count
        if oneLine.count <= limit, !cutByWindow { return oneLine }
        return String(oneLine.prefix(max(0, limit - 1))) + "…"
    }
}
#endif

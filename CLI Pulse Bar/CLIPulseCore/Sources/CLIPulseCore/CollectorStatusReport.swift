#if os(macOS)
import Foundation

/// `devices.collector_status` as 1.65 writes it: one token per configured
/// provider (`CollectorOutcome.telemetryToken`, the worst account's), plus two
/// reserved keys.
///
/// The app and the LoginItem helper both write it and the server keeps
/// whichever map came last, so both build it here. Until 1.64 each had its own
/// words: the helper sent ok/empty/error, left out every tool that was not
/// ready and counted those under `_counts`.
///
/// Diagnostics for us, never a feature gate. No phone reads it.
public enum CollectorStatusReport {
    /// What the app's last log scan found (`LocalScanVerdict`). The helper
    /// scans no logs; it repeats the app's answer. Absent until a 1.65 app has
    /// read this Mac.
    public static let scanKey = "_scan"
    /// Which program wrote the row. The helper's entries are about the helper:
    /// its own keychain access and, in the App Store build, no folder access
    /// at all. Absent from a row written by 1.64 or earlier.
    public static let writerKey = "_writer"

    public enum Writer: String, CaseIterable, Sendable {
        case app, helper
    }

    /// Empty without outcomes: there is nothing to report, and the reserved
    /// keys alone would replace a real row.
    public static func map(
        outcomes: [ProviderKind: CollectorOutcome],
        scan: LocalScanVerdict?,
        writer: Writer
    ) -> [String: String] {
        guard !outcomes.isEmpty else { return [:] }
        var map: [String: String] = [:]
        for (kind, outcome) in outcomes {
            map[kind.rawValue] = outcome.telemetryToken
        }
        map[scanKey] = scan?.rawValue
        map[writerKey] = writer.rawValue
        return map
    }
}
#endif

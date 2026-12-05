import Foundation

/// 1.65: what the app's scan of this Mac's session logs found, as
/// `devices.collector_status` carries it (`CollectorStatusReport.scanKey`).
/// Two of the words are `UploadOutcome.Reason`'s, so the upload log and the
/// report say the same thing. The server keeps 24 characters of a value.
///
/// Not `#if os(macOS)`: `DataRefreshManager.Callbacks` is one struct for every
/// platform. Only a Mac has one.
public enum LocalScanVerdict: String, CaseIterable, Sendable {
    /// At least one usage row in the scan's 30 days.
    case found = "scan_found"
    /// None, with every log folder readable.
    case empty = "scan_empty"
    /// None, and a log folder cannot be read (App Store build). Either
    /// provider's: the usage may be that one's. The folder request
    /// (`AppState.needsScannerFolderAccess`) asks something else, whether
    /// there is any log folder to read, and this never decides it.
    case folderAccessMissing = "folder_access_missing"

    init(foundUsage: Bool, needsFolderAccess: Bool) {
        if foundUsage {
            self = .found
        } else {
            self = needsFolderAccess ? .folderAccessMissing : .empty
        }
    }
}

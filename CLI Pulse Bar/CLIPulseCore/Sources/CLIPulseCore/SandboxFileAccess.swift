#if os(macOS)
import Foundation
import os

/// Provides sandboxed file access using Security-Scoped Bookmarks.
/// Replaces direct `FileManager.default.contents(atPath:)` calls in collectors.
///
/// Usage:
///   let data = SandboxFileAccess.read(path: "/Users/jason/.codex/auth.json")
public enum SandboxFileAccess {

    private static let logger = Logger(subsystem: "yyh.CLI-Pulse", category: "SandboxFileAccess")

    private static func resolveBookmark(for dir: String) -> URL? {
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                BookmarkManager.shared.resolveBookmark(for: dir)
            }
        } else {
            // Use DispatchQueue.main.sync with a safety check to avoid deadlocks.
            // If the main thread is somehow blocked waiting on us, this will still
            // deadlock — but that scenario requires a circular dependency that
            // shouldn't occur in normal collector flows.
            var result: URL?
            DispatchQueue.main.sync {
                result = MainActor.assumeIsolated {
                    BookmarkManager.shared.resolveBookmark(for: dir)
                }
            }
            return result
        }
    }

    /// 1.65: what this process may say about `directory`
    /// (`CollectorReadinessProbe.FolderGrant`). Opens the grant when there is
    /// one, as `read` and `fileExists` do.
    public static func grant(for directory: String) -> CollectorReadinessProbe.FolderGrant {
        grant(opened: resolveBookmark(for: directory) != nil) {
            BookmarkManager.hasGrant(covering: directory)
        }
    }

    /// The rule, apart from the two lookups. Opening comes first: in the app,
    /// a bookmark that will never open again is removed by the failed attempt,
    /// and the question after it then says nobody granted the folder.
    static func grant(opened: Bool, isOnFile: () -> Bool) -> CollectorReadinessProbe.FolderGrant {
        if opened { return .open }
        return isOnFile() ? .unusable : .notGranted
    }

    /// Read a file, resolving the parent directory's bookmark if needed.
    /// Returns nil if no bookmark access is available.
    public static func read(path: String) -> Data? {
        // First try direct read (works if not sandboxed or already accessing)
        if let data = FileManager.default.contents(atPath: path) {
            return data
        }

        // Try resolving a bookmark for the parent directory
        let parentDir = (path as NSString).deletingLastPathComponent
        if resolveBookmark(for: parentDir) != nil {
            // Bookmark resolved, try reading again
            let data = FileManager.default.contents(atPath: path)
            if data == nil {
                logger.debug("Bookmark resolved for \(parentDir, privacy: .public) but file not found: \(path, privacy: .public)")
            }
            return data
        }

        // Try walking up to find a matching bookmark
        var dir = parentDir
        while dir.count > 1 {
            if resolveBookmark(for: dir) != nil {
                return FileManager.default.contents(atPath: path)
            }
            dir = (dir as NSString).deletingLastPathComponent
        }

        logger.debug("No bookmark available for: \(path, privacy: .public)")
        return nil
    }

    /// Write data to a file, resolving the parent directory's bookmark if needed.
    public static func write(data: Data, to path: String) -> Bool {
        let parentDir = (path as NSString).deletingLastPathComponent

        // Ensure parent directory bookmark is resolved
        _ = resolveBookmark(for: parentDir)

        // Try writing
        do {
            // Ensure directory exists
            try FileManager.default.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true
            )
            // Atomic (temp-file + rename) so a concurrent reader — e.g. `agy`
            // or gemini-cli re-reading its own token file — never observes the
            // truncate-before-write window and unmarshals empty/partial JSON.
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            logger.error("Failed to write to \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Check if a file exists, resolving bookmarks if needed.
    public static func fileExists(at path: String) -> Bool {
        if FileManager.default.fileExists(atPath: path) {
            return true
        }
        // Try with bookmark
        let parentDir = (path as NSString).deletingLastPathComponent
        if resolveBookmark(for: parentDir) != nil {
            return FileManager.default.fileExists(atPath: path)
        }
        return false
    }
}
#endif

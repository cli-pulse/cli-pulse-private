#if os(macOS)
import Foundation

/// 1.65 (A3): which folder CLI Pulse asks for
/// (`BookmarkManager.requestAccess(_:sheetOn:)`).
public enum FolderRequest: Equatable, Sendable {
    case home
    /// `.claude` and `.codex` only: hidden files shown, several may be selected.
    case toolFolders
    /// One folder: a row of Settings › Advanced › CLI Tool Access, the Codex
    /// card's link, or "Choose .claude Folder…" on the Sessions tab and in
    /// Settings › Notifications.
    case directory(BookmarkManager.KnownDirectory)
}

/// What came of it. "No" has four forms, and until 1.64 all of them looked
/// like a success: the panel closed and nothing was said.
public enum FolderRequestAnswer: Equatable, Sendable {
    case granted
    /// Kept, but the folder that was asked for is not in it (`~/.gemini`, when
    /// the logs were).
    case grantedOther
    case wrongFolder
    case cancelled
    /// macOS made no bookmark, or would not open the one it made.
    case failed
    /// 1.65: some of the chosen folders were kept, and macOS made no bookmark
    /// for the others, or would not open it. Read as `.granted`, it took the
    /// rows away, and nothing said why that tool stayed unread. Only the
    /// panel of `.toolFolders` takes several folders, so only it gets this.
    /// `notSaved`: those folders, as the person knows them ("~/.codex").
    case partlyGranted(notSaved: [String])
}

/// Which of the chosen folders to keep. Paths only, so it is tested without a
/// panel.
public enum FolderPick {
    public struct Roots: Equatable, Sendable {
        public let home: String
        /// `CostUsageScanner.sandboxScanRoots`, expanded.
        public let logs: [String]
        /// The other folders a collector reads, and `$CODEX_HOME` when set.
        public let others: [String]

        public init(home: String, logs: [String], others: [String]) {
            self.home = home
            self.logs = logs
            self.others = others
        }

        @MainActor
        static var thisMac: Roots {
            let home = realUserHome()
            var others = BookmarkManager.knownDirectories.map(\.expandedPath)
            if let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"], !codexHome.isEmpty {
                others.append(codexHome)
            }
            return Roots(
                home: home,
                logs: CostUsageScanner.sandboxScanRoots.map {
                    (home as NSString).appendingPathComponent(String($0.dropFirst(2))) // drop "~/"
                },
                others: others)
        }
    }

    /// A folder covers a root when it is that root or an ancestor of it: what
    /// a bookmark on it opens (`BookmarkManager.covers`).
    public static func covers(_ folder: String, _ root: String) -> Bool {
        BookmarkManager.covers(root, keys: [BookmarkManager.canonicalKey(forPath: folder)])
    }

    /// - Returns: the picks to keep, as they were given, and the answer if
    ///   every one of them can be kept.
    public static func evaluate(
        _ picked: [String], for request: FolderRequest, roots: Roots
    ) -> (keep: [String], answer: FolderRequestAnswer) {
        guard !picked.isEmpty else { return ([], .cancelled) }
        let wanted: [String]
        switch request {
        case .home, .toolFolders: wanted = roots.logs
        case .directory(let directory): wanted = [directory.expandedPath]
        }
        let useful = wanted + roots.logs + roots.others
        let keep = picked.filter { pick in
            // Asked for less than the home folder: not given more.
            if request == .toolFolders, covers(pick, roots.home) { return false }
            return useful.contains { covers(pick, $0) }
        }
        guard !keep.isEmpty else { return ([], .wrongFolder) }
        let hasWanted = keep.contains { pick in wanted.contains { covers(pick, $0) } }
        return (keep, hasWanted ? .granted : .grantedOther)
    }

    /// 1.65: a chosen folder as the person knows it, "~/.codex", for a
    /// message. The panel gives the real path, with the user name in it.
    static func shown(_ path: String, home: String) -> String {
        let home = home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home
        if path == home { return "~" }
        guard path.hasPrefix(home + "/") else { return path }
        return "~" + String(path.dropFirst(home.count))
    }
}
#endif

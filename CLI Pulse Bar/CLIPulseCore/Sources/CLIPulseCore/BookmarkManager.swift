#if os(macOS)
import Foundation
import AppKit
import os

/// Manages Security-Scoped Bookmarks for accessing CLI tool credential files
/// outside the App Sandbox. Bookmarks are stored in the app group UserDefaults
/// so they persist across launches.
///
/// Usage:
///   1. Main app calls `requestAccess(_:sheetOn:)`, which shows an NSOpenPanel
///   2. Bookmark data stored in app group
///   3. `resolveBookmark(for:)` restores access on subsequent launches
///   4. `SandboxFileAccess.read(path:)` uses this to read files
///
/// The LoginItem helper shares the app group but can open none of these
/// bookmarks: see `Role`.
@MainActor
public final class BookmarkManager {
    public static let shared = BookmarkManager(role: .of(bundleIdentifier: Bundle.main.bundleIdentifier))

    /// What this process may do with the stored bookmarks.
    ///
    /// An app-scoped bookmark opens only in the app that made it. The LoginItem
    /// helper is another app, so resolving there always throws (measured on
    /// macOS 27.2.1: `NSCocoaErrorDomain` 256), and up to 1.64 that throw pruned
    /// the bookmark from the shared store. With background sync on, the folder
    /// access the user had just granted was gone at the next launch. The helper
    /// may therefore look the grants up and nothing else.
    enum Role: Equatable {
        case owner
        case reader

        static func of(bundleIdentifier: String?) -> Role {
            switch bundleIdentifier {
            case "yyh.CLI-Pulse.helper", "app.clipulse.qa.local.helper": return .reader
            default: return .owner
            }
        }
    }

    /// The system calls, so that a test can make a bookmark that will not open.
    struct SystemAccess {
        var make: (URL) throws -> Data = {
            try $0.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        var resolve: (Data) throws -> (url: URL, isStale: Bool) = { data in
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            return (url, isStale)
        }
        var start: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }
    }

    private let role: Role
    /// 1.65: whether this process runs in the App Sandbox, so whether the
    /// stored bookmarks are its own. The direct-download app has the App Store
    /// app's bundle id and app group, and it reads folders without a bookmark,
    /// so it has nothing to gain from changing what the other copy saved.
    private let isSandboxed: Bool
    private let system: SystemAccess
    private let store: () -> UserDefaults?
    private let logger = Logger(subsystem: "yyh.CLI-Pulse", category: "BookmarkManager")
    nonisolated private static let suiteName = "group.yyh.CLI-Pulse"
    nonisolated static let bookmarksKey = "security_scoped_bookmarks"
    /// Posted on the main actor when the app changes its folder grants: one
    /// given, one taken back or pruned, one written again.
    public static let grantsDidChange = Notification.Name("BookmarkManager.grantsDidChange")

    /// Currently active security-scoped resource URLs (need to be stopped when done)
    private var activeResources: [String: URL] = [:]

    /// 1.65: the folders whose bookmark the direct-download app could not open.
    /// It does not remove them (`isSandboxed`), so without this every lookup
    /// would ask macOS again, on the main thread, and log the same error.
    private var unopenableHere: Set<String> = []

    /// Known directories that collectors need access to
    public struct KnownDirectory: Identifiable, Equatable, Sendable {
        public let id: String
        public let path: String           // e.g. "~/.codex/"
        public let displayName: String    // English source title, e.g. "Codex CLI" — show `localizedDisplayName`
        public let detectionFile: String? // e.g. "auth.json" — nil = check only dir existence
        /// v1.9.4: when true, this entry is shown in the folder-access UI even
        /// if the sandbox reports the directory as missing. Use for cost-scan
        /// dirs (`~/.codex/sessions/` etc.) that the sandbox hides until a
        /// bookmark is granted. Without this flag, `FolderAccessView` would
        /// filter them out of the list the user sees, creating a chicken/egg.
        public let alwaysShow: Bool

        /// The row title to SHOW. Localized at render time, keyed by the stable `id`,
        /// so it follows the in-app language switch even though FolderAccessView holds
        /// these structs in @State from `onAppear`. (A computed `knownDirectories`
        /// was tried first: it froze in that snapshot anyway, and a computed static
        /// on this @MainActor class also lost the nonisolated access the stored
        /// table had.) Titles that are product names stay as written.
        public var localizedDisplayName: String {
            switch id {
            case "clipulse-config": return L10n.folderAccess.dirClipulseConfig
            case "clipulse-data": return L10n.folderAccess.dirClipulseData
            case "codex-sessions": return L10n.folderAccess.dirCodexSessionLogs
            case "codex-archived-sessions": return L10n.folderAccess.dirCodexArchivedLogs
            case "claude-projects": return L10n.folderAccess.dirClaudeSessionLogs
            default: return displayName
            }
        }

        public init(id: String, path: String, displayName: String, detectionFile: String? = nil, alwaysShow: Bool = false) {
            self.id = id
            self.path = path
            self.displayName = displayName
            self.detectionFile = detectionFile
            self.alwaysShow = alwaysShow
        }

        public var expandedPath: String {
            (realUserHome() as NSString).appendingPathComponent(
                String(path.dropFirst(2)) // drop "~/"
            )
        }

        /// Check if this directory exists on disk (unreliable inside the
        /// sandbox for dirs that haven't been granted a bookmark yet; callers
        /// that need to always surface an entry should use `alwaysShow`).
        public var isInstalled: Bool {
            if let file = detectionFile {
                let filePath = (expandedPath as NSString).appendingPathComponent(file)
                return FileManager.default.fileExists(atPath: filePath)
            }
            return FileManager.default.fileExists(atPath: expandedPath)
        }
    }

    nonisolated public static let knownDirectories: [KnownDirectory] = [
        KnownDirectory(id: "codex", path: "~/.codex/", displayName: "Codex CLI", detectionFile: "auth.json"),
        // Named for the Gemini CLI alone: the panel asks for "read access to …
        // credentials", and since 1.67 no others are read there.
        // alwaysShow: an Antigravity (`agy`)-only user has no oauth_creds.json,
        // and under the sandbox `fileExists` reports the dir missing until a
        // bookmark is granted — so without this the Gemini row (and its Grant
        // button) is filtered out. Access is of use to that user too: it shows
        // that Antigravity is used (`GeminiCollector.antigravityIsUsed`), so the
        // Gemini card says why it has no limits instead of asking for a login.
        KnownDirectory(id: "gemini", path: "~/.gemini/", displayName: "Gemini CLI", detectionFile: "oauth_creds.json", alwaysShow: true),
        KnownDirectory(id: "claude", path: "~/.claude/", displayName: "Claude CLI", detectionFile: ".credentials.json"),
        KnownDirectory(id: "clipulse-config", path: "~/.config/clipulse/", displayName: "CLI Pulse Config", detectionFile: nil),
        KnownDirectory(id: "clipulse-data", path: "~/.clipulse/", displayName: "CLI Pulse Data", detectionFile: nil),
        KnownDirectory(id: "kilo", path: "~/.local/share/kilo/", displayName: "Kilo CLI", detectionFile: "auth.json"),
        KnownDirectory(id: "jetbrains", path: "~/Library/Application Support/JetBrains/", displayName: "JetBrains IDEs", detectionFile: nil),
        // v1.9.4: cost/token scanner roots. Sandbox hides these until granted,
        // so `alwaysShow: true` ensures the user sees the Grant buttons.
        KnownDirectory(id: "codex-sessions",          path: "~/.codex/sessions/",          displayName: "Codex Session Logs",    detectionFile: nil, alwaysShow: true),
        KnownDirectory(id: "codex-archived-sessions", path: "~/.codex/archived_sessions/", displayName: "Codex Archived Logs",   detectionFile: nil, alwaysShow: true),
        KnownDirectory(id: "claude-projects",         path: "~/.claude/projects/",         displayName: "Claude Session Logs",   detectionFile: nil, alwaysShow: true),
        KnownDirectory(id: "claude-config-projects",  path: "~/.config/claude/projects/",  displayName: "Claude (CONFIG_DIR)",   detectionFile: nil, alwaysShow: true),
    ]

    init(
        role: Role,
        isSandboxed: Bool = MASSandboxGate.isSandboxed,
        system: SystemAccess = SystemAccess(),
        store: @escaping () -> UserDefaults? = { UserDefaults(suiteName: BookmarkManager.suiteName) }
    ) {
        self.role = role
        self.isSandboxed = isSandboxed
        self.system = system
        self.store = store
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillTerminate),
            name: NSApplication.willTerminateNotification,
            object: nil
        )
    }

    @objc nonisolated private func appWillTerminate() {
        // willTerminateNotification is delivered on main thread, so we're already on MainActor.
        // Use assumeIsolated to bridge the nonisolated @objc boundary synchronously.
        MainActor.assumeIsolated {
            stopAccessingAll()
            logger.info("Stopped accessing all security-scoped resources on termination")
        }
    }

    // MARK: - Bookmark Storage

    /// All stored bookmark data, keyed by directory path
    private func loadBookmarks() -> [String: Data] { Self.storedBookmarks(in: store()) }

    nonisolated private static func storedBookmarks(in defaults: UserDefaults?) -> [String: Data] {
        guard let defaults,
              let data = defaults.data(forKey: bookmarksKey),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        // Decode base64 bookmark data
        var result: [String: Data] = [:]
        for (key, b64) in dict {
            if let bookmarkData = Data(base64Encoded: b64) {
                result[key] = bookmarkData
            }
        }
        return result
    }

    private func saveBookmarks(_ bookmarks: [String: Data]) {
        guard role == .owner else { return }
        var dict: [String: String] = [:]
        for (key, data) in bookmarks {
            dict[key] = data.base64EncodedString()
        }
        guard let defaults = store(),
              let jsonData = try? JSONSerialization.data(withJSONObject: dict) else { return }
        defaults.set(jsonData, forKey: Self.bookmarksKey)
        NotificationCenter.default.post(name: Self.grantsDidChange, object: self)
        // No `defaults.synchronize()`: it's deprecated and forces a synchronous
        // cfprefsd XPC flush. saveBookmarks() is reachable on the launch/main
        // path (resolveAllBookmarks → stale re-store / prune), so the sync
        // flush was a main-thread block; the system coalesces cross-process
        // writes without it.
    }

    // MARK: - Access Management

    /// v1.9.4: canonicalize a directory path before using it as a bookmark
    /// lookup key. macOS symlinks `/var` → `/private/var`, and `NSOpenPanel`
    /// may return the resolved form while a scanner may construct the raw
    /// form (or vice versa). Without this normalization, lookups miss.
    /// Also strips a trailing slash for consistency.
    nonisolated public static func canonicalKey(forPath path: String) -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        var p = url.path
        if p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Check if we have a bookmark for a directory, OR for any ancestor
    /// directory (a bookmark on `/Users/jason` covers `/Users/jason/.codex/`).
    /// v1.9.4: walking up matches the read flow in `SandboxFileAccess.read`,
    /// so the UI shouldn't claim "no access" when a parent grant covers it.
    public func hasAccess(to directoryPath: String) -> Bool {
        Self.covers(directoryPath, keys: Set(loadBookmarks().keys))
    }

    /// 1.65: `hasAccess(to:)` for the collectors, which run off the main
    /// actor. Nothing it reads is the main actor's: the grants are in the app
    /// group's defaults, which any thread may read, and looking one up opens
    /// none. Whether this process can use the grant is `resolveBookmark`'s
    /// question.
    nonisolated static func hasGrant(
        covering directoryPath: String,
        in defaults: UserDefaults? = UserDefaults(suiteName: BookmarkManager.suiteName)
    ) -> Bool {
        covers(directoryPath, keys: Set(storedBookmarks(in: defaults).keys))
    }

    /// Whether a grant on one of `keys` covers the folder: the folder itself
    /// or any ancestor of it.
    nonisolated static func covers(_ directoryPath: String, keys: Set<String>) -> Bool {
        var dir = canonicalKey(forPath: directoryPath)
        while dir.count > 1 {
            if keys.contains(dir) { return true }
            // Also try unnormalized form for back-compat with v1.9.3 entries.
            if keys.contains(dir + "/") { return true }
            dir = (dir as NSString).deletingLastPathComponent
        }
        // 1.65: "Macintosh HD" can be chosen in the panel too.
        return keys.contains("/")
    }

    /// Writes back a bookmark that macOS called stale. A new grant goes through
    /// `requestAccess(_:sheetOn:)`.
    public func storeBookmark(for url: URL) {
        do {
            let bookmarkData = try system.make(url)
            let key = Self.canonicalKey(forPath: url.path)
            var bookmarks = loadBookmarks()
            bookmarks[key] = bookmarkData
            saveBookmarks(bookmarks)
            unopenableHere.remove(key)
            logger.info("Stored bookmark for: \(key, privacy: .public)")
        } catch {
            logger.error("Failed to create bookmark for \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Resolve a stored bookmark and start accessing the security-scoped resource.
    /// v1.9.4: walks up the directory chain to find a usable ancestor bookmark
    /// (an `/Users/jason` bookmark covers all its descendants). v1.28: a bookmark
    /// whose DATA can't be parsed (resolve throws — permanent, e.g. signature
    /// rotation invalidated it) IS pruned so the row honestly flips back to
    /// "Grant" and the user can re-grant; a transient access refusal
    /// (`startAccessingSecurityScopedResource()==false`) is still kept.
    /// Always nil in the LoginItem helper (`Role`).
    @discardableResult
    public func resolveBookmark(for directoryPath: String) -> URL? {
        guard role == .owner else { return nil }
        let bookmarks = loadBookmarks()
        var dir = Self.canonicalKey(forPath: directoryPath)
        while true {
            // Already active (check both canonical + raw for back-compat)?
            if let active = activeResources[dir] { return active }
            if let active = activeResources[dir + "/"] { return active }

            if !unopenableHere.contains(dir), let data = bookmarks[dir] ?? bookmarks[dir + "/"] {
                if let url = resolveBookmarkData(data, key: dir, sourcePath: directoryPath) {
                    return url
                }
                // Resolved-but-failed: don't remove; try ancestor instead.
            }
            guard dir.count > 1 else { return nil }
            dir = (dir as NSString).deletingLastPathComponent
        }
    }

    /// Resolve a single bookmark blob. Returns the active URL on success, or
    /// nil on failure. A `startAccessingSecurityScopedResource()` refusal is
    /// treated as TRANSIENT and the bookmark is kept; a resolve THROW (the
    /// bookmark data itself can't be parsed — "couldn't be opened because it
    /// isn't in the correct format") is PERMANENT and the dead bookmark is
    /// pruned so the directory reverts to un-granted.
    private func resolveBookmarkData(_ bookmarkData: Data, key: String, sourcePath: String) -> URL? {
        do {
            let (url, isStale) = try system.resolve(bookmarkData)

            // 1.65: only the sandboxed app writes one back (`isSandboxed`).
            if isStale, isSandboxed {
                logger.warning("Bookmark stale for: \(key, privacy: .public), re-storing")
                storeBookmark(for: url)
            }

            if system.start(url) {
                activeResources[key] = url
                return url
            } else {
                logger.error("Failed to start accessing security-scoped resource: \(key, privacy: .public)")
                return nil
            }
        } catch {
            logger.error("Failed to resolve bookmark for \(key, privacy: .public) (sourced from \(sourcePath, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            // The bookmark DATA is unresolvable — this is PERMANENT, not
            // transient. App-scoped security bookmarks are bound to the app's
            // code signature, so a Distribution-cert rotation / re-sign / a
            // differently-signed build invalidates every stored bookmark
            // ("isn't in the correct format"). Keeping the dead bookmark left
            // the directory reading "Granted" forever while the scan silently
            // saw zero files — the $9.6-instead-of-$9,940 bug. Prune it so the
            // row reverts to un-granted and the grant prompt re-surfaces, which
            // lets the user re-grant and get a fresh, resolvable bookmark.
            //
            // 1.65: the sandboxed app only (`isSandboxed`). A bookmark that a
            // differently signed copy cannot open may be a good one of the App
            // Store copy's: starting the direct-download app once could remove
            // every grant. That app leaves it alone, and is done asking.
            if isSandboxed {
                pruneBookmark(key: key)
            } else {
                unopenableHere.insert(key)
            }
            return nil
        }
    }

    /// Remove a single unresolvable bookmark from persistent storage (both the
    /// canonical and trailing-slash keys) so its directory reverts to
    /// "not granted" and the folder is asked for again ("Finish setup", Settings).
    private func pruneBookmark(key: String) {
        var bookmarks = loadBookmarks()
        let removed = bookmarks.removeValue(forKey: key) != nil
        let removedSlash = bookmarks.removeValue(forKey: key + "/") != nil
        guard removed || removedSlash else { return }
        saveBookmarks(bookmarks)
        activeResources.removeValue(forKey: key)
        logger.warning("Pruned unresolvable bookmark for: \(key, privacy: .public)")
    }

    /// Stop accessing all security-scoped resources
    public func stopAccessingAll() {
        for (_, url) in activeResources {
            url.stopAccessingSecurityScopedResource()
        }
        activeResources.removeAll()
    }

    /// Revoke a specific bookmark
    public func revokeAccess(for directoryPath: String) {
        if let url = activeResources.removeValue(forKey: directoryPath) {
            url.stopAccessingSecurityScopedResource()
        }
        var bookmarks = loadBookmarks()
        bookmarks.removeValue(forKey: directoryPath)
        saveBookmarks(bookmarks)
        logger.info("Revoked bookmark for: \(directoryPath, privacy: .public)")
    }

    /// Resolve all stored bookmarks. Call shortly AFTER launch (from a
    /// deferred `Task`), NOT synchronously from `App.init()`: each
    /// `resolveBookmark` does slow sandbox XPC (`URL(resolvingBookmarkData:)`
    /// + `startAccessingSecurityScopedResource()`), so resolving a batch
    /// synchronously on the main thread at startup stalled launch. `await
    /// Task.yield()` between bookmarks keeps the batch chunked into the run
    /// loop so it can never block the main thread long enough to register as
    /// an App-Hang.
    public func resolveAllBookmarks() async {
        let bookmarks = loadBookmarks()
        for path in bookmarks.keys {
            resolveBookmark(for: path)
            await Task.yield()
        }
        logger.info("Resolved \(self.activeResources.count)/\(bookmarks.count) bookmarks")
    }

    /// Get access status for all known directories
    public func accessStatus() -> [(directory: KnownDirectory, hasAccess: Bool, isInstalled: Bool)] {
        Self.knownDirectories.map { dir in
            (directory: dir, hasAccess: hasAccess(to: dir.expandedPath), isInstalled: dir.isInstalled)
        }
    }

    // MARK: - Asking for a folder (1.65)

    /// The folder panel, as a sheet on `window`, and what came of it. Never
    /// `runModal()`: run from a task, it stops the main queue until the panel
    /// closes, and everything that waits for the main actor with it.
    public func requestAccess(_ request: FolderRequest, sheetOn window: NSWindow) async -> FolderRequestAnswer {
        let panel = NSOpenPanel()
        panel.prompt = L10n.folderAccess.panelPrompt
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = URL(fileURLWithPath: realUserHome())
        switch request {
        case .home:
            panel.message = L10n.folderAccess.panelMessageHome(L10n.folderAccess.panelPrompt)
        case .toolFolders:
            panel.message = L10n.finishSetup.folderPanelTools(L10n.folderAccess.panelPrompt)
            panel.showsHiddenFiles = true
            panel.allowsMultipleSelection = true
        case .directory(let directory):
            panel.message = L10n.folderAccess.panelMessageDirectory(directory.localizedDisplayName)
            panel.showsHiddenFiles = true
            panel.directoryURL = URL(fileURLWithPath: directory.expandedPath)
        }
        let response = await withCheckedContinuation { (answered: CheckedContinuation<NSApplication.ModalResponse, Never>) in
            panel.beginSheetModal(for: window) { answered.resume(returning: $0) }
        }
        guard response == .OK else { return .cancelled }
        return accept(panel.urls, for: request, roots: .thisMac)
    }

    /// Keeps what `FolderPick` says to keep of the chosen folders, and opens
    /// it. Apart from the panel, for tests (`SystemAccess`).
    func accept(_ picked: [URL], for request: FolderRequest, roots: FolderPick.Roots) -> FolderRequestAnswer {
        guard role == .owner else { return .failed }
        let pick = FolderPick.evaluate(picked.map(\.path), for: request, roots: roots)
        guard !pick.keep.isEmpty else { return pick.answer }
        var opened: [String] = [], notSaved: [String] = []
        for url in picked where pick.keep.contains(url.path) {
            if keepIfItOpens(url) { opened.append(url.path) } else { notSaved.append(url.path) }
        }
        guard !opened.isEmpty else { return .failed }
        // 1.65: .claude saved and .codex not. Called a plain grant, the card
        // said it worked and its rows went, and Codex stayed unread with no
        // word of it. Called `.grantedOther` (.gemini saved), it told the
        // person to select .codex, which they had.
        guard notSaved.isEmpty else {
            return .partlyGranted(notSaved: notSaved.map { FolderPick.shown($0, home: roots.home) })
        }
        return FolderPick.evaluate(opened, for: request, roots: roots).answer
    }

    /// Makes a bookmark, opens it, and only then puts it in the store. An
    /// earlier grant of the same folder stays as it is until the new one is
    /// known to work, in the store and open: asked for again and refused, the
    /// home folder would otherwise be lost, and all usage with it.
    private func keepIfItOpens(_ url: URL) -> Bool {
        let key = Self.canonicalKey(forPath: url.path)
        do {
            let bookmark = try system.make(url)
            let opened = try system.resolve(bookmark).url
            guard system.start(opened) else {
                logger.error("A new bookmark did not open: \(key, privacy: .public)")
                return false
            }
            var bookmarks = loadBookmarks()
            bookmarks[key] = bookmark
            saveBookmarks(bookmarks)
            guard loadBookmarks()[key] == bookmark else {
                opened.stopAccessingSecurityScopedResource()
                logger.error("A new bookmark was not saved: \(key, privacy: .public)")
                return false
            }
            // Open at once: the scan reads through FileManager and needs an
            // active resource, not a stored bookmark. An earlier one for this
            // folder is left open rather than closed under a running scan.
            activeResources[key] = opened
            unopenableHere.remove(key)
            logger.info("Stored and opened bookmark for: \(key, privacy: .public)")
            return true
        } catch {
            logger.error("Failed to make a bookmark for \(key, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}

// MARK: - Real Home Directory Helper

/// Resolve the real user home directory, bypassing App Sandbox container path.
/// Uses the thread-safe `passwdHomeDirectory()` (`getpwuid_r`).
func realUserHome() -> String {
    passwdHomeDirectory() ?? NSHomeDirectory()
}
#endif

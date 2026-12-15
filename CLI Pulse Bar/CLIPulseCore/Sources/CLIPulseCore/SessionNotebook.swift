#if os(macOS)
import Combine
import CryptoKit
import Foundation

/// The user's own notes in the session notebook (1.66 D): one "next step"
/// line per session, a note per project, and pinned and done marks.
///
/// Kept on this Mac only, in Application Support: never synced or uploaded.
/// Kept on sign-out (they belong to the Mac, not the account); "Delete all
/// notes" in Settings removes them.
///
/// Internal to CLIPulseCore: an app reads the notes only through
/// `SessionWorkbench`, which leaves them out while "Hide personal information"
/// is on (scripts/check_personal_info_mask.py, rule 7).
struct SessionNotebook: Codable, Equatable, Sendable {
    static let currentVersion = 1
    /// In characters, for what the user types. A note merged from a
    /// continued session's (`SessionNotebookStore.note(for:aliases:)`) may be
    /// longer: nothing in it is cut.
    static let nextStepLimit = 200
    static let projectNoteLimit = 5000

    struct SessionNote: Codable, Equatable, Sendable {
        var nextStep = ""
        var pinned = false
        var done = false

        init(nextStep: String = "", pinned: Bool = false, done: Bool = false) {
            self.nextStep = nextStep
            self.pinned = pinned
            self.done = done
        }

        var isEmpty: Bool { nextStep.isEmpty && !pinned && !done }

        private enum CodingKeys: String, CodingKey { case nextStep, pinned, done }

        // A field added later without a new version must not make the file
        // unreadable: every field may be missing.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            nextStep = try c.decodeIfPresent(String.self, forKey: .nextStep) ?? ""
            pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
            done = try c.decodeIfPresent(Bool.self, forKey: .done) ?? false
        }
    }

    var version = currentVersion
    /// By session key (`SessionDigest.key`).
    var sessions: [String: SessionNote] = [:]
    /// By project key.
    var projects: [String: String] = [:]

    init() {}

    private enum CodingKeys: String, CodingKey { case version, sessions, projects }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        sessions = try c.decodeIfPresent([String: SessionNote].self, forKey: .sessions) ?? [:]
        projects = try c.decodeIfPresent([String: String].self, forKey: .projects) ?? [:]
    }
}

/// Reads and writes the notebook file, `notebook-v1.json`: written whole to a
/// 0600 temporary file, flushed, then renamed over the old one, so a process
/// killed mid-write leaves the last file whole. Each change is made to what
/// the file holds then: another copy of the app may have written it.
@MainActor
public final class SessionNotebookStore: ObservableObject {
    public static let shared = SessionNotebookStore()
    public static let fileName = "notebook-v1.json"

    /// Internal: an app reads the notes only through `SessionWorkbench`,
    /// which leaves them out while "Hide personal information" is on.
    @Published private(set) var notebook = SessionNotebook()
    /// Nothing is written: a newer app wrote the file, or it is there but
    /// could not be read, or could not be kept aside.
    @Published public private(set) var isReadOnly = false
    /// The last change was not written to disk.
    @Published public private(set) var lastSaveFailed = false
    /// How many times every note was deleted: an open editor drops its text.
    @Published private(set) var deletions = 0

    /// The session that continued each earlier log (`adopt`).
    private var continuedBy: [String: String] = [:]

    private let directory: URL
    private var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

    /// `~/Library/Application Support/CLIPulse`, or the sandbox container's.
    public nonisolated static func defaultDirectory() -> URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("CLIPulse", isDirectory: true)
    }

    public init(directory: URL = SessionNotebookStore.defaultDirectory()) {
        self.directory = directory
        load()
    }

    // MARK: - Sessions

    /// The note of a session, with those kept under the keys it continued
    /// from (`SessionDigest.aliasKeys`): the next steps joined, whole, pinned
    /// or done if any is.
    func note(for key: String, aliases: [String] = []) -> SessionNotebook.SessionNote {
        var note = SessionNotebook.SessionNote()
        var steps: [String] = []
        for key in [key] + aliases {
            guard let found = notebook.sessions[key] else { continue }
            // By fragment: a note merged before holds its steps joined.
            for step in found.nextStep.components(separatedBy: Self.joiner) where !step.isEmpty && !steps.contains(step) {
                steps.append(step)
            }
            note.pinned = note.pinned || found.pinned
            note.done = note.done || found.done
        }
        note.nextStep = steps.joined(separator: Self.joiner)
        return note
    }

    func note(for digest: SessionDigest) -> SessionNotebook.SessionNote {
        note(for: digest.key, aliases: digest.aliasKeys)
    }

    /// One line, at most `nextStepLimit` characters, or as long as the note
    /// merged from a continued session's is: editing it loses nothing.
    public func setNextStep(_ text: String, for key: String, aliases: [String] = []) {
        let limit = max(SessionNotebook.nextStepLimit, note(for: key, aliases: aliases).nextStep.count)
        update(key, aliases: aliases) { $0.nextStep = Self.line(text, limit: limit) }
    }

    public func setPinned(_ pinned: Bool, for key: String, aliases: [String] = []) {
        update(key, aliases: aliases) { $0.pinned = pinned }
    }

    public func setDone(_ done: Bool, for key: String, aliases: [String] = []) {
        update(key, aliases: aliases) { $0.done = done }
    }

    func setNextStep(_ text: String, for digest: SessionDigest) {
        setNextStep(text, for: digest.key, aliases: digest.aliasKeys)
    }

    func setPinned(_ pinned: Bool, for digest: SessionDigest) {
        setPinned(pinned, for: digest.key, aliases: digest.aliasKeys)
    }

    func setDone(_ done: Bool, for digest: SessionDigest) {
        setDone(done, for: digest.key, aliases: digest.aliasKeys)
    }

    private static let joiner = " · "

    private static func line(_ text: String, limit: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return String(line.prefix(limit)).trimmingCharacters(in: .whitespaces)
    }

    /// Writes the merged note under the session's own key; the notes it was
    /// merged from go, nothing of them lost.
    private func update(_ key: String, aliases: [String], _ change: (inout SessionNotebook.SessionNote) -> Void) {
        guard readForChange() else { return }
        // A card that goes writes what was typed in it: its note may have
        // moved on already.
        let key = continuedBy[key] ?? key
        var note = note(for: key, aliases: aliases)
        change(&note)
        var next = notebook
        for alias in aliases { next.sessions[alias] = nil }
        next.sessions[key] = note.isEmpty ? nil : note
        guard next != notebook else { return }
        notebook = next
        save()
    }

    /// Moves notes to where their session or project is now, before `digests`
    /// are shown:
    ///   * from an earlier log to the session that continued it. A log names
    ///     only the one before it: once that one is gone, nothing leads to
    ///     its note any more;
    ///   * from a project known only by its name to its folder, when a
    ///     worktree is filed under that folder.
    func adopt(_ digests: [SessionDigest]) {
        continuedBy = Dictionary(
            digests.flatMap { digest in digest.aliasKeys.map { ($0, digest.key) } }, uniquingKeysWith: { first, _ in first })
        for digest in digests where digest.aliasKeys.contains(where: { notebook.sessions[$0] != nil }) {
            update(digest.key, aliases: digest.aliasKeys) { _ in }
        }
        guard notebook.projects.keys.contains(where: { $0.hasPrefix(SessionWorkbench.namePrefix) }) else { return }
        for (name, folder) in SessionWorkbench.foldersOfWorktrees(digests) {
            let named = SessionWorkbench.namePrefix + name
            guard notebook.projects[named] != nil, readForChange(), let text = notebook.projects[named] else { continue }
            var next = notebook
            next.projects[named] = nil
            next.projects[folder] = [notebook.projects[folder], text].compactMap { $0 }.joined(separator: "\n")
            notebook = next
            save()
        }
    }

    // MARK: - Projects

    func projectNote(for key: String) -> String {
        notebook.projects[key] ?? ""
    }

    /// Where the note of a project known only by its name is: under the name,
    /// or under the only folder of that name with a note, whose own sessions
    /// have left the page.
    func projectNoteKey(forName name: String) -> String {
        let id = SessionWorkbench.namePrefix + name
        guard notebook.projects[id] == nil else { return id }
        let folders = notebook.projects.keys.filter { $0.hasPrefix("/") && SessionWorkbench.lastComponent($0) == name }
        return folders.count == 1 ? folders[0] : id
    }

    /// At most `projectNoteLimit` characters.
    public func setProjectNote(_ text: String, for key: String) {
        guard readForChange() else { return }
        let text = String(text.prefix(SessionNotebook.projectNoteLimit))
        var next = notebook
        next.projects[key] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        guard next != notebook else { return }
        notebook = next
        save()
    }

    // MARK: - All

    /// Reads the file again when it could not be read or kept aside at
    /// launch: the notes page calls it when it opens. Nothing is unsaved
    /// then, since nothing was written.
    public func retryIfReadOnly() {
        guard isReadOnly else { return }
        load()
    }

    /// "Delete all notes": the file, copies kept aside and what a cut-short
    /// write left. false: something could not be removed; what is left is
    /// read again.
    @discardableResult
    public func deleteAll() -> Bool {
        let fm = FileManager.default
        var removed = true
        for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where Self.isOurs(name) {
            do { try fm.removeItem(at: directory.appendingPathComponent(name)) } catch { removed = false }
        }
        if lastSaveFailed { lastSaveFailed = false }
        load()
        if notebook == SessionNotebook() { deletions += 1 }
        return removed
    }

    // MARK: - File

    private static let asidePrefix = "notebook-v1.unreadable-"
    /// `write`'s temporary files, for the notebook and for copies kept aside.
    private static let temporaryPrefix = ".notebook-v1."
    /// A temporary file younger than this may be another process's write
    /// still under way (an app relaunched by an update): it stays.
    static let temporaryAge: TimeInterval = 60

    private static func isOurs(_ name: String) -> Bool {
        name == fileName || name.hasPrefix(asidePrefix) || name.hasPrefix(temporaryPrefix)
    }

    private struct Header: Decodable { var version: Int }

    /// Publishes only what changed: the notes page would see the read-only
    /// banner go and come back on every retry.
    private func load() {
        let (found, readOnly) = read()
        if notebook != found { notebook = found }
        if isReadOnly != readOnly { isReadOnly = readOnly }
    }

    /// Reads the file again before a change, unless the last change is only in
    /// memory. false: nothing may be written.
    private func readForChange() -> Bool {
        guard !isReadOnly else { return false }
        if !lastSaveFailed { load() }
        return !isReadOnly
    }

    /// What the file holds, and whether it may not be written over.
    private func read() -> (SessionNotebook, readOnly: Bool) {
        let fm = FileManager.default
        // Left by a write that was cut short: the file itself is whole.
        for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(Self.temporaryPrefix) {
            let url = directory.appendingPathComponent(name)
            let written = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date ?? .distantPast
            // Either way: a clock set back leaves a time ahead.
            guard abs(Date().timeIntervalSince(written)) > Self.temporaryAge else { continue }
            try? fm.removeItem(at: url)
        }
        guard fm.fileExists(atPath: fileURL.path) else { return (SessionNotebook(), false) }
        // There, but not readable now: never written over.
        guard let data = try? Data(contentsOf: fileURL) else { return (SessionNotebook(), true) }
        guard let header = try? JSONDecoder().decode(Header.self, from: data) else {
            return (SessionNotebook(), !setAside(data))
        }
        if header.version > SessionNotebook.currentVersion { return (SessionNotebook(), true) }
        // A later format will copy the file aside before writing over an
        // older version; there is only one so far.
        guard let decoded = try? JSONDecoder().decode(SessionNotebook.self, from: data) else {
            return (SessionNotebook(), !setAside(data))
        }
        return (decoded, false)
    }

    /// A file that cannot be read is kept beside the new one, not lost: once
    /// for the same content. false: it could not be kept, so nothing may be
    /// written.
    private func setAside(_ data: Data) -> Bool {
        let hash = SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
        let url = directory.appendingPathComponent("\(Self.asidePrefix)\(hash).json")
        return FileManager.default.fileExists(atPath: url.path) || Self.write(data, to: url)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(notebook) else {
            lastSaveFailed = true
            return
        }
        lastSaveFailed = !Self.write(data, to: fileURL)
    }

    private static func write(_ data: Data, to url: URL) -> Bool {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        guard (try? fm.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil
        else { return false }
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? fm.removeItem(at: temporary)
            return false
        }
        guard rename(temporary.path, url.path) == 0 else {
            try? fm.removeItem(at: temporary)
            return false
        }
        return true
    }
}
#endif

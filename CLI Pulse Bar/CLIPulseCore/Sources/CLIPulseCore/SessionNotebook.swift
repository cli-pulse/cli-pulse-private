#if os(macOS)
import Combine
import Foundation

/// The user's own notes in the session notebook (1.66 D): one "next step"
/// line per session, a note per project, and pinned and done marks.
///
/// Kept on this Mac only, in Application Support: never synced or uploaded.
/// Kept on sign-out (they belong to the Mac, not the account); "Delete all
/// notes" in Settings removes them.
public struct SessionNotebook: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    /// In characters.
    public static let nextStepLimit = 200
    public static let projectNoteLimit = 5000

    public struct SessionNote: Codable, Equatable, Sendable {
        public var nextStep = ""
        public var pinned = false
        public var done = false

        public init(nextStep: String = "", pinned: Bool = false, done: Bool = false) {
            self.nextStep = nextStep
            self.pinned = pinned
            self.done = done
        }

        public var isEmpty: Bool { nextStep.isEmpty && !pinned && !done }
    }

    public var version = currentVersion
    /// By session key (`SessionDigest.key`).
    public var sessions: [String: SessionNote] = [:]
    /// By project key.
    public var projects: [String: String] = [:]

    public init() {}
}

/// Reads and writes the notebook file, `notebook-v1.json`: written whole to a
/// 0600 temporary file, flushed, then renamed over the old one, so a process
/// killed mid-write leaves the old file whole.
@MainActor
public final class SessionNotebookStore: ObservableObject {
    public static let fileName = "notebook-v1.json"

    @Published public private(set) var notebook = SessionNotebook()
    /// A newer app wrote the file: it is shown but never written over.
    public private(set) var isReadOnly = false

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

    /// The note of a session; one kept under a key it continued from
    /// (`SessionDigest.aliasKeys`) when it has none of its own.
    public func note(for key: String, aliases: [String] = []) -> SessionNotebook.SessionNote {
        if let note = notebook.sessions[key] { return note }
        for alias in aliases {
            if let note = notebook.sessions[alias] { return note }
        }
        return SessionNotebook.SessionNote()
    }

    public func note(for digest: SessionDigest) -> SessionNotebook.SessionNote {
        note(for: digest.key, aliases: digest.aliasKeys)
    }

    /// One line, at most `nextStepLimit` characters.
    public func setNextStep(_ text: String, for key: String, aliases: [String] = []) {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        update(key, aliases: aliases) { $0.nextStep = String(line.prefix(SessionNotebook.nextStepLimit)) }
    }

    public func setPinned(_ pinned: Bool, for key: String, aliases: [String] = []) {
        update(key, aliases: aliases) { $0.pinned = pinned }
    }

    public func setDone(_ done: Bool, for key: String, aliases: [String] = []) {
        update(key, aliases: aliases) { $0.done = done }
    }

    /// Writes under the session's own key; a note kept under one it
    /// continued from moves with it.
    private func update(_ key: String, aliases: [String], _ change: (inout SessionNotebook.SessionNote) -> Void) {
        guard !isReadOnly else { return }
        var note = note(for: key, aliases: aliases)
        change(&note)
        var next = notebook
        for alias in aliases { next.sessions[alias] = nil }
        next.sessions[key] = note.isEmpty ? nil : note
        guard next != notebook else { return }
        notebook = next
        save()
    }

    // MARK: - Projects

    public func projectNote(for key: String) -> String {
        notebook.projects[key] ?? ""
    }

    /// At most `projectNoteLimit` characters.
    public func setProjectNote(_ text: String, for key: String) {
        guard !isReadOnly else { return }
        let text = String(text.prefix(SessionNotebook.projectNoteLimit))
        var next = notebook
        next.projects[key] = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        guard next != notebook else { return }
        notebook = next
        save()
    }

    // MARK: - All

    /// "Delete all notes": the file too.
    public func deleteAll() {
        notebook = SessionNotebook()
        isReadOnly = false
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - File

    private struct Header: Decodable { var version: Int }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        guard let header = try? JSONDecoder().decode(Header.self, from: data) else {
            setAside(data)
            return
        }
        if header.version > SessionNotebook.currentVersion {
            isReadOnly = true
            return
        }
        // A later format will copy the file aside before writing over an
        // older version; there is only one so far.
        guard let decoded = try? JSONDecoder().decode(SessionNotebook.self, from: data) else {
            setAside(data)
            return
        }
        notebook = decoded
    }

    /// A file that cannot be read is kept beside the new one, not lost.
    private func setAside(_ data: Data) {
        Self.write(data, to: directory.appendingPathComponent("notebook-v1.unreadable-\(Int(Date().timeIntervalSince1970)).json"))
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(notebook) else { return }
        Self.write(data, to: fileURL)
    }

    private static func write(_ data: Data, to url: URL) {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        guard (try? fm.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else { return }
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { return }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? fm.removeItem(at: temporary)
            return
        }
        if rename(temporary.path, url.path) != 0 {
            try? fm.removeItem(at: temporary)
        }
    }
}
#endif

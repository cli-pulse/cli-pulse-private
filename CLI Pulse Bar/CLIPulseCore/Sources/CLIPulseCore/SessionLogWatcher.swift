#if os(macOS)
import CoreServices
import Foundation

/// Watches the session logs' folders with FSEvents (1.66) and reports which
/// logs changed: Claude and Codex transcripts (`.jsonl`, `.jsonl.zst`) and
/// Claude's live records (`sessions/<pid>.json`). Works in the App Sandbox on
/// granted folders (probe P1, 12-08).
final class SessionLogWatcher: @unchecked Sendable {
    enum Change: Equatable, Sendable {
        /// Logs or live records that changed, as FSEvents names them (links
        /// resolved).
        case paths(Set<String>)
        /// Events were lost, or a watched folder was moved: every folder must
        /// be listed again.
        case rescan
    }

    /// What the stream's callback reaches; the stream keeps it alive.
    private final class Receiver {
        let onChange: @Sendable (Change) -> Void
        init(_ onChange: @escaping @Sendable (Change) -> Void) { self.onChange = onChange }
    }

    private let queue = DispatchQueue(label: "CLIPulse.SessionLogWatcher", qos: .utility)
    private let queueKey = DispatchSpecificKey<Void>()
    private let receiver: Receiver
    /// Touched only on `queue`.
    private var stream: FSEventStreamRef?

    /// `onChange` runs on the watcher's own queue: hand the work on.
    init(onChange: @escaping @Sendable (Change) -> Void) {
        receiver = Receiver(onChange)
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit { stop() }

    /// Watches those of `folders` that exist, until `stop()`. false: none
    /// exists, or the stream did not start; the caller scans on a timer instead.
    func start(folders: [URL], latency: TimeInterval = 0.5) -> Bool {
        let paths = Self.existing(folders).map(\.path)
        guard !paths.isEmpty else { return false }
        return onQueue {
            stopStream()
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(receiver).toOpaque(),
                retain: { info in
                    guard let info else { return nil }
                    _ = Unmanaged<Receiver>.fromOpaque(info).retain()
                    return UnsafeRawPointer(info)
                },
                release: { info in
                    guard let info else { return }
                    Unmanaged<Receiver>.fromOpaque(info).release()
                },
                copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
                guard let info else { return }
                let receiver = Unmanaged<Receiver>.fromOpaque(info).takeUnretainedValue()
                let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
                let flags = (0..<count).map { eventFlags[$0] }
                if let change = SessionLogWatcher.change(paths: paths, flags: flags) { receiver.onChange(change) }
            }
            let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
            guard let created = FSEventStreamCreate(
                kCFAllocatorDefault, callback, &context, paths as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags)
            else { return false }
            FSEventStreamSetDispatchQueue(created, queue)
            guard FSEventStreamStart(created) else {
                FSEventStreamInvalidate(created)
                FSEventStreamRelease(created)
                return false
            }
            stream = created
            return true
        }
    }

    /// Stops watching. No callback runs after it returns; it may also be
    /// called from `onChange`.
    func stop() {
        onQueue { stopStream() }
    }

    private func stopStream() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func onQueue<T>(_ work: () -> T) -> T {
        DispatchQueue.getSpecific(key: queueKey) != nil ? work() : queue.sync(execute: work)
    }

    /// Those of `folders` that exist as folders.
    static func existing(_ folders: [URL]) -> [URL] {
        folders.filter { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }

    /// What one batch of events means for the index.
    static func change(paths: [String], flags: [FSEventStreamEventFlags]) -> Change? {
        let lost = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
        var changed: Set<String> = []
        for (path, flag) in zip(paths, flags) {
            if flag & lost != 0 { return .rescan }
            if isLog(path) { changed.insert(path) }
        }
        return changed.isEmpty ? nil : .paths(changed)
    }

    /// A transcript, or a live record in a `sessions` folder.
    static func isLog(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") { return true }
        return name.hasSuffix(".json") && url.deletingLastPathComponent().lastPathComponent == "sessions"
    }
}
#endif

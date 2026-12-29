#if os(macOS)
import XCTest

/// Which thread sets AppKit up is settled once per process, and in this one it
/// is settled before a test runs. So each case is a process of its own: a small
/// program compiled from the app's own `MainRunLoopModes.swift`.
final class MainRunLoopModesTests: XCTestCase {
    private static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/CLIPulseCore")

    /// Prints whether the main run loop serves its common items (the main queue
    /// among them) in the two modes AppKit waits for the user in.
    private static let program = """
    import AppKit
    func reachAppKitInTheBackground() {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { _ = NSApplication.version(); done.signal() }
        done.wait()
    }
    func isCommon(_ mode: RunLoop.Mode) -> Bool {
        let timer = CFRunLoopTimerCreateWithHandler(nil, .greatestFiniteMagnitude, 0, 0, 0) { _ in }
        CFRunLoopAddTimer(CFRunLoopGetMain(), timer, .commonModes)
        return CFRunLoopContainsTimer(CFRunLoopGetMain(), timer, CFRunLoopMode(mode.rawValue as CFString))
    }
    for step in CommandLine.arguments.dropFirst() {
        if step == "background" { reachAppKitInTheBackground() } else { MainRunLoopModes.register() }
    }
    print(isCommon(.eventTracking), isCommon(.modalPanel), isCommon(.default))
    """

    private static var folder: URL?
    private static var built: Result<URL, Error>?

    override class func tearDown() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
        built = nil
        super.tearDown()
    }

    private static func run(_ tool: URL, _ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = tool
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: tool.lastPathComponent, code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: text])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func answer(_ steps: String...) throws -> String {
        if Self.built == nil {
            Self.built = Result {
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("MainRunLoopModesTests-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                Self.folder = folder
                let main = folder.appendingPathComponent("main.swift")
                try Self.program.write(to: main, atomically: true, encoding: .utf8)
                let tool = folder.appendingPathComponent("modes")
                _ = try Self.run(URL(fileURLWithPath: "/usr/bin/xcrun"), [
                    "swiftc", "-module-cache-path", folder.appendingPathComponent("cache").path, "-o", tool.path,
                    main.path, Self.sources.appendingPathComponent("MainRunLoopModes.swift").path,
                ])
                return tool
            }
        }
        return try Self.run(XCTUnwrap(Self.built).get(), steps)
    }

    /// The defect itself. If this one fails, macOS no longer does it and
    /// `MainRunLoopModes` may have nothing left to do.
    func testAppKitReachedFirstInTheBackgroundLeavesTheMainRunLoopWithoutItsModes() throws {
        XCTAssertEqual(try answer("background"), "false false true")
    }

    func testRegisteredFirstTheMainRunLoopKeepsThem() throws {
        XCTAssertEqual(try answer("register", "background"), "true true true")
    }

    func testRegisteredTooLateTheyAreStillAdded() throws {
        XCTAssertEqual(try answer("background", "register"), "true true true")
    }

    /// The app: the modes are registered in the call that starts Sentry, on the
    /// caller's thread, before the queue that reaches AppKit gets anything.
    func testSentryStartsOnlyAfterTheModesAreRegistered() throws {
        let source = try String(contentsOf: Self.sources.appendingPathComponent("SentryLogger.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "\n    public static func start(platform: SentryPlatform) {\n"))
        let end = try XCTUnwrap(source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex))
        let code = source[start.upperBound..<end.lowerBound].split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.hasPrefix("//") }
        XCTAssertEqual(code, [
            "#if os(macOS)",
            "MainRunLoopModes.register()",
            "#endif",
            "DispatchQueue.global(qos: .utility).async {",
            "_startSync(platform: platform)",
            "}",
        ])
        XCTAssertEqual(source.components(separatedBy: "_startSync(").count, 3, "declared and called once")
        XCTAssertEqual(source.components(separatedBy: "SentrySDK.start {").count, 2, "started in one place")
    }
}
#endif

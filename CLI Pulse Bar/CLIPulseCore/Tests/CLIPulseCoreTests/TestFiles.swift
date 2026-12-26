import Foundation

/// Where tests put what they write, so that a run leaves nothing on the Mac.
enum TestFiles {
    /// This run's own folder. Removed when the test process ends; after a killed
    /// run the system clears it with the rest of the temporary folder.
    static let folder: String = {
        let path = NSTemporaryDirectory() + "clipulse-tests-" + UUID().uuidString
        try! FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        atexit { try? FileManager.default.removeItem(atPath: TestFiles.folder) }
        return path
    }()

    /// A new suite name for `UserDefaults(suiteName:)`. It is a path, so the
    /// suite's file lies in `folder`. A plain name makes a file in
    /// `~/Library/Preferences` that `removePersistentDomain` empties and leaves.
    static func suite(_ label: String) -> String {
        folder + "/" + label + "." + UUID().uuidString
    }
}

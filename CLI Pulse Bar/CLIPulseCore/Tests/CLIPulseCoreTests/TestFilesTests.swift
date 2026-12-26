import XCTest

final class TestFilesTests: XCTestCase {
    func testASuitesFileLiesInTheRunsOwnFolder() throws {
        let name = TestFiles.suite("TestFilesTests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.set("kept", forKey: "value")
        XCTAssertEqual(UserDefaults(suiteName: name)?.string(forKey: "value"), "kept")

        let file = name + ".plist"
        let deadline = Date().addingTimeInterval(15)
        while !FileManager.default.fileExists(atPath: file), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file), "the suite's file is not where its name says")

        let inPreferences = NSHomeDirectory() + "/Library/Preferences/" + (file as NSString).lastPathComponent
        XCTAssertFalse(FileManager.default.fileExists(atPath: inPreferences))

        defaults.removePersistentDomain(forName: name)
        XCTAssertNil(UserDefaults(suiteName: name)?.string(forKey: "value"))
    }

    func testTwoSuitesWithOneLabelAreTwo() {
        XCTAssertNotEqual(TestFiles.suite("same"), TestFiles.suite("same"))
    }
}

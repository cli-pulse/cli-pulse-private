import XCTest
@testable import CLIPulseCore

/// 1.68: a Mac whose app and Companion CLI both upload has two devices in the
/// account and two rows for each process. `APIClient.sessions()`, the one
/// entrance of every app, leaves the Companion's out.
final class CompanionDoublesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func tearDown() {
        SessionRowsStubProtocol.body = Data()
        super.tearDown()
    }

    private func row(
        _ device: String, _ id: String, provider: String = "Claude", started: TimeInterval = 7_200, seen: TimeInterval = 30
    ) -> (device: String, record: SessionRecord) {
        (device, SessionRecord(
            id: id, name: "claude", provider: provider, project: "shop",
            device_name: device == "app" ? "Tester's MacBook" : "CLI Pulse Helper",
            started_at: sharedISO8601Formatter.string(from: now.addingTimeInterval(-started)),
            last_active_at: sharedISO8601Formatter.string(from: now.addingTimeInterval(-seen)), status: "Running",
            total_usage: 500, estimated_cost: 0, cost_status: "Estimated", requests: 1, error_count: 0))
    }

    private func ids(_ rows: [(device: String, record: SessionRecord)]) -> [String] {
        APIClient.withoutCompanionDoubles(rows, now: now).map(\.id)
    }

    func test_oneProcessFromBothProgramsHidesTheCompanionsRows() {
        XCTAssertEqual(ids([row("app", "local-812-1799992800"), row("companion", "proc-812", started: 7_202),
                            row("companion", "proc-900", provider: "Codex")]), ["local-812-1799992800"])
    }

    func test_anotherProcessWithThePidIsNoProof() {
        let own = row("app", "local-812-1799992800")
        XCTAssertEqual(ids([own, row("companion", "proc-812", started: 3_600)]).count, 2, "started an hour later")
        XCTAssertEqual(ids([own, row("companion", "proc-812", provider: "Codex")]).count, 2)
        XCTAssertEqual(ids([own, row("companion", "proc-813")]).count, 2)
        XCTAssertEqual(ids([own, row("app", "proc-812")]).count, 2, "one device is not two programs")
        XCTAssertEqual(ids([row("", "local-812-1799992800"), row("companion", "proc-812")]).count, 2, "a row of no known device")
    }

    /// A Mac still on 1.67 uploads only its newest processes, as `local-<pid>`.
    /// Its Companion's row was the only one of a session open for hours, and
    /// went with the double.
    func test_aMacStillOn167KeepsItsCompanionsRows() {
        let companion = [row("companion", "proc-9001", started: 600), row("companion", "proc-812", provider: "Codex")]
        XCTAssertEqual(ids([row("app", "local-9001", started: 600)] + companion), ["local-9001", "proc-9001", "proc-812"])
        XCTAssertEqual(ids([row("app", "local-9001-1799999400", started: 600)] + companion), ["local-9001-1799999400"],
                       "control: from 1.68 the app lists every session")
    }

    /// Every Companion paired without a name is "CLI Pulse Helper".
    func test_anotherMacsCompanionKeepsItsRows() {
        XCTAssertEqual(ids([row("app", "local-812-1799992800"), row("companion", "proc-812"), row("other", "proc-77")]),
                       ["local-812-1799992800", "proc-77"])
    }

    /// Background sync is off and the Companion goes on: the app's last row is
    /// in the account for days, and says nothing about now.
    func test_aRowNobodyWritesAnyMoreHidesNothing() {
        XCTAssertEqual(ids([row("app", "local-812-1799992800", seen: 360), row("companion", "proc-812")]).count, 2)
        XCTAssertEqual(ids([row("app", "local-812-1799992800", seen: 300), row("companion", "proc-812")]).count, 1, "control")
    }

    func test_theProcessOfAScanRow() {
        XCTAssertEqual(row("app", "local-812-1799992800").record.scanProcess?.pid, 812)
        XCTAssertEqual(row("app", "local-812-1799992800").record.scanProcess?.byCompanion, false)
        XCTAssertEqual(row("app", "local-812").record.scanProcess?.pid, 812, "written until 1.67")
        XCTAssertEqual(row("app", "proc-812").record.scanProcess?.pid, 812)
        XCTAssertEqual(row("app", "proc-812").record.scanProcess?.byCompanion, true)
        XCTAssertNil(row("app", "jsonl-claude-812").record.scanProcess)
        XCTAssertNil(row("app", "local-x").record.scanProcess)
    }

    /// `sessions()` takes the device from the row's `device_id`.
    func test_theAccountsRowsComeWithoutTheDoubles() async throws {
        func json(_ id: String, _ device: String) -> [String: Any] {
            ["id": id, "name": "claude", "provider": "Claude", "project": "shop", "device_id": device,
             "devices": ["name": "CLI Pulse Helper"], "status": "Running",
             "started_at": sharedISO8601Formatter.string(from: Date().addingTimeInterval(-7_200)),
             "last_active_at": sharedISO8601Formatter.string(from: Date().addingTimeInterval(-30))]
        }
        SessionRowsStubProtocol.body = try JSONSerialization.data(withJSONObject: [
            json("local-812-1", "app"), json("proc-812", "companion"), json("proc-77", "other")])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SessionRowsStubProtocol.self]
        let api = APIClient(supabaseURL: "https://sessions.test", supabaseAnonKey: "anon", session: URLSession(configuration: config))
        _ = await api.beginExternalAuthorizationTransition(generation: 1)
        _ = await api.installExternalAuthenticatedSession(
            accessToken: "token-a", refreshToken: "refresh-a", userID: "user-a", transitionGeneration: 1)
        let rows = try await api.sessions()
        XCTAssertEqual(rows.map(\.id), ["local-812-1", "proc-77"])
    }
}

private final class SessionRowsStubProtocol: URLProtocol {
    nonisolated(unsafe) static var body = Data()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

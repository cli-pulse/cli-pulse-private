#if os(macOS)
import Foundation

/// Pulse Bridge v1's five requests, to 127.0.0.1 and nowhere else
/// (`CredentialedURLSession.loopback`). No request names an `Origin`: the HUD
/// turns those away, because only browsers send one.
struct AntigravityHUDClient: Sendable {
    typealias Load = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    enum Failure: Error, Equatable {
        /// Nobody answered.
        case unreachable
        /// 401: the HUD does not know the token (any more).
        case unauthorized
        /// Anything else that is not the protocol's answer.
        case unexpected
    }

    static let ports = [3789, 3790, 3791]

    var load: Load = { try await CredentialedURLSession.loopback.data(for: $0) }

    /// The port of the HUD running on this Mac; nil when none is, or only one
    /// without Pulse Bridge v1.
    func findPort(tryingFirst known: Int?) async -> Int? {
        let ports = (known.map { [$0] } ?? []) + Self.ports.filter { $0 != known }
        for port in ports where await saysHello(port) { return port }
        return nil
    }

    private func saysHello(_ port: Int) async -> Bool {
        guard let (data, status) = try? await send("GET", "/api/bridge/hello", port: port, timeout: 2),
              status == 200, let json = Self.object(data)
        else { return false }
        return json["product"] as? String == "antigravity-hud"
            && (json["bridgeVersion"] as? NSNumber)?.intValue == 1
    }

    func requestPairing(nonce: String, port: Int) async throws -> AntigravityHUDPairRequest {
        let body: [String: Any] = [
            "client": "cli-pulse",
            "clientName": "CLI Pulse",
            "nonce": nonce,
            "scopes": [AntigravityHUDCredential.readScope, AntigravityHUDCredential.writeScope],
        ]
        let (data, status) = try await send(
            "POST", "/api/bridge/pair", port: port, body: JSONSerialization.data(withJSONObject: body))
        // The ID goes into the next request's path, and the code on screen.
        guard (200...299).contains(status), let json = Self.object(data),
              let id = json["requestId"] as? String, Self.matches(id, "[A-Za-z0-9_-]{1,128}"),
              let code = json["code"] as? String, Self.matches(code, "[0-9]{4,8}")
        else { throw Failure.unexpected }
        return AntigravityHUDPairRequest(
            requestID: id, code: code, expiresAt: (json["expiresAt"] as? String).flatMap(sharedISO8601Parse))
    }

    func pairingAnswer(_ requestID: String, nonce: String, port: Int) async throws -> AntigravityHUDPairAnswer {
        let (data, status) = try await send(
            "GET", "/api/bridge/pair/\(requestID)", query: [URLQueryItem(name: "nonce", value: nonce)], port: port)
        // The HUD forgets a request a minute after it ran out, or when it quits.
        if status == 404 { return .expired }
        guard status == 200, let json = Self.object(data) else { throw Failure.unexpected }
        switch json["status"] as? String {
        case "pending": return .pending
        case "denied": return .denied
        case "expired": return .expired
        case "approved":
            // Handed out once: with no token it went to someone else. It goes
            // into a header, so it may hold nothing a header cannot.
            guard let token = json["token"] as? String, Self.matches(token, "[A-Za-z0-9._~+/=-]{8,512}")
            else { throw Failure.unexpected }
            return .approved(AntigravityHUDCredential(
                token: token, clientID: json["clientId"] as? String, scopes: json["scopes"] as? [String] ?? []))
        default: throw Failure.unexpected
        }
    }

    func push(_ quota: AntigravityHUDQuota, token: String, port: Int) async throws {
        _ = try await authorized("POST", "/api/bridge/quota", token: token, port: port, body: JSONEncoder().encode(quota))
    }

    /// The HUD goes through its sessions' logs to answer, which can take a
    /// while.
    func telemetry(token: String, port: Int) async throws -> Data {
        try await authorized("GET", "/api/bridge/telemetry", token: token, port: port, timeout: 10)
    }

    private func authorized(
        _ method: String, _ path: String, token: String, port: Int, body: Data? = nil, timeout: TimeInterval = 5
    ) async throws -> Data {
        let (data, status) = try await send(method, path, port: port, token: token, body: body, timeout: timeout)
        switch status {
        case 200...299: return data
        case 401: throw Failure.unauthorized
        default: throw Failure.unexpected
        }
    }

    private func send(
        _ method: String, _ path: String, query: [URLQueryItem]? = nil, port: Int, token: String? = nil,
        body: Data? = nil, timeout: TimeInterval = 5
    ) async throws -> (Data, Int) {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = port
        components.path = path
        components.queryItems = query
        guard let url = components.url else { throw Failure.unexpected }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        guard let (data, response) = try? await load(request) else { throw Failure.unreachable }
        guard let http = response as? HTTPURLResponse else { throw Failure.unexpected }
        return (data, http.statusCode)
    }

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
    }
}
#endif

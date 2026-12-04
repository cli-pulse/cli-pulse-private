import XCTest
@testable import CLIPulseCore

/// The lines under "sign in with this account" on the iPhone's setup card. A
/// wrong one costs the person a second, empty account on the Mac.
final class MacSignInGuideTests: XCTestCase {

    private typealias Way = MacSignInGuide.Way

    private static let relay = "abc123@privaterelay.appleid.com"
    private static let own = "someone@example.test"

    private func identity(_ provider: String, _ email: String?) -> UserIdentity {
        UserIdentity(id: "\(provider)-\(email ?? "")", provider: provider, email: email, createdAt: nil)
    }

    /// What, the linked methods, the account's address, the lines.
    private var table: [(String, [UserIdentity], String, [Way])] {
        [
            ("Apple with a hidden address",
             [identity("apple", Self.relay)], Self.relay, [Way(method: .apple, address: nil)]),
            ("Apple with a real address",
             [identity("apple", Self.own)], Self.own, [Way(method: .apple, address: nil)]),
            ("Google and GitHub, read in the other order",
             [identity("github", "git@example.test"), identity("google", "goo@example.test")], Self.own,
             [Way(method: .google, address: "goo@example.test"), Way(method: .github, address: "git@example.test")]),
            ("GitHub that gave no address",
             [identity("github", nil)], Self.own, [Way(method: .github, address: Self.own)]),
            ("GitHub that gave a blank one",
             [identity("github", " ")], Self.own, [Way(method: .github, address: Self.own)]),
            ("GitHub that gave none, on an account with a hidden address",
             [identity("github", nil)], Self.relay, [Way(method: .github, address: nil)]),
            ("an email code",
             [identity("email", Self.own)], Self.own, [Way(method: .email, address: Self.own)]),
            ("Apple, and an email code at the hidden address",
             [identity("email", Self.relay), identity("apple", Self.relay)], Self.relay,
             [Way(method: .apple, address: nil)]),
            ("every method",
             [identity("email", Self.own), identity("github", nil), identity("google", Self.own), identity("apple", Self.relay)],
             Self.own,
             [Way(method: .apple, address: nil), Way(method: .google, address: Self.own),
              Way(method: .github, address: Self.own), Way(method: .email, address: Self.own)]),
            ("two Google accounts",
             [identity("google", "one@example.test"), identity("google", "two@example.test")], Self.own,
             [Way(method: .google, address: "one@example.test")]),
            ("a method this version does not know, beside Google",
             [identity("azure", Self.own), identity("google", Self.own)], Self.own,
             [Way(method: .google, address: Self.own)]),
            ("no list, an ordinary address", [], Self.own, [Way(method: .email, address: Self.own)]),
            ("no list, a hidden address", [], Self.relay, [Way(method: .apple, address: nil)]),
            ("no list, a hidden address in capitals", [], Self.relay.uppercased(), [Way(method: .apple, address: nil)]),
            ("no list, no address", [], " ", []),
        ]
    }

    func testEachLinkedMethodHasItsLine() {
        for (what, identities, accountEmail, expected) in table {
            XCTAssertEqual(
                MacSignInGuide.ways(identities: identities, accountEmail: accountEmail, hidePersonalInfo: false),
                expected, what)
        }
    }

    /// Nobody has shown that a code sent to Apple's forwarding address arrives.
    func testAHiddenAddressIsNeverShown() {
        for (what, identities, accountEmail, _) in table {
            for way in MacSignInGuide.ways(identities: identities, accountEmail: accountEmail, hidePersonalInfo: false) {
                XCTAssertFalse(way.address?.lowercased().contains("privaterelay") ?? false, what)
            }
        }
    }

    /// "Hide personal information" takes the addresses and leaves the methods.
    func testHidingPersonalInformationKeepsTheMethods() {
        for (what, identities, accountEmail, expected) in table {
            XCTAssertEqual(
                MacSignInGuide.ways(identities: identities, accountEmail: accountEmail, hidePersonalInfo: true),
                expected.map { Way(method: $0.method, address: nil) }, what)
        }
    }

    /// The line about linking another method first is for an account that is
    /// known to have only Apple.
    func testOnlyAppleMeansNothingElse() {
        let apple = identity("apple", Self.relay)
        let cases: [(String, [UserIdentity], Bool)] = [
            ("only Apple", [apple], true),
            ("the list is not read, and the hidden address says Apple", [], false),
            ("Apple and Google", [apple, identity("google", Self.own)], false),
            ("only Google", [identity("google", Self.own)], false),
        ]
        for (what, identities, expected) in cases {
            let ways = MacSignInGuide.ways(identities: identities, accountEmail: Self.relay, hidePersonalInfo: false)
            XCTAssertFalse(ways.isEmpty, "control: \(what)")
            XCTAssertEqual(MacSignInGuide.onlyApple(ways, identities: identities), expected, what)
        }
    }
}

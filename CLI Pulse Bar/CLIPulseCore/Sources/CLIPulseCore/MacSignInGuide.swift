import Foundation

/// How to sign in to this account on the Mac: what the iPhone's setup card
/// lists under "sign in with this account".
///
/// One way per linked sign-in method, whichever the person used first: any of
/// them opens the same account. A different one, or another address, makes a
/// second, empty account without saying so.
public enum MacSignInGuide {
    /// The order they are listed in. Raw values are Supabase's provider names.
    public enum Method: String, CaseIterable, Sendable { case apple, google, github, email }

    public struct Way: Equatable, Sendable, Identifiable {
        public let method: Method
        /// The address to use; nil when there is none to show.
        public let address: String?

        public var id: Method { method }

        public init(method: Method, address: String?) {
            self.method = method
            self.address = address
        }
    }

    /// - Parameters:
    ///   - identities: the account's linked methods (`AppState.linkedIdentities`),
    ///     empty until they are read, or when they could not be.
    ///   - accountEmail: the account's own address. A code sent to it signs in
    ///     to the account, so it is the answer while there is no list.
    ///   - hidePersonalInfo: "Hide personal information": the methods stay,
    ///     no address is named.
    public static func ways(
        identities: [UserIdentity], accountEmail: String, hidePersonalInfo: Bool
    ) -> [Way] {
        func shown(_ address: String) -> String? {
            address.isEmpty || isPrivateRelay(address) || hidePersonalInfo ? nil : address
        }
        let account = accountEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let linked = Method.allCases.compactMap { method -> Way? in
            guard let identity = identities.first(where: { $0.provider == method.rawValue }) else { return nil }
            let own = identity.email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let address = own.isEmpty ? account : own
            switch method {
            case .apple:
                // The Mac's sheet uses its own Apple Account: an address does
                // not help, and a hidden one invites typing it as an email.
                return Way(method: .apple, address: nil)
            case .google, .github:
                return Way(method: method, address: shown(address))
            case .email:
                return address.isEmpty || isPrivateRelay(address) ? nil : Way(method: .email, address: shown(address))
            }
        }
        guard linked.isEmpty else { return linked }
        if account.isEmpty { return [] }
        return isPrivateRelay(account)
            ? [Way(method: .apple, address: nil)]
            : [Way(method: .email, address: shown(account))]
    }

    /// Apple is the only way in, so a Mac with another Apple Account has none.
    /// Only from a list that was read: without one, the Apple line is a guess
    /// from the hidden address, and Google may well be linked already.
    public static func onlyApple(_ ways: [Way], identities: [UserIdentity]) -> Bool {
        !identities.isEmpty && ways.map(\.method) == [.apple]
    }

    /// Apple's forwarding address. Never shown, and never offered for a code:
    /// that a code arrives there has not been shown.
    static func isPrivateRelay(_ address: String) -> Bool {
        address.lowercased().hasSuffix("@privaterelay.appleid.com")
    }
}

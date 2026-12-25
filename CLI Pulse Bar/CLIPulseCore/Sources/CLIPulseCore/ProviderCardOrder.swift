import Foundation

/// 1.67: where a provider's card goes, said by the card it lands next to. By
/// kind and not by index: the cards on screen leave out the kinds that are off,
/// have no usage or do not match the search, and a refresh can change them
/// during a drag.
public enum ProviderCardPlace: Equatable, Sendable {
    case top
    case above(ProviderKind)
    case below(ProviderKind)

    /// "Move Up" and "Move Down" among `shown`, the kinds of the cards on
    /// screen in their order. nil: no card on that side.
    public static func up(_ kind: ProviderKind, in shown: [ProviderKind]) -> ProviderCardPlace? {
        guard let index = shown.firstIndex(of: kind), index > 0 else { return nil }
        return .above(shown[index - 1])
    }

    public static func down(_ kind: ProviderKind, in shown: [ProviderKind]) -> ProviderCardPlace? {
        guard let index = shown.firstIndex(of: kind), index + 1 < shown.count else { return nil }
        return .below(shown[index + 1])
    }

    /// The card let go at `slot`, a gap between the cards on screen (0: above the
    /// first, `shown.count`: under the last). nil: the card stays where it is.
    /// Asked of the cards on screen and not of the stored list: a kind without a
    /// card may lie between two of them, and the list would then change and be
    /// saved with nothing to see.
    public static func drop(_ kind: ProviderKind, at slot: Int, in shown: [ProviderKind]) -> ProviderCardPlace? {
        guard let index = shown.firstIndex(of: kind), (0...shown.count).contains(slot),
              slot != index, slot != index + 1 else { return nil }
        return slot < shown.count ? .above(shown[slot]) : .below(shown[slot - 1])
    }
}

extension AppState {
    /// 1.67: moves a provider's card, with all its accounts as one block. The
    /// accounts keep their order: the first one gives the provider's quota on
    /// the card, in the menu bar and in the synced row. Call it once, at the
    /// drop: it saves. false: the stored list is in that order already, or the
    /// provider or its target has no account any more; nothing is saved. Which
    /// cards are on screen it does not know: `ProviderCardPlace.drop`, `up` and
    /// `down` are nil when none of them would move.
    @discardableResult
    public func moveProviderCard(_ kind: ProviderKind, to place: ProviderCardPlace) -> Bool {
        guard let moved = Self.providerConfigs(providerConfigs, moving: kind, to: place) else { return false }
        providerConfigs = moved
        saveProviderConfigMetadata()
        buildProviderDetails()
        return true
    }

    /// The list after the move, renumbered; nil when nothing changes.
    nonisolated static func providerConfigs(
        _ configs: [ProviderConfig], moving kind: ProviderKind, to place: ProviderCardPlace
    ) -> [ProviderConfig]? {
        // The cards' own order (`computedProviderDetails`), not the array's.
        let ordered = configs.sorted {
            if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
            return $0.accountID.uuidString < $1.accountID.uuidString
        }
        let block = ordered.filter { $0.kind == kind }
        var result = ordered.filter { $0.kind != kind }
        guard !block.isEmpty else { return nil }

        let index: Int
        switch place {
        case .top:
            index = 0
        case .above(let target):
            guard let first = result.firstIndex(where: { $0.kind == target }) else { return nil }
            index = first
        case .below(let target):
            guard let first = result.firstIndex(where: { $0.kind == target }) else { return nil }
            // A card stands where its first account is, so: before the next
            // card's first account. After the target's last account would be
            // below other cards when its accounts are spread over the list.
            let above = Set(result[...first].map(\.kind))
            index = result[first...].firstIndex { !above.contains($0.kind) } ?? result.endIndex
        }
        result.insert(contentsOf: block, at: index)
        guard result.map(\.accountID) != ordered.map(\.accountID) else { return nil }
        for index in result.indices { result[index].sortOrder = index }
        return result
    }
}

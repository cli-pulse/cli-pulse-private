#if os(macOS)
import XCTest
@testable import CLIPulseCore

/// Where a dragged provider card lands, and how fast the list scrolls for it.
final class ProviderCardDragTests: XCTestCase {
    // Heights 450, 120, 300, spacing 10: middles at 325, 620, 840.
    private let cards = [
        ProviderCardFrame(kind: .claude, minY: 100, maxY: 550),
        ProviderCardFrame(kind: .codex, minY: 560, maxY: 680),
        ProviderCardFrame(kind: .cursor, minY: 690, maxY: 990),
    ]

    func testTheGapChangesAtTheMiddleOfACardWhateverItsHeight() {
        let gaps = [-50, 324, 326, 619, 621, 839, 841, 5_000].map { ProviderCardDropRule.gap(at: $0, in: cards) }
        XCTAssertEqual(gaps, [0, 0, 1, 1, 2, 2, 3, 3])
        XCTAssertEqual(ProviderCardDropRule.gap(at: 10, in: []), 0)
    }

    /// What a held card would do, from the pointer to the name of its neighbour.
    @MainActor
    func testACardIsNamedByTheOneItLandsNextTo() {
        func place(_ kind: ProviderKind, _ y: CGFloat) -> ProviderCardPlace? {
            let drag = ProviderCardDrag()
            drag.cards = cards
            drag.drag(kind, from: .zero, to: CGPoint(x: 0, y: y))
            return drag.place
        }
        XCTAssertEqual(place(.cursor, 0), .above(.claude))
        XCTAssertEqual(place(.cursor, 400), .above(.codex))
        XCTAssertEqual(place(.claude, 700), .above(.cursor))
        XCTAssertEqual(place(.claude, 2_000), .below(.cursor))
        // Both gaps beside it are where it already is.
        for y: CGFloat in [330, 560, 620, 830] { XCTAssertNil(place(.codex, y), "\(y)") }
        XCTAssertNil(place(.gemini, 400), "not on the page")
    }

    /// Without the page's list view there is no popover to drop into.
    @MainActor
    func testADropWithoutTheListMovesNothingAndLetsGo() {
        let drag = ProviderCardDrag()
        drag.cards = cards
        drag.drag(.cursor, from: .zero, to: .zero)
        XCTAssertNotNil(drag.held)
        drag.drop()
        XCTAssertNil(drag.held)
    }

    func testTheLineIsInTheMiddleOfTheGap() {
        func line(_ place: ProviderCardPlace, visible: ClosedRange<CGFloat> = 0...2_000) -> CGFloat? {
            ProviderCardDropRule.lineY(for: place, in: cards, spacing: 10, visible: visible)
        }
        XCTAssertEqual(line(.above(.claude)), 95)
        XCTAssertEqual(line(.top), 95)
        XCTAssertEqual(line(.below(.claude)), 555)
        XCTAssertEqual(line(.above(.codex)), 555)
        XCTAssertEqual(line(.below(.cursor)), 995)
        XCTAssertNil(line(.below(.kiro)))
        // Out of sight, it is at the edge it lies behind.
        XCTAssertEqual(line(.below(.claude), visible: 0...500), 498)
        XCTAssertEqual(line(.above(.claude), visible: 200...700), 202)
    }

    func testTheListScrollsOnlyNearItsEdgesAndFasterTowardsThem() {
        func step(_ place: CGFloat, from start: CGFloat = 250) -> CGFloat {
            ProviderCardDropRule.scrollStep(at: place, from: start, height: 500)
        }
        XCTAssertEqual([36, 250, 464].map { step($0) }, [0, 0, 0])
        XCTAssertEqual([18, 0, -100].map { step($0) }, [-6, -12, -12])
        XCTAssertEqual([482, 500, 700].map { step($0) }, [6, 12, 12])
        // Taken near an edge and pulled away from it: still, until it is
        // pulled back past where it was taken.
        XCTAssertEqual([step(18, from: 10), step(6, from: 10)], [0, -10])
        XCTAssertEqual([step(482, from: 490), step(494, from: 490)], [0, 10])
    }

    /// Source-level, because the page is out of this package's reach.
    func testTheProvidersPageUsesIt() throws {
        let page = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("../CLI Pulse Bar/ProvidersTab.swift"), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for call in ["@State private var cardDrag = ProviderCardDrag()",
                     "VStack(alignment: .leading, spacing: 10) { // Header",
                     "drag: cardDrag ) .providerCardDragItem(detail.config.kind, drag: cardDrag)",
                     ".padding(12) // 10: the stack's spacing. .providerCardDragList(cardDrag, spacing: 10)",
                     "_ = state.moveProviderCard(kind, to: place)",
                     "if let drag, !movableKinds.isEmpty { ProviderCardDragHandle(kind: config.kind, drag: drag) }",
                     "moveItem(L10n.providerCard.moveUp, to: .up(config.kind, in: movableKinds))",
                     "moveItem(L10n.providerCard.moveDown, to: .down(config.kind, in: movableKinds))",
                     "movableKinds.first == config.kind ? nil : .top"] {
            XCTAssertTrue(page.contains(call), call)
        }
    }
}
#endif

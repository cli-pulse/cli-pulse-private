#if os(macOS)
import AppKit
import SwiftUI

// 1.67: the Mac's Providers page puts its cards in the order they are dragged
// into. No system drag session: a `DragGesture` on a card's handle, a line in
// the gap where the card would land, and a chip at the pointer.

/// One card's place in the list, in the list's own coordinates
/// (`ProviderCardDrag.space`), which scrolling does not change.
struct ProviderCardFrame: Equatable, Sendable {
    let kind: ProviderKind
    let minY: CGFloat
    let maxY: CGFloat
}

enum ProviderCardDropRule {
    /// The gap nearest to `y`: 0 is above the first card, `cards.count` under
    /// the last. A card is passed at its middle, whatever its height.
    static func gap(at y: CGFloat, in cards: [ProviderCardFrame]) -> Int {
        cards.filter { ($0.minY + $0.maxY) / 2 < y }.count
    }

    /// Where the line for `place` is drawn: in the middle of its gap, and as
    /// far outside the first and the last card. A gap out of sight has it at
    /// the edge it lies behind: a card is passed at its middle, and its end
    /// may still be below the popover then.
    static func lineY(
        for place: ProviderCardPlace, in cards: [ProviderCardFrame], spacing: CGFloat, visible: ClosedRange<CGFloat>
    ) -> CGFloat? {
        let edge: CGFloat?
        switch place {
        case .top: edge = cards.first.map { $0.minY - spacing / 2 }
        case .above(let kind): edge = cards.first { $0.kind == kind }.map { $0.minY - spacing / 2 }
        case .below(let kind): edge = cards.first { $0.kind == kind }.map { $0.maxY + spacing / 2 }
        }
        guard let y = edge else { return nil }
        return min(max(y, visible.lowerBound + 2), visible.upperBound - 2)
    }

    /// How far the list scrolls in one tick (1/60 s) with the pointer `depth`
    /// points down its visible part, `height` high: nothing until it is within
    /// `zone` of an edge, then faster the nearer it is, up to `most` at the edge
    /// and past it. Only the way the card is pulled from `start`, where it was
    /// taken: a card's header often lies in a zone already.
    static func scrollStep(
        at depth: CGFloat, from start: CGFloat, height: CGFloat, zone: CGFloat = 36, most: CGFloat = 12
    ) -> CGFloat {
        let above = zone - depth
        let below = depth - (height - zone)
        if above > 0, depth < start { return -most * min(above / zone, 1) }
        if below > 0, depth > start { return most * min(below / zone, 1) }
        return 0
    }
}

/// The card being dragged. The page keeps it in `@State`, not `@StateObject`:
/// every pointer move changes it, and only the line, the chip and the dimming
/// are redrawn for that, not the page.
@MainActor
public final class ProviderCardDrag: ObservableObject {
    struct Held: Equatable {
        let kind: ProviderKind
        /// In `space`.
        var pointer: CGPoint
        /// The visible part of the list when `pointer` was read. A list that
        /// scrolls under a still pointer sends no event.
        var visible: ClosedRange<CGFloat>
        /// How far down the visible part the card was taken.
        let start: CGFloat

        /// How far down it the pointer is.
        var depth: CGFloat { pointer.y - visible.lowerBound }
    }

    static let space = "provider-cards"

    @Published private(set) var held: Held?
    /// The cards on the page, top to bottom.
    @Published var cards: [ProviderCardFrame] = []
    /// Lies under the whole list, so its visible part is the list's.
    weak var list: ProviderCardListView?

    public init() {}

    /// Where the card would land now; nil while that is where it already is.
    var place: ProviderCardPlace? {
        held.flatMap {
            ProviderCardPlace.drop(
                $0.kind, at: ProviderCardDropRule.gap(at: $0.pointer.y, in: cards), in: cards.map(\.kind))
        }
    }

    private var visible: ClosedRange<CGFloat> {
        let rect = list?.visibleRect ?? .zero
        return rect.minY...rect.maxY
    }

    /// The popover is still open and the card still in it.
    private var canGoOn: Bool {
        guard let held, let window = list?.window else { return false }
        return window.isVisible && cards.contains { $0.kind == held.kind }
    }

    func drag(_ kind: ProviderKind, from start: CGPoint, to pointer: CGPoint) {
        let visible = visible
        held = Held(
            kind: kind, pointer: pointer, visible: visible, start: held?.start ?? start.y - visible.lowerBound)
    }

    func drop() {
        let kind = held?.kind
        let place = canGoOn ? place : nil
        held = nil
        if let kind, let place { list?.onMove?(kind, place) }
    }

    func cancel() {
        if held != nil { held = nil }
    }

    /// 60 times a second while a card is held: scrolls near an edge, and
    /// follows the list when anything scrolled it.
    func tick() {
        guard canGoOn, let list, var held else { return cancel() }
        let shown = list.visibleRect
        let step = ProviderCardDropRule.scrollStep(at: held.depth, from: held.start, height: shown.height)
        if step != 0 {
            let edge = step < 0 ? shown.minY + step : shown.maxY + step
            list.scrollToVisible(CGRect(x: 0, y: min(max(edge, 0), list.bounds.maxY - 1), width: 1, height: 1))
        }
        let now = visible
        guard now != held.visible else { return }
        held.pointer.y = now.lowerBound + held.depth
        held.visible = now
        self.held = held
    }
}

/// The handle in a card's header.
public struct ProviderCardDragHandle: View {
    let kind: ProviderKind
    let drag: ProviderCardDrag
    /// SwiftUI sets it back when the gesture ends or is cancelled. A handle that
    /// goes away takes this with it, unheard: `onDisappear` lets go then.
    @GestureState private var isDragging = false

    public init(kind: ProviderKind, drag: ProviderCardDrag) {
        self.kind = kind
        self.drag = drag
    }

    public var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
            .frame(width: 16, height: 28)
            .contentShape(Rectangle())
            .help(L10n.providerCard.reorderHelp)
            .gesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .named(ProviderCardDrag.space))
                    .updating($isDragging) { _, isDragging, _ in isDragging = true }
                    .onChanged { drag.drag(kind, from: $0.startLocation, to: $0.location) }
                    .onEnded { _ in drag.drop() }
            )
            // After `onEnded`, where there is nothing left to cancel.
            .onChange(of: isDragging) { if !$0 { drag.cancel() } }
            // The card can stay: a search or a last other card leaving takes only the handle.
            .onDisappear { if drag.held?.kind == kind { drag.cancel() } }
            // VoiceOver has "Move Up" and "Move Down" in the card's menu.
            .accessibilityHidden(true)
    }
}

extension View {
    /// A card in the list: measured, and dimmed while it is held.
    public func providerCardDragItem(_ kind: ProviderKind, drag: ProviderCardDrag) -> some View {
        modifier(ProviderCardDragItem(kind: kind, drag: drag))
    }

    /// The scroll view's whole content, its padding included.
    public func providerCardDragList(
        _ drag: ProviderCardDrag, spacing: CGFloat, onMove: @escaping (ProviderKind, ProviderCardPlace) -> Void
    ) -> some View {
        background(ProviderCardListProbe(drag: drag, onMove: onMove))
            .overlay(ProviderCardDragOverlay(drag: drag, spacing: spacing))
            .coordinateSpace(name: ProviderCardDrag.space)
            .onPreferenceChange(ProviderCardFramesKey.self) { drag.cards = $0 }
    }
}

private struct ProviderCardDragItem: ViewModifier {
    let kind: ProviderKind
    @ObservedObject var drag: ProviderCardDrag

    func body(content: Content) -> some View {
        content
            .opacity(drag.held?.kind == kind ? 0.35 : 1)
            .background(GeometryReader { geo in
                let frame = geo.frame(in: .named(ProviderCardDrag.space))
                Color.clear.preference(
                    key: ProviderCardFramesKey.self,
                    value: [ProviderCardFrame(kind: kind, minY: frame.minY, maxY: frame.maxY)])
            })
    }
}

private struct ProviderCardFramesKey: PreferenceKey {
    static let defaultValue: [ProviderCardFrame] = []
    static func reduce(value: inout [ProviderCardFrame], nextValue: () -> [ProviderCardFrame]) {
        value += nextValue()
    }
}

/// The line and the chip.
private struct ProviderCardDragOverlay: View {
    @ObservedObject var drag: ProviderCardDrag
    let spacing: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if let held = drag.held {
                if let place = drag.place,
                   let y = ProviderCardDropRule.lineY(
                       for: place, in: drag.cards, spacing: spacing, visible: held.visible) {
                    Capsule()
                        .fill(PulseTheme.accent)
                        .frame(height: 3)
                        .padding(.horizontal, 12)
                        .offset(y: y - 1.5)
                }
                Label(held.kind.rawValue, systemImage: held.kind.iconName)
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().stroke(PulseTheme.providerColor(held.kind.rawValue).opacity(0.5)))
                    .fixedSize()
                    // In sight too while the pointer is past an edge.
                    .offset(
                        x: held.pointer.x + 12,
                        y: min(max(held.pointer.y - 12, held.visible.lowerBound), held.visible.upperBound - 26))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: drag.held?.kind) {
            while !Task.isCancelled, drag.held != nil {
                drag.tick()
                try? await Task.sleep(nanoseconds: 16_666_667)
            }
        }
    }
}

final class ProviderCardListView: NSView {
    /// Kept here, not in the model: it holds the page, whose state holds the
    /// model, so the model would never be freed.
    var onMove: ((ProviderKind, ProviderCardPlace) -> Void)?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct ProviderCardListProbe: NSViewRepresentable {
    let drag: ProviderCardDrag
    let onMove: (ProviderKind, ProviderCardPlace) -> Void

    func makeNSView(context: Context) -> ProviderCardListView { ProviderCardListView() }

    func updateNSView(_ view: ProviderCardListView, context: Context) {
        drag.list = view
        view.onMove = onMove
    }
}
#endif

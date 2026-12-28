/// Keeps the conversation where the reader put it: at the end, showing each new message, or at the row they are
/// reading in history. Only the reader's hand, or a message they send, changes which of the two it is.
///
/// Everything else that moves a lazy list — a page of older messages, a picture or link preview that loads, heights the
/// list had only estimated, a resized window, a growing message field — is undone by the `Move` this returns.
/// Pure logic over scroll geometry; the view feeds it numbers and carries out the moves.
public struct ScrollKeeper<ID: Hashable & Sendable>: Sendable {
    public struct Geometry: Equatable, Sendable {
        public var offset: Double
        public var content: Double
        public var viewport: Double
        /// Scales the tolerance with text zoom, so bigger rows do not let go on a nudge.
        public var zoom: Double
        public init(offset: Double, content: Double, viewport: Double, zoom: Double = 1) {
            self.offset = offset; self.content = content; self.viewport = viewport; self.zoom = zoom
        }
        /// Points of the conversation under the lower edge.
        public var below: Double { content - offset - viewport }
        /// At the end, give or take a nudge. Content shorter than the viewport counts too.
        public var isAtEnd: Bool { below <= 40 * zoom }

        func sameSize(as g: Geometry) -> Bool { content == g.content && viewport == g.viewport }
    }

    public enum Move: Equatable, Sendable {
        case none
        case toEnd
        /// Scroll to this offset.
        case to(Double)
        /// Bring this row to the top; it is too far off to be laid out, so its exact place is not known yet.
        case toRow(ID)
    }

    /// The row being read, and how far under the viewport's top its own top edge belongs.
    public struct Held: Equatable, Sendable {
        public var id: ID
        public var top: Double
    }

    /// New messages are shown as they come.
    public private(set) var followsEnd = true
    /// Set while the reader is up in history.
    public private(set) var held: Held?
    /// Sizes changed a moment ago: until `settled`, the list may still be moving things by itself, and what moves is
    /// put back rather than taken for the reader's doing.
    public private(set) var unsettled = false { didSet { if unsettled { choosing = false } } }
    /// The reader has just scrolled, and rows laid out for it may still turn out to be the first in view. At any other
    /// time a row laid out for the first time is the list's doing, and does not become the one being read.
    private var choosing = false

    private var geometry: Geometry?
    /// The first row of the list as last told.
    public private(set) var oldest: ID?
    /// Top edges of the rows laid out now, from the top of the content, so scrolling does not change them.
    private var tops: [ID: Double] = [:]
    /// Where the rows that are not laid out now were last. One that comes back to the same place does not say so.
    private var away: [ID: Double] = [:]
    /// The rows on show. The list also has rows it does not show say where they are, and never takes that back: such a
    /// place goes stale, and the row must not be taken for the one being read when the reader scrolls by there.
    private var shown: Set<ID> = []
    /// Older messages are in the list, but its height does not show them yet.
    private var olderCame = false
    /// Corrections made since the reader's hand or a change; bounded, so a list that never agrees is left alone.
    private var tries = 0
    private var readerScrolls = false

    public init() {}

    // MARK: What the reader does

    /// The reader's wheel, trackpad, scroller or page key starts or stops moving the conversation.
    public mutating func readerScrolls(_ on: Bool) -> Move {
        readerScrolls = on
        // Older messages that came just before or during the scroll still have to be made up for.
        if !olderCame { unsettled = false }
        guard !on, let g = geometry else { return .none }
        // They are not made up for yet: the rows laid out now are not the ones the reader sees, so none is chosen.
        if olderCame, unsettled, !followsEnd { return .none }
        if g.isAtEnd { follow(); return .none }
        // Still following, yet not at the end: a message came while the hand was on the wheel.
        if followsEnd { return .toEnd }
        hold()
        choosing = !unsettled
        return .none
    }

    /// The reader sent a message: it is shown wherever they were.
    public mutating func sent() -> Move {
        follow()
        return .toEnd
    }

    // MARK: What the list does

    public mutating func scrolled(to new: Geometry) -> Move {
        let old = geometry
        geometry = new
        let resized = old.map { !new.sameSize(as: $0) } ?? true
        if resized, !readerScrolls { unsettled = true }
        // The row being read is under the lower edge of a window that got lower, where the list does not keep it laid
        // out: stay with one that is still in view.
        if let old, new.viewport < old.viewport, !readerScrolls, let h = held, h.top >= new.viewport { hold() }
        if olderCame, !followsEnd, let h = held, tops[h.id] == nil, let old, new.content > old.content {
            // They push the reader's row out of the part that is laid out, so nothing says where it went until the
            // view follows: by as much as the content grew. Where the row really is then corrects the rest.
            olderCame = false
            return .to(new.offset + new.content - old.content)
        }

        // Outside a scroll gesture, a change of offset alone is still somebody's hand (VoiceOver, say), unless sizes
        // have just changed.
        if readerScrolls || !unsettled, let old {
            if new.isAtEnd { follow() } else if new.offset < old.offset { followsEnd = false }
            if !followsEnd, !unsettled { hold(); choosing = true }
            return unsettled ? correctOnce() : .none
        }
        return restore()
    }

    /// A row was laid out, or moved within the content.
    public mutating func rowMoved(_ id: ID, top: Double) -> Move {
        let before = tops.updateValue(top, forKey: id)
        guard !followsEnd else { return .none }
        if readerScrolls {
            // One correction is due in the middle of a scroll, for older messages that came; then the hand leads again.
            guard unsettled, id == held?.id else { return .none }
            return correctOnce()
        }
        if !unsettled {
            // Rows are laid out a moment after a scroll stops: this one may be the first in view.
            if before == nil, choosing { hold(); return .none }
            unsettled = true
        }
        return id == held?.id ? restore() : .none
    }

    /// A row is laid out again, or for the first time.
    public mutating func rowAppeared(_ id: ID) -> Move {
        let new = shown.insert(id).inserted
        if tops[id] == nil, let top = away.removeValue(forKey: id) { return rowMoved(id, top: top) }
        // It said where it is before it was on show; only now may it be the first in view.
        if new, tops[id] != nil, !followsEnd, !readerScrolls, !unsettled, choosing { hold() }
        return .none
    }

    public mutating func rowGone(_ id: ID) {
        shown.remove(id)
        if let top = tops.removeValue(forKey: id) { away[id] = top }
    }

    /// Rows came or went. To be told before any row of the new list is reported: the list lays a page of older messages
    /// out where the reader's rows were, and those would be taken for what is being read.
    public mutating func rowsChanged(_ new: [ID]) -> Move {
        let olderAbove = oldest.map { $0 != new.first && new.contains($0) } ?? false
        oldest = new.first
        guard !followsEnd, let h = held else { return .none }
        // Older messages push the reader's row down even in the middle of a scroll.
        if olderAbove { unsettled = true; olderCame = true; tops = [:]; away = [:] }
        if !new.contains(h.id) {
            // The row being read is gone: stay with a neighbour, or go to the end when all of that history is.
            tops = tops.filter { new.contains($0.key) }
            guard tops.keys.contains(where: shown.contains) else { follow(); return .toEnd }
            hold()
        }
        return .none
    }

    /// Nothing changed size for a moment. `heldTop` is where the held row is on screen, measured now, or nil if it is not
    /// laid out: what rows said of themselves along the way can be out of date. Still `unsettled` after this means a
    /// last correction was made: ask again.
    public mutating func settled(heldTop: Double?) -> Move {
        olderCame = false
        guard !readerScrolls, let g = geometry else { unsettled = false; return .none }
        if let h = held { tops[h.id] = heldTop }
        var move = restore()
        if let h = held, heldTop == nil {
            // Where it was is no use either: when it is back, it must not be taken there.
            away[h.id] = nil
            move = .toRow(h.id)
        }
        // The row is in its place and yet this is the end: the heights below turned out smaller than estimated, and the
        // reader is looking at the newest message after all.
        if move == .none, g.isAtEnd { follow() }
        tries = move == .none ? 0 : tries + 1
        unsettled = move != .none && tries <= 5
        if !unsettled, move != .none {
            // Given up; what comes next gets its own tries.
            tries = 0
            if !followsEnd { hold() }
            return .none
        }
        return move
    }

    // MARK: Inside

    private mutating func follow() { followsEnd = true; held = nil; olderCame = false }

    /// Holds the first row that starts in view, or the one that fills the viewport when none does. Not the oldest one if
    /// there is a choice: it may lose its header once older messages stand above it.
    private mutating func hold() {
        guard let g = geometry else { return }
        var rows = tops.filter { shown.contains($0.key) }
        if rows.count > 1, let oldest { rows[oldest] = nil }
        guard let best = rows.filter({ $0.value >= g.offset && $0.value < g.offset + g.viewport }).min(by: { $0.value < $1.value })
                ?? rows.filter({ $0.value < g.offset }).max(by: { $0.value < $1.value })
                ?? rows.min(by: { $0.value < $1.value }) else { return }
        held = Held(id: best.key, top: best.value - g.offset)
    }

    /// The held row said where older messages pushed it, but the height does not show them yet. The old end is not where
    /// the row is, so there is nowhere to go until the content grows.
    private var awaitsGrowth: Bool {
        guard olderCame, let g = geometry, let h = held, let top = tops[h.id] else { return false }
        return top - h.top > max(g.content - g.viewport, 0)
    }

    /// The correction due in the middle of a scroll. Spent once the row's place is known and can be reached.
    private mutating func correctOnce() -> Move {
        if let h = held, tops[h.id] != nil, !awaitsGrowth { unsettled = false }
        return restore()
    }

    /// The move that puts the reader back where they belong, if they are not there.
    private func restore() -> Move {
        guard let g = geometry else { return .none }
        if followsEnd { return g.below > 1 ? .toEnd : .none }
        // Not laid out (yet): `settled` asks for it if it stays so.
        guard let h = held, let top = tops[h.id] else { return .none }
        let end = max(g.content - g.viewport, 0)
        if awaitsGrowth { return .none }
        let offset = min(max(top - h.top, 0), end)
        return abs(offset - g.offset) > 0.5 ? .to(offset) : .none
    }
}

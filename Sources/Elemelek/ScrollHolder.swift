import AppKit
import SwiftUI
import ElemelekCore

/// Carries out what `ScrollKeeper` decides, on the `NSScrollView` under a SwiftUI `ScrollView`.
///
/// SwiftUI's own tools do not hold a lazy list's place on macOS: `onScrollGeometryChange` can miss the last change of a
/// resize, a scroll position set earlier is put back over newer rows, and a bottom anchor drags a reader up in history
/// along. AppKit's scroll view always says what is on screen. A view that uses this must not set a scroll position or
/// anchor of its own as well: two owners undo each other's moves.
@MainActor @Observable
final class ScrollHolder {
    /// The oldest loaded message is near. Starts true: a short room never scrolls, so nothing might ever say so.
    private(set) var nearTop = true
    /// A row to bring into view: it is not laid out, and only SwiftUI can find it. The view passes it on.
    private(set) var wanted: Wanted?
    struct Wanted: Equatable { var id: String; var turn: Int }

    @ObservationIgnored var zoom = 1.0
    @ObservationIgnored private var keeper = ScrollKeeper<String>()
    @ObservationIgnored private weak var scrollView: NSScrollView?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var settling: Task<Void, Never>?
    @ObservationIgnored private var moving = false
    /// Copies of each row laid out now.
    @ObservationIgnored private var copies: [String: Int] = [:]
    /// The views behind the rows: where one is on screen is the truth when rows and list disagree. A row can have two for
    /// a moment, and the list keeps some that it no longer shows, so the one that counts is picked when asked for.
    @ObservationIgnored private let marks = NSHashTable<ScrollHolderMarker.Mark>.weakObjects()

    fileprivate func attach(_ s: NSScrollView) {
        guard s !== scrollView, let document = s.documentView else { return }
        detach()
        scrollView = s
        let clip = s.contentView
        document.postsFrameChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        clip.postsBoundsChangedNotifications = true
        observe(NSView.frameDidChangeNotification, document)
        observe(NSView.frameDidChangeNotification, clip)
        observe(NSView.boundsDidChangeNotification, clip)
        look()
    }

    private func observe(_ name: Notification.Name, _ view: NSView) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: view, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.look() }
        })
    }

    fileprivate func detach() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        settling?.cancel()
        scrollView = nil
    }

    // MARK: What happens to the conversation

    func readerScrolls(_ on: Bool) { perform(keeper.readerScrolls(on)) }
    func rowsChanged(_ ids: [String]) { perform(keeper.rowsChanged(ids)) }
    func sent() { perform(keeper.sent()) }
    /// The first row of the list as last told.
    var oldest: String? { keeper.oldest }
    func rowMoved(_ id: String, top: Double) { perform(keeper.rowMoved(id, top: top)) }

    /// The list may lay a row out anew before it drops the old copy, so only the last copy to go counts.
    func rowAppeared(_ id: String) {
        copies[id, default: 0] += 1
        perform(keeper.rowAppeared(id))
    }
    func rowGone(_ id: String) {
        let left = (copies[id] ?? 1) - 1
        copies[id] = left > 0 ? left : nil
        if left <= 0 { keeper.rowGone(id) }
    }

    fileprivate func add(_ mark: ScrollHolderMarker.Mark) { marks.add(mark) }

    private func measuredTop(_ id: String) -> Double? {
        guard let document = scrollView?.documentView else { return nil }
        let shown = marks.allObjects.first { $0.id == id && $0.isDescendant(of: document) && !$0.isHiddenOrHasHiddenAncestor }
        return shown.map { $0.convert($0.bounds, to: document).minY }
    }

    private func look() {
        guard let g = geometry else { return }
        perform(keeper.scrolled(to: g))
        // Later, not here: this can run in the middle of a view update, where observed state must not change.
        if (g.offset < 300) != nearTop { Task { [weak self] in self?.checkTop() } }
    }

    private func checkTop() {
        guard let g = geometry, (g.offset < 300) != nearTop else { return }
        nearTop.toggle()
    }

    private var geometry: ScrollKeeper<String>.Geometry? {
        guard let s = scrollView, let document = s.documentView else { return nil }
        let clip = s.contentView.bounds
        return .init(offset: clip.minY, content: document.frame.height, viewport: clip.height, zoom: zoom)
    }

    // MARK: Moving

    private func perform(_ move: ScrollKeeper<String>.Move) {
        // A move tells of itself through `look`. What the keeper answers to that waits until things settle, so that
        // one move never chases another.
        if !moving {
            moving = true
            switch move {
            case .none: break
            case .toEnd: if let g = geometry { scroll(to: g.content - g.viewport) }
            case .to(let y): scroll(to: y)
            case .toRow(let id): Task { [weak self] in self?.wanted = Wanted(id: id, turn: (self?.wanted?.turn ?? 0) + 1) }
            }
            moving = false
        }
        guard keeper.unsettled else { return }
        settling?.cancel()
        settling = Task { [weak self] in
            // In short steps, each a turn of the main thread: when it is busy, one sleep would be over before the list had
            // its turn to lay rows out, and the tries to find the held row would run out.
            for _ in 0..<5 where !Task.isCancelled { try? await Task.sleep(for: .milliseconds(30)) }
            guard !Task.isCancelled, let self else { return }
            perform(keeper.settled(heldTop: keeper.held.flatMap { self.measuredTop($0.id) }))
        }
    }

    private func scroll(to y: Double) {
        guard let s = scrollView else { return }
        s.contentView.scroll(to: CGPoint(x: s.contentView.bounds.minX, y: max(0, y)))
        s.reflectScrolledClipView(s.contentView)
    }
}

/// Goes behind the rows of a `ScrollView` and hands the scroll view they are in to the holder.
struct ScrollHolderAnchor: NSViewRepresentable {
    let holder: ScrollHolder

    final class Finder: NSView {
        weak var holder: ScrollHolder?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, let s = enclosingScrollView { holder?.attach(s) } else { holder?.detach() }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Finder { let v = Finder(); v.holder = holder; return v }
    func updateNSView(_ v: Finder, context: Context) {}
}

/// Goes behind a row, so that the holder can measure where the row is.
struct ScrollHolderMarker: NSViewRepresentable {
    let holder: ScrollHolder
    let id: String

    final class Mark: NSView {
        var id = ""
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Mark { let v = Mark(); v.id = id; holder.add(v); return v }
    func updateNSView(_ v: Mark, context: Context) { v.id = id }
}

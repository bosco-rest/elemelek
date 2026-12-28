import AppKit
import SwiftUI
@testable import Elemelek

/// The app's own `DetailView` in a window, over a fake timeline, with hands: wheel, keyboard, window edges.
@MainActor
final class TimelineStage {
    let state: FakeTimelineState
    let client = FakeClient()
    let model = AppModel()
    let tl: TimelineModel
    let window: NSWindow
    let inThread: Bool

    init(_ state: FakeTimelineState, inThread: Bool = false, size: CGSize = CGSize(width: 900, height: 640)) {
        _ = NSApplication.shared
        self.state = state
        self.inThread = inThread
        tl = TimelineModel(timeline: FakeTimeline(state), client: client, roomID: "!room:example.org",
                           threadRoot: inThread ? "$root" : nil)
        // Off every screen: tests must not flash windows at whoever runs them, nor feel their pointer.
        window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -9000, y: -9000), size: size),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: DetailView(showSidebar: .constant(false)).environment(model))
        window.orderFrontRegardless()
    }

    func close() { model.timeline = nil; model.thread = nil; window.contentView = nil; window.close() }

    /// A stage with its timeline open and at rest.
    static func opened(_ state: FakeTimelineState, inThread: Bool = false) async -> TimelineStage {
        let s = TimelineStage(state, inThread: inThread)
        await s.open()
        await s.rest()
        return s
    }

    /// What `AppModel.select` and `openThread` do once they have the SDK's timeline.
    func open() async {
        if inThread { model.sidePanel = .thread("$root"); model.thread = tl } else { model.timeline = tl }
        await tl.start()
    }

    func wait(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    /// Waits until nothing has moved for a while and no page is under way: on a busy machine a page can take longer than
    /// the while.
    func rest() async {
        var last = "", still = 0
        for _ in 0..<200 where still < 12 {
            await wait(50)
            still = summary == last && state.pagesUnderWay == 0 ? still + 1 : 0
            last = summary
        }
    }

    // MARK: Looking

    private func all<V: NSView>(_ type: V.Type) -> [V] {
        var out: [V] = [], queue: [NSView] = [window.contentView!]
        while !queue.isEmpty {
            let v = queue.removeFirst()
            if let m = v as? V { out.append(m) }
            queue += v.subviews
        }
        return out
    }

    var scroll: NSScrollView { all(NSScrollView.self).max { $0.frame.height < $1.frame.height }! }
    var visible: CGRect { scroll.documentVisibleRect }
    var contentHeight: CGFloat { scroll.documentView!.frame.height }
    /// Points of the conversation below the window's edge; 0 means the newest message shows in full.
    var below: CGFloat { max(0, contentHeight - visible.maxY) }

    var summary: String { "offset \(Int(visible.minY)), content \(Int(contentHeight)), viewport \(Int(visible.height)), below \(Int(below))" }

    /// Where on screen the text starting with `prefix` sits: its top edge, in points below the conversation's top.
    /// Nil when that row is not on screen.
    func top(of prefix: String) -> CGFloat? {
        let port = window.convertToScreen(scroll.convert(scroll.bounds, to: nil))
        var queue: [Any] = scroll.accessibilityChildren() ?? []
        while !queue.isEmpty {
            guard let e = queue.removeFirst() as? NSAccessibilityProtocol else { continue }
            let text = (e.accessibilityValue() as? String) ?? e.accessibilityLabel() ?? ""
            if text.hasPrefix(prefix) { return port.maxY - e.accessibilityFrame().maxY }
            queue += e.accessibilityChildren() ?? []
        }
        return nil
    }

    /// The highest message on screen that starts in view, by its first line, and where it is.
    func firstText(in state: FakeTimelineState) -> (String, CGFloat)? {
        for i in state.items {
            guard case .msgLike(let m) = i.event.content, case .message(let c) = m.kind, !c.body.isEmpty else { continue }
            let line = String(c.body.prefix { $0 != "\n" })
            if let y = top(of: line), y >= 0, y < visible.height { return (line, y) }
        }
        return nil
    }

    func shot(_ path: String) {
        let v = window.contentView!
        let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }

    // MARK: Hands

    /// Moves the conversation as a hand on a trackpad does; positive goes up, into history. AppKit animates real wheel
    /// events with the display's refresh, so they do nothing while it sleeps or on a build machine without one: this
    /// goes through the same steps instead, a live scroll that moves the clip view.
    func wheel(_ points: CGFloat, steps: Int = 10) async {
        let s = scroll, clip = s.contentView
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: s)
        for _ in 0..<steps {
            let y = clip.bounds.minY - points / CGFloat(steps)
            clip.scroll(to: CGPoint(x: clip.bounds.minX, y: min(max(y, 0), max(contentHeight - clip.bounds.height, 0))))
            s.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: s)
            await wait(12)
        }
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: s)
        await wait(150)
    }

    /// The message field's editor; the field takes the keyboard first, as a click in it would do.
    private var editor: NSTextView {
        let field = all(NSTextField.self).last { $0.isEditable }!
        if field.currentEditor() == nil { window.makeFirstResponder(field) }
        return field.currentEditor() as! NSTextView
    }

    func type(_ text: String) async {
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        await wait(50)
    }

    func pressReturn() { editor.doCommand(by: #selector(NSResponder.insertNewline(_:))) }

    func resize(_ size: CGSize) async {
        window.setContentSize(size)
        await wait(200)
    }
}

/// A made-up conversation: from one line to a dozen, always the same for the same numbers.
enum Script {
    static func page(_ name: String, _ count: Int, pictures: Bool = false) -> [FakeItem] {
        (0..<count).map { i in
            let sender = ["ada", "ben", "cleo"][(i / 3) % 3]
            if pictures, i % 6 == 5 { return .picture("\(name)-\(i)", width: 300, height: 360, sender: sender) }
            let lines = [1, 1, 2, 1, 4, 1, 12, 1, 3, 1][(i * 7) % 10]
            let body = (1...lines).map { "\(name) message \(i), line \($0) of \(lines)." }.joined(separator: "\n")
            return .text("\(name)-\(i)", body, sender: sender)
        }
    }
}

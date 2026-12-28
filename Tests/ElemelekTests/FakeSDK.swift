import AppKit
import Foundation
import MatrixRustSDK

/// Stand-ins for the SDK's objects. The bindings let a class be made without its Rust half ("noHandle"), so the real
/// `TimelineModel` and views run over a timeline the test controls. Everything here is made up.
final class FakeItem: TimelineItem, @unchecked Sendable {
    let uid: String
    let event: EventTimelineItem

    init(uid: String, event: EventTimelineItem) {
        self.uid = uid; self.event = event
        super.init(noHandle: NoHandle())
    }
    required init(unsafeFromHandle handle: UInt64) { fatalError("a fake has no handle") }

    override func asEvent() -> EventTimelineItem? { event }
    override func uniqueId() -> TimelineUniqueId { TimelineUniqueId(id: uid) }

    static func text(_ uid: String, _ body: String, sender: String = "ada", own: Bool = false, sent: Bool = true) -> FakeItem {
        make(uid, .text(content: TextMessageContent(body: body, formatted: nil)), body: body, sender: sender, own: own, sent: sent)
    }

    /// A picture whose size the sender did not say, so its row changes height once it has loaded.
    static func picture(_ uid: String, width: Int, height: Int, sender: String = "ada") -> FakeItem {
        let source = FakeMedia(width: width, height: height)
        let content = ImageMessageContent(filename: "\(uid).png", caption: nil, formattedCaption: nil, source: source, info: nil)
        return make(uid, .image(content: content), body: "", sender: sender, own: false, sent: true)
    }

    private static func make(_ uid: String, _ type: MessageType, body: String, sender: String, own: Bool, sent: Bool) -> FakeItem {
        let message = MessageContent(msgType: type, body: body, isEdited: false, mentions: nil)
        let content = MsgLikeContent(kind: .message(content: message), inReplyTo: nil, threadRoot: nil, threadSummary: nil)
        return FakeItem(uid: uid, event: EventTimelineItem(
            isRemote: sent, eventOrTransactionId: sent ? .eventId(eventId: "$" + uid) : .transactionId(transactionId: uid),
            sender: own ? FakeClient.me : "@\(sender):example.org", senderProfile: .unavailable, forwarder: nil, forwarderProfile: nil,
            isOwn: own, isEditable: own, content: .msgLike(content: content), reactions: [], eventTypeRaw: "m.room.message",
            timestamp: 1_700_000_000_000, localSendState: nil, editSendState: nil, redactionSendState: nil, localCreatedAt: nil,
            readReceipts: [:], origin: nil, canBeRepliedTo: true,
            lazyProvider: LazyTimelineItemProvider(noHandle: LazyTimelineItemProvider.NoHandle())))
    }
}

final class FakeMedia: MediaSource, @unchecked Sendable {
    let width: Int, height: Int
    init(width: Int, height: Int) { self.width = width; self.height = height; super.init(noHandle: NoHandle()) }
    required init(unsafeFromHandle handle: UInt64) { fatalError("a fake has no handle") }
}

final class FakeClient: Client, @unchecked Sendable {
    static let me = "@me:example.org"
    var pictureDelay = Duration.milliseconds(400)

    init() { super.init(noHandle: NoHandle()) }
    required init(unsafeFromHandle handle: UInt64) { fatalError("a fake has no handle") }

    override func userId() throws -> String { Self.me }
    override func getRoom(roomId: String) throws -> Room? { nil }
    override func getMediaThumbnail(mediaSource: MediaSource, width: UInt64, height: UInt64) async throws -> Data {
        try await Task.sleep(for: pictureDelay)
        return try await getMediaContent(mediaSource: mediaSource)
    }
    override func getMediaContent(mediaSource: MediaSource) async throws -> Data {
        guard let m = mediaSource as? FakeMedia else { throw CancellationError() }
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: m.width, pixelsHigh: m.height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        memset(rep.bitmapData!, 0x99, rep.bytesPerRow * m.height)
        return rep.representation(using: .png, properties: [:])!
    }
}

/// A timeline as the SDK behaves: a listener first gets everything as a `reset`, then positional diffs; a page of older
/// messages arrives through the listener, a moment after `paginateBackwards` returned.
@MainActor
final class FakeTimelineState {
    var items: [FakeItem]
    var older: [[FakeItem]]
    var listener: TimelineListener?
    var pageDelay = Duration.milliseconds(150)
    var pageDiffDelay = Duration.milliseconds(30)
    var failPages = false
    var pagesAsked = 0
    /// Pages asked for whose messages have not been handed over yet.
    var pagesUnderWay = 0
    var sent = 0
    /// What the message sent as the nth says: the SDK's own content object cannot be read back.
    var ownBody: (Int) -> String = { n in (1...6).map { "My own message \(n), line \($0)." }.joined(separator: "\n") }

    init(items: [FakeItem], older: [[FakeItem]]) { self.items = items; self.older = older }

    func emit(_ d: [TimelineDiff]) { listener?.onUpdate(diff: d) }
    func receive(_ i: FakeItem) { items.append(i); emit([.pushBack(value: i)]) }
    func prepend(_ page: [FakeItem]) {
        items = page + items
        emit(page.reversed().map { .pushFront(value: $0) })
    }
}

final class FakeTimeline: Timeline, @unchecked Sendable {
    let state: FakeTimelineState
    init(_ s: FakeTimelineState) { state = s; super.init(noHandle: NoHandle()) }
    required init(unsafeFromHandle handle: UInt64) { fatalError("a fake has no handle") }

    override func addListener(listener: TimelineListener) async -> TaskHandle {
        await MainActor.run {
            state.listener = listener
            listener.onUpdate(diff: [.reset(values: state.items)])
        }
        return FakeHandle()
    }

    override func paginateBackwards(numEvents: UInt16) async throws -> Bool {
        let s = state
        let (delay, after) = await MainActor.run { s.pagesAsked += 1; s.pagesUnderWay += 1; return (s.pageDelay, s.pageDiffDelay) }
        // The SDK's calls run on when the task that made them is cancelled, as SwiftUI does to `.task` when its id changes.
        await Task.detached { try? await Task.sleep(for: delay) }.value
        return try await MainActor.run {
            if s.failPages { s.pagesUnderWay -= 1; throw URLError(.notConnectedToInternet) }
            guard !s.older.isEmpty else { s.pagesUnderWay -= 1; return true }
            let page = s.older.removeFirst()
            Task { @MainActor in try? await Task.sleep(for: after); s.prepend(page); s.pagesUnderWay -= 1 }
            return s.older.isEmpty
        }
    }

    override func markAsRead(receiptType: ReceiptType) async throws {}

    /// Like the SDK: the local echo shows at once, the server's copy takes its place a moment later.
    override func send(msg: RoomMessageEventContentWithoutRelation) async throws -> SendHandle {
        let s = state
        await MainActor.run {
            s.sent += 1
            let n = s.sent
            let body = s.ownBody(n)
            s.receive(.text("own-\(n)", body, own: true, sent: false))
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                if let i = s.items.lastIndex(where: { $0.uid == "own-\(n)" }) {
                    let echo = FakeItem.text("own-\(n)", body, own: true)
                    s.items[i] = echo; s.emit([.set(index: UInt32(i), value: echo)])
                }
            }
        }
        return SendHandle(noHandle: SendHandle.NoHandle())
    }
}

final class FakeHandle: TaskHandle, @unchecked Sendable {
    init() { super.init(noHandle: NoHandle()) }
    required init(unsafeFromHandle handle: UInt64) { fatalError("a fake has no handle") }
    override func cancel() {}
}

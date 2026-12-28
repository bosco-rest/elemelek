import Foundation
import Testing
@testable import Elemelek

/// The conversation as the reader sees it: the app's `DetailView` in a window, a room and a thread panel alike.
@MainActor
struct TimelineScrollTests {
    private func conversation(_ count: Int, pictures: Bool = false, older: Int = 3) -> FakeTimelineState {
        FakeTimelineState(items: Script.page("new", count, pictures: pictures),
                          older: (0..<older).map { Script.page("old\($0)", 30, pictures: pictures) })
    }

    // MARK: Opening

    /// The page asked for at opening used to pin the oldest loaded message to the top, a screen or more above the end,
    /// when the first messages filled a little more than the window.
    @Test(arguments: [3, 8, 10, 12, 30], [false, true])
    func opensAtTheNewestMessage(count: Int, inThread: Bool) async {
        let state = conversation(count, pictures: count == 8)
        state.pageDelay = .milliseconds(450)
        let s = await TimelineStage.opened(state, inThread: inThread)
        defer { s.close() }
        #expect(state.pagesAsked >= 1 && s.contentHeight > s.visible.height)
        #expect(s.below <= 1, "\(s.summary)")
    }

    @Test func staysAtTheEndWhenTheTimelineIsDroppedOrPagesFail() async {
        let state = conversation(40)
        let s = await TimelineStage.opened(state)
        defer { s.close() }
        // A limited sync: the SDK keeps the newest messages only.
        state.items = Script.page("fresh", 8)
        state.older = [Script.page("gap", 30)]
        state.emit([.reset(values: state.items)])
        await s.rest()
        #expect(s.below <= 1, "\(s.summary)")

        state.failPages = true
        state.items = Script.page("again", 6)
        state.emit([.reset(values: state.items)])
        await s.rest()
        state.receive(.text("after", "After a failed page\nsecond line"))
        await s.rest()
        #expect(s.below <= 1, "\(s.summary)")
    }

    // MARK: At the end

    /// Going up a little and back used to leave the view "not at the end": only the list's guess of its height changed
    /// last, and that was not looked at.
    @Test(arguments: [30, 200, 900, 2500], [false, true])
    func showsAMessageAfterTheReaderCameBackToTheEnd(points: Int, inThread: Bool) async {
        let state = conversation(40)
        let s = await TimelineStage.opened(state, inThread: inThread)
        defer { s.close() }
        await s.wheel(CGFloat(points))
        #expect(s.below > 20)
        await s.wheel(CGFloat(-points - 20))
        state.receive(.text("in", "Incoming\nsecond line"))
        await s.rest()
        #expect(s.below <= 1, "\(s.summary)")
    }

    @Test(arguments: [false, true])
    func followsWhateverChangesSize(inThread: Bool) async {
        let state = conversation(30, pictures: true)
        let s = await TimelineStage.opened(state, inThread: inThread)
        defer { s.close() }
        func check(_ what: String) async { await s.rest(); #expect(s.below <= 1, "\(what): \(s.summary)") }

        state.receive(.picture("late", width: 340, height: 360))
        await check("a picture that loads late")

        let link = URL(string: "https://example.org/preview")!
        await LinkPreviewer.shared.remember(LinkPreview(url: link, title: "A made-up page", description: "Two lines\nof text"))
        let before = s.contentHeight
        state.receive(.text("link", "See \(link)"))
        await check("a link preview")
        #expect(s.contentHeight - before > 70, "the preview shows")

        state.receive(.text("tall", (1...60).map { "Line \($0)" }.joined(separator: "\n")))
        await check("a message taller than the window")

        await s.type("one\ntwo\nthree\nfour\nfive")
        await check("a message field of five lines")
        state.receive(.text("in", "Incoming"))
        await check("a message above a tall field")

        for (w, h) in [(1000, 420), (1200, 700), (1040, 380)] {
            await s.resize(CGSize(width: w, height: h))
            await check("a window of \(w) by \(h)")
        }
        for i in 0..<10 { state.receive(.text("burst\(i)", "Burst \(i)\nsecond line")); await s.wait(30) }
        await check("ten messages at once")
    }

    // MARK: Up in history

    @Test(arguments: [false, true])
    func showsOwnMessageFromHistory(inThread: Bool) async {
        let state = conversation(40)
        let s = await TimelineStage.opened(state, inThread: inThread)
        defer { s.close() }
        await s.wheel(1500)
        await s.type("hello")
        #expect(s.below > 1000)
        s.pressReturn()
        await s.rest()
        #expect(state.sent == 1)
        #expect(s.below <= 1, "\(s.summary)")
        #expect(s.top(of: "My own message 1, line 1.").map { $0 > 0 } == true, "the whole message shows")

        state.receive(.text("in", "Incoming\nsecond line"))
        await s.rest()
        #expect(s.below <= 1, "and what follows it: \(s.summary)")
    }

    @Test(arguments: [false, true])
    func leavesAReaderInHistoryAlone(inThread: Bool) async throws {
        let state = conversation(40, older: 1)
        let s = await TimelineStage.opened(state, inThread: inThread)
        defer { s.close() }
        await s.wheel(700)
        await s.rest()
        let (row, top) = try #require(s.firstText(in: state))
        func check(_ what: String) async {
            await s.rest()
            let now = s.top(of: row)
            #expect(now.map { abs($0 - top) <= 2 } == true, "\(what): '\(row)' was at \(top), is at \(now ?? .nan)")
        }
        state.receive(.text("in", "Incoming\nsecond line\nthird line"))
        await check("someone's message")
        state.receive(.text("mine", "Sent from another device", own: true))
        await check("a message of mine from another device")
        state.prepend(Script.page("page", 30, pictures: true))
        await check("older messages")
        state.prepend(Script.page("more", 25))
        await check("more older messages")
        await s.resize(CGSize(width: 900, height: 500))
        await check("a lower window")
    }

    /// Scrolling up to the top asks for a page by itself; what the reader sees does not move when it comes.
    @Test(arguments: [false, true])
    func loadsOlderMessagesAboveTheReader(inThread: Bool) async throws {
        let state = conversation(30)
        let s = await TimelineStage.opened(state, inThread: inThread)
        defer { s.close() }
        let asked = state.pagesAsked
        state.pageDelay = .milliseconds(500)
        await s.wheel(s.visible.minY - 120)
        let (row, top) = try #require(s.firstText(in: state))
        await s.rest()
        #expect(state.pagesAsked == asked + 1, "one page, then the next waits for the reader")
        let now = s.top(of: row)
        #expect(now.map { abs($0 - top) <= 2 } == true, "'\(row)' was at \(top), is at \(now ?? .nan)")
    }

    // MARK: Everything at once

    /// A long random walk: whoever was at the end stays there, whoever was reading keeps their row.
    @Test(arguments: [1, 2, 13, 14, 20, 23, 57, 64, 116, 152])
    func holdsThePlaceThroughARandomWalk(seed: Int) async {
        var x = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15
        func random(_ n: Int) -> Int { x ^= x << 13; x ^= x >> 7; x ^= x << 17; return Int(x % UInt64(n)) }
        let state = conversation(4 + random(40), pictures: true, older: 5)
        let s = await TimelineStage.opened(state, inThread: seed % 2 == 0)
        defer { s.close() }
        var walk: [String] = []
        for n in 0..<14 {
            let atEnd = s.below <= 1, reading = s.firstText(in: state)
            var hand = false
            switch random(8) {
            case 0, 1: walk.append("message"); state.receive(.text("w\(n)", (0...random(9)).map { "Walk \(n), line \($0)" }.joined(separator: "\n")))
            case 2: walk.append("picture"); state.receive(.picture("w\(n)", width: 100 + random(300), height: 80 + random(300)))
            case 3, 4: walk.append("older"); state.prepend(Script.page("page\(n)", 3 + random(30), pictures: true))
            case 5: walk.append("up"); hand = true; await s.wheel(CGFloat(100 + random(1500)))
            case 6: walk.append("down"); hand = true; await s.wheel(-CGFloat(100 + random(2500)))
            default: walk.append("resize"); hand = true
                await s.resize(CGSize(width: 900 + random(400), height: 380 + random(400)))
            }
            await s.rest()
            if atEnd, walk.last != "up" { #expect(s.below <= 1, "end lost after \(walk): \(s.summary)") }
            if !atEnd, !hand, let (row, top) = reading {
                let now = s.top(of: row)
                #expect(now.map { abs($0 - top) <= 2 } == true, "'\(row)' \(top) -> \(now ?? .nan) after \(walk): \(s.summary)")
            }
        }
    }

    /// The scroll observers must not keep a closed room, with all its messages, in memory.
    @Test func aClosedRoomIsFreed() async {
        weak var room: TimelineModel?
        do {
            let s = await TimelineStage.opened(conversation(10))
            room = s.tl
            s.close()
        }
        for _ in 0..<40 where room != nil { try? await Task.sleep(for: .milliseconds(50)) }
        #expect(room == nil)
    }
}

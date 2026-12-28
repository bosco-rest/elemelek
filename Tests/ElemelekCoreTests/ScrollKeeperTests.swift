import Testing
@testable import ElemelekCore

struct ScrollKeeperTests {
    typealias Keeper = ScrollKeeper<String>
    typealias G = Keeper.Geometry

    /// Rows 100 points high, a, b, c…, in a viewport of 300.
    private func keeper(rows: [String], at offset: Double) -> Keeper {
        var k = Keeper()
        _ = k.rowsChanged(rows)
        _ = k.scrolled(to: G(offset: Double(rows.count) * 100 - 300, content: Double(rows.count) * 100, viewport: 300))
        for (i, r) in rows.enumerated() { _ = k.rowMoved(r, top: Double(i) * 100); _ = k.rowAppeared(r) }
        _ = k.settled(heldTop: nil)
        scroll(&k, to: offset, content: Double(rows.count) * 100)
        return k
    }
    private func scroll(_ k: inout Keeper, to offset: Double, content: Double, viewport: Double = 300) {
        _ = k.readerScrolls(true)
        _ = k.scrolled(to: G(offset: offset, content: content, viewport: viewport))
        _ = k.readerScrolls(false)
    }
    private let ten = ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j"]

    @Test func atEndGivesOrTakesANudge() {
        #expect(G(offset: 700, content: 1000, viewport: 300).isAtEnd)
        #expect(G(offset: 670, content: 1000, viewport: 300).isAtEnd)
        #expect(!G(offset: 600, content: 1000, viewport: 300).isAtEnd)
        #expect(G(offset: 0, content: 200, viewport: 300).isAtEnd)
        #expect(G(offset: 640, content: 1000, viewport: 300, zoom: 2).isAtEnd)
    }

    @Test func opensAtTheEnd() {
        var k = Keeper()
        #expect(k.scrolled(to: G(offset: 0, content: 1000, viewport: 300)) == .toEnd)
        #expect(k.scrolled(to: G(offset: 700, content: 1000, viewport: 300)) == .none)
    }

    @Test func followsANewMessageAndAnyOtherGrowth() {
        var k = keeper(rows: ten, at: 700)
        #expect(k.scrolled(to: G(offset: 700, content: 1080, viewport: 300)) == .toEnd)
        #expect(k.scrolled(to: G(offset: 780, content: 1080, viewport: 300)) == .none)
        #expect(k.scrolled(to: G(offset: 780, content: 1080, viewport: 250)) == .toEnd)
    }

    /// The list puts an old offset back after it changed size; that is not the reader letting go.
    @Test func offsetThatFallsRightAfterAResizeIsPutBack() {
        var k = keeper(rows: ten, at: 700)
        _ = k.scrolled(to: G(offset: 780, content: 1080, viewport: 300))
        #expect(k.scrolled(to: G(offset: 600, content: 1080, viewport: 300)) == .toEnd)
        #expect(k.followsEnd)
    }

    @Test func offsetThatFallsByItselfIsSomebodysHand() {
        var k = keeper(rows: ten, at: 700)
        #expect(k.scrolled(to: G(offset: 400, content: 1000, viewport: 300)) == .none)
        #expect(!k.followsEnd)
        #expect(k.held == Keeper.Held(id: "e", top: 0))
    }

    @Test func readerWhoCameBackFollowsAgain() {
        var k = keeper(rows: ten, at: 300)
        #expect(!k.followsEnd)
        scroll(&k, to: 690, content: 1000)
        #expect(k.followsEnd)
        #expect(k.scrolled(to: G(offset: 690, content: 1080, viewport: 300)) == .toEnd)
    }

    /// Estimated heights shrank after the hand let go: the reader is at the end, though nothing scrolled.
    @Test func endReachedByShrinkingCounts() {
        var k = keeper(rows: ten, at: 600)
        #expect(!k.followsEnd)
        _ = k.scrolled(to: G(offset: 600, content: 910, viewport: 300))
        _ = k.settled(heldTop: 600)
        #expect(k.followsEnd)
    }

    /// While older messages come in, the guessed height can shrink so far that the view touches the end for a moment.
    @Test func endTouchedWhileTheRowIsElsewhereDoesNotCount() {
        var k = keeper(rows: ten, at: 250)
        _ = k.scrolled(to: G(offset: 250, content: 1500, viewport: 300))
        k.rowGone("d")
        _ = k.scrolled(to: G(offset: 250, content: 550, viewport: 300))
        #expect(k.settled(heldTop: nil) == .toRow("d"))
        #expect(!k.followsEnd)
    }

    @Test func messageDuringAScrollIsShownWhenTheHandStops() {
        var k = keeper(rows: ten, at: 700)
        _ = k.readerScrolls(true)
        #expect(k.scrolled(to: G(offset: 700, content: 1100, viewport: 300)) == .none)
        #expect(k.readerScrolls(false) == .toEnd)
    }

    @Test func ownMessageGoesToTheEndFromHistory() {
        var k = keeper(rows: ten, at: 200)
        #expect(k.sent() == .toEnd)
        #expect(k.followsEnd && k.held == nil)
    }

    @Test func messageBelowDoesNotMoveAReaderInHistory() {
        var k = keeper(rows: ten, at: 250)
        #expect(k.held == Keeper.Held(id: "d", top: 50))
        _ = k.rowsChanged(ten + ["k"])
        #expect(k.scrolled(to: G(offset: 250, content: 1100, viewport: 300)) == .none)
        #expect(k.settled(heldTop: 300) == .none)
        #expect(k.held == Keeper.Held(id: "d", top: 50))
    }

    @Test func olderMessagesKeepTheRow() {
        var k = keeper(rows: ten, at: 250)
        _ = k.rowsChanged(["x", "y"] + ten)
        // At first by as much as the content grew, then by where the row really is.
        #expect(k.scrolled(to: G(offset: 250, content: 1220, viewport: 300)) == .to(470))
        _ = k.scrolled(to: G(offset: 470, content: 1220, viewport: 300))
        #expect(k.rowMoved("d", top: 500) == .to(450))
    }

    @Test func olderMessagesKeepTheRowInTheMiddleOfAScroll() {
        var k = keeper(rows: ten, at: 250)
        _ = k.readerScrolls(true)
        _ = k.scrolled(to: G(offset: 230, content: 1000, viewport: 300))
        _ = k.rowsChanged(["x", "y"] + ten)
        #expect(k.scrolled(to: G(offset: 230, content: 1200, viewport: 300)) == .to(430))
        _ = k.scrolled(to: G(offset: 430, content: 1200, viewport: 300))
        _ = k.rowMoved("d", top: 500)
        // The hand leads again.
        #expect(k.scrolled(to: G(offset: 400, content: 1200, viewport: 300)) == .none)
    }

    @Test func pictureAboveKeepsTheRow() {
        var k = keeper(rows: ten, at: 250)
        _ = k.scrolled(to: G(offset: 250, content: 1150, viewport: 300))
        #expect(k.rowMoved("d", top: 450) == .to(400))
    }

    @Test func rowThatWasNotLaidOutIsBroughtUpAndThenPutInItsPlace() {
        var k = keeper(rows: ten, at: 250)
        _ = k.scrolled(to: G(offset: 250, content: 2000, viewport: 300))
        k.rowGone("d")
        #expect(k.settled(heldTop: nil) == .toRow("d"))
        #expect(k.unsettled)
        _ = k.scrolled(to: G(offset: 900, content: 2000, viewport: 300))
        #expect(k.settled(heldTop: 900) == .to(850))
    }

    /// What the row said on the way is out of date; what is on screen counts.
    @Test func measuredPlaceWinsOverTheReportedOne() {
        var k = keeper(rows: ten, at: 250)
        _ = k.scrolled(to: G(offset: 250, content: 1150, viewport: 300))
        #expect(k.rowMoved("d", top: 450) == .to(400))
        _ = k.scrolled(to: G(offset: 400, content: 1150, viewport: 300))
        #expect(k.settled(heldTop: 420) == .to(370))
        _ = k.scrolled(to: G(offset: 370, content: 1150, viewport: 300))
        #expect(k.settled(heldTop: 420) == .none)
        #expect(!k.unsettled)
    }

    /// A picture taller than the window: it is what is being read, not the row under it, which is out of sight.
    @Test func rowThatFillsTheViewIsHeldNotTheOneBelowIt() {
        var k = ScrollKeeper<String>()
        _ = k.rowsChanged(["a", "tall", "c", "d"])
        _ = k.scrolled(to: G(offset: 1300, content: 1600, viewport: 300))
        _ = k.settled(heldTop: nil)
        for (id, top) in [("a", 0.0), ("tall", 100), ("c", 1000), ("d", 1100)] { _ = k.rowMoved(id, top: top); _ = k.rowAppeared(id) }
        _ = k.readerScrolls(true)
        _ = k.scrolled(to: G(offset: 400, content: 1600, viewport: 300))
        _ = k.readerScrolls(false)
        #expect(k.held == .init(id: "tall", top: -300))
    }

    /// Giving up on a list that never agreed must not spoil what comes after.
    @Test func givingUpOnceDoesNotGiveUpForGood() {
        var k = keeper(rows: ten, at: 250)
        _ = k.scrolled(to: G(offset: 250, content: 1150, viewport: 300))
        for _ in 0..<20 where k.unsettled { _ = k.settled(heldTop: nil) }
        #expect(!k.unsettled)
        _ = k.scrolled(to: G(offset: 250, content: 1300, viewport: 300))
        #expect(k.settled(heldTop: nil) != .none)
        #expect(k.unsettled)
    }

    /// A row fetched from far away shows where it is now; the place it had before it left must not win.
    @Test func fetchedRowIsNotSentBackToItsOldPlace() {
        var k = keeper(rows: ten, at: 250)
        _ = k.scrolled(to: G(offset: 250, content: 1150, viewport: 300))
        k.rowGone("d")
        #expect(k.settled(heldTop: nil) == .toRow("d"))
        _ = k.scrolled(to: G(offset: 900, content: 2000, viewport: 300))
        #expect(k.rowAppeared("d") == .none)
        #expect(k.settled(heldTop: 900) == .to(850))
    }

    /// A row that comes back to where it was says nothing of its place.
    @Test func rowThatComesBackIsRemembered() {
        var k = keeper(rows: ten, at: 700)
        k.rowGone("c")
        scroll(&k, to: 190, content: 1000)
        #expect(k.held?.id == "d")
        _ = k.rowAppeared("c")
        #expect(k.held == Keeper.Held(id: "c", top: 10))
    }

    /// The list has a row far below say where it is without showing it, and never says that this is no longer so. The
    /// reader who scrolls to that very place does not read that row.
    @Test func rowThatIsNotOnShowIsNeverTheOneBeingRead() {
        var k = keeper(rows: ten, at: 700)
        k.rowGone("j")
        _ = k.rowMoved("j", top: 205)
        scroll(&k, to: 201, content: 1000)
        #expect(k.held == Keeper.Held(id: "d", top: 99))
    }

    /// Rows say where they are just before they are on show; the first in view is chosen once it is.
    @Test func rowLaidOutRightAfterAScrollIsHeldOnceItIsOnShow() {
        var k = Keeper()
        _ = k.rowsChanged(ten)
        _ = k.scrolled(to: G(offset: 700, content: 1000, viewport: 300))
        _ = k.settled(heldTop: nil)
        for (id, top) in [("h", 700.0), ("e", 400)] { _ = k.rowMoved(id, top: top); _ = k.rowAppeared(id) }
        scroll(&k, to: 250, content: 1000)
        #expect(k.held == Keeper.Held(id: "e", top: 150))
        #expect(k.rowMoved("d", top: 300) == .none)
        #expect(k.held?.id == "e")
        #expect(k.rowAppeared("d") == .none)
        #expect(k.held == Keeper.Held(id: "d", top: 50))
    }

    /// Things looked settled, yet the list was not done: a row of older messages laid out only now, where the reader's row
    /// was, is not what they read. Nobody scrolled.
    @Test func rowLaidOutLateDoesNotTakeThePlaceOfTheOneBeingRead() {
        var k = keeper(rows: ten, at: 250)
        _ = k.rowsChanged(["x", "y"] + ten)
        #expect(k.settled(heldTop: 300) == .none)
        _ = k.rowMoved("y", top: 260)
        _ = k.rowAppeared("y")
        #expect(k.held == Keeper.Held(id: "d", top: 50))
        #expect(k.unsettled, "where the row went is still to be found out")
        #expect(k.settled(heldTop: 500) == .to(450))
    }

    /// The row says where it went before the list's height shows the older messages. Going as far as the old height lets
    /// would lose sight of the row, and the growth would then be added on top.
    @Test func olderMessagesDoNotSendTheViewToTheOldEndFirst() {
        var k = keeper(rows: ten, at: 250)
        _ = k.rowsChanged((0..<20).map { "x\($0)" } + ten)
        #expect(k.rowMoved("d", top: 2300) == .none)
        #expect(k.scrolled(to: G(offset: 250, content: 3000, viewport: 300)) == .to(2250))
    }

    /// The same while the hand is on the wheel: the one correction due then waits for the growth, and is made once.
    @Test func olderMessagesInTheMiddleOfAScrollWaitForTheGrowthToo() {
        var k = keeper(rows: ten, at: 250)
        _ = k.readerScrolls(true)
        _ = k.rowsChanged((0..<20).map { "x\($0)" } + ten)
        #expect(k.rowMoved("x3", top: 300) == .none)
        _ = k.rowAppeared("x3")
        #expect(k.rowMoved("d", top: 2300) == .none)
        #expect(k.scrolled(to: G(offset: 250, content: 3000, viewport: 300)) == .to(2250))
        #expect(k.held?.id == "d")
        _ = k.scrolled(to: G(offset: 2250, content: 3000, viewport: 300))
        // The hand leads again.
        #expect(k.scrolled(to: G(offset: 2200, content: 3000, viewport: 300)) == .none)
        #expect(k.held == Keeper.Held(id: "d", top: 100))
    }

    /// The hand lets go between the older messages coming and the list growing: what is laid out then is no choice of
    /// the reader's, whether or not their row has said where it went.
    @Test(arguments: [false, true])
    func handLiftedBeforeTheGrowthKeepsTheRow(rowReported: Bool) {
        var k = keeper(rows: ten, at: 400)
        _ = k.readerScrolls(true)
        _ = k.scrolled(to: G(offset: 250, content: 1000, viewport: 300))
        _ = k.rowsChanged((0..<20).map { "x\($0)" } + ten)
        _ = k.rowMoved("x3", top: 300)
        _ = k.rowAppeared("x3")
        if rowReported { _ = k.rowMoved("d", top: 2300) }
        #expect(k.readerScrolls(false) == .none)
        #expect(k.held == Keeper.Held(id: "d", top: 50))
        #expect(k.unsettled)
        #expect(k.scrolled(to: G(offset: 250, content: 3000, viewport: 300)) == .to(2250))
        _ = k.scrolled(to: G(offset: 2250, content: 3000, viewport: 300))
        #expect(k.settled(heldTop: 2300) == .none)
        // Made up for: the next scroll chooses as ever.
        scroll(&k, to: 2100, content: 3000)
        #expect(k.held == Keeper.Held(id: "d", top: 200))
    }

    /// The window got so low that the row being read is under its edge: the list would not keep it laid out there.
    @Test func lowerWindowHoldsARowThatIsStillInView() {
        var k = Keeper()
        _ = k.rowsChanged(["a", "tall", "c", "d"])
        _ = k.scrolled(to: G(offset: 1000, content: 1400, viewport: 400))
        _ = k.settled(heldTop: nil)
        for (id, top) in [("a", 0.0), ("tall", 100), ("c", 800), ("d", 900)] { _ = k.rowMoved(id, top: top); _ = k.rowAppeared(id) }
        scroll(&k, to: 450, content: 1400, viewport: 400)
        #expect(k.held == Keeper.Held(id: "c", top: 350))
        _ = k.scrolled(to: G(offset: 450, content: 1400, viewport: 300))
        #expect(k.held == Keeper.Held(id: "tall", top: -350))
    }

    @Test func deletedRowHandsOverToANeighbour() {
        var k = keeper(rows: ten, at: 250)
        #expect(k.rowsChanged(ten.filter { $0 != "d" }) == .none)
        #expect(k.held?.id == "e")
    }

    @Test func droppedHistoryGoesToTheEnd() {
        var k = keeper(rows: ten, at: 250)
        #expect(k.rowsChanged(["new"]) == .toEnd)
        #expect(k.followsEnd)
    }

    /// What is left only said where it is and was never on show: there is no neighbour to stay with.
    @Test func droppedHistoryGoesToTheEndWhenNothingLeftIsOnShow() {
        var k = keeper(rows: ten, at: 250)
        _ = k.rowMoved("new", top: 260)
        #expect(k.rowsChanged(["new"]) == .toEnd)
        #expect(k.followsEnd)
    }

    @Test func givesUpOnAListThatNeverAgrees() {
        var k = keeper(rows: ten, at: 700)
        _ = k.scrolled(to: G(offset: 700, content: 1100, viewport: 300))
        var moves = 0
        while k.unsettled, moves < 20 { _ = k.settled(heldTop: nil); moves += 1 }
        #expect(moves < 8)
    }
}

import AppKit
import Foundation
import Network
import UserNotifications
import Observation
import ElemelekCore
import MatrixRustSDK

struct RoomEntry: Identifiable, Hashable {
    let id: String
    var name: String
    var avatarURL: String?
    var isDirect: Bool
    var isSpace = false
    var notifications: UInt64 = 0
    var highlights: UInt64 = 0
    var markedUnread = false
    /// Unread messages and mentions counted locally, for rooms whose push rules stay quiet.
    var unreadMessages: UInt64 = 0
    var mentions: UInt64 = 0
    var invited = false
    var inviter: String?
    var hasUnread: Bool { notifications > 0 || highlights > 0 || markedUnread || unreadMessages > 0 }
    var mentioned: Bool { highlights > 0 || mentions > 0 }
}

final class RoomInfoSink: RoomInfoListener, @unchecked Sendable {
    let onInfo: @Sendable (RoomInfo) -> Void
    init(_ f: @escaping @Sendable (RoomInfo) -> Void) { onInfo = f }
    func call(roomInfo: RoomInfo) { onInfo(roomInfo) }
}

final class RoomsListener: RoomListEntriesListener, @unchecked Sendable {
    let onUpdate: @Sendable ([RoomListEntriesUpdate]) -> Void
    init(_ f: @escaping @Sendable ([RoomListEntriesUpdate]) -> Void) { onUpdate = f }
    func onUpdate(roomEntriesUpdate: [RoomListEntriesUpdate]) { onUpdate(roomEntriesUpdate) }
}

@MainActor @Observable
final class AppModel {
    enum State: Equatable { case starting, loggedOut, syncing, failed(String) }
    var state: State = .starting
    private var startInFlight = false
    var error: String?
    var rooms: [RoomEntry] = []
    /// Your own picture on the homeserver.
    var myAvatar: String?
    var selectedRoomID: String?
    var timeline: TimelineModel?
    var thread: TimelineModel?
    var sidePanel: SidePanel = .none
    var threads: [ThreadEntry] = []
    var lightbox: Lightbox?
    var indexDone = 0
    var indexTotal = 0
    var currentRoom: Room?
    var rawThreads: [ThreadListItem] = []
    var threadService: ThreadListService?
    var threadHandle: TaskHandle?
    var threadPageHandle: TaskHandle?
    var threadDiffSink: AsyncStream<(gen: Int, updates: [ThreadListUpdate])>.Continuation?
    var threadListGeneration = 0
    var threadPaginating = false
    var indexTask: Task<Void, Never>?
    var indexStarted = false

    /// Manual text zoom (Cmd+/Cmd−/Cmd0); every font size multiplies by it.
    var zoom: Double = TextZoom.stored() {
        didSet { UserDefaults.standard.set(zoom, forKey: TextZoom.key) }
    }

    func zoomIn() { zoom = TextZoom.zoomIn(zoom) }
    func zoomOut() { zoom = TextZoom.zoomOut(zoom) }
    func resetZoom() { zoom = TextZoom.default }

    var verified = true
    var verification: VerificationFlow = .idle
    var verifyController: SessionVerificationController?
    var verifyDelegate: VerifyDelegate?
    var recoveryMessage: String?
    var searchHits: [SearchHit] = []
    var rawHits: [SearchServiceResult] = []
    var searchService: SearchService?
    var searchHandle: TaskHandle?
    var searchDiffSink: AsyncStream<(gen: Int, updates: [SearchServiceResultsUpdate])>.Continuation?
    var searchGeneration = 0
    var searchActive = false

    var client: Client?
    var syncService: SyncService?
    var roomListService: RoomListService?
    var roomList: RoomList?
    var roomObjects: [Room] = []
    var roomDiffSink: AsyncStream<(gen: Int, updates: [RoomListEntriesUpdate])>.Continuation?
    var roomListGeneration = 0
    /// Display names of the people typing in the open room (not you).
    var typingNames: [String] = []
    var typingHandle: TaskHandle?
    var typingSent: Date?
    var notifiedCounts: [String: UInt64] = [:]
    var notifDelegate: NotificationDelegate?
    var roomInfos: [String: RoomInfo] = [:]
    var infoHandles: [String: TaskHandle] = [:]
    var handles: [Any] = []
    var syncRecovery = SyncRecovery()
    var syncStateHandles: [TaskHandle] = []
    /// The last start/stop/restart asked of `SyncService`; the next one cancels it and waits for it to finish, so
    /// the SDK sees them in the order they were asked (a wake's start never lands before the sleep's stop).
    var syncLifecycleTask: Task<Void, Never>?
    /// Whether `syncLifecycleTask` is a restart (which sync running again makes moot) rather than a stop.
    var syncLifecycleRestarts = false
    var syncSteadyTask: Task<Void, Never>?
    var syncWakeTask: Task<Void, Never>?
    /// Bumped on every setup and teardown; a state callback from an older generation is dropped.
    var syncGeneration = 0
    var syncObservers: [NSObjectProtocol] = []
    var pathMonitor: NWPathMonitor?

    var baseDir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Elemelek", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    var sessions: SessionStore { SessionStore(legacyFile: baseDir.appendingPathComponent("session.json")) }

    /// The stores belong to one device of one account; a new login makes a new device, so they start empty.
    func wipeStores() {
        IndexedRooms().clear()
        for p in ["data", "cache", "search"] { try? FileManager.default.removeItem(at: baseDir.appendingPathComponent(p)) }
    }

    func makeBuilder() -> ClientBuilder {
        ClientBuilder()
            .sessionPaths(dataPath: baseDir.appendingPathComponent("data").path,
                          cachePath: baseDir.appendingPathComponent("cache").path)
            .withSearchIndexStore(path: baseDir.appendingPathComponent("search").path, password: nil)
            .setSessionDelegate(sessionDelegate: KeychainSessionDelegate(store: sessions))
            .slidingSyncVersionBuilder(versionBuilder: .discoverNative)
            .threadsEnabled(enabled: true, threadSubscriptions: false)
            // Fetch a missing room key from the backup when a message fails to decrypt; the timeline then redraws it.
            .backupDownloadStrategy(backupDownloadStrategy: .afterDecryptionFailure)
            .autoEnableBackups(autoEnableBackups: true)
    }

    func start() async {
        // WindowGroup re-runs `.task` when a closed window is reopened or a new window is created; never build a
        // second Client against the same SQLite stores.
        guard state == .starting, client == nil, !startInFlight else { return }
        startInFlight = true
        defer { startInFlight = false }
        guard let s = sessions.load() else { state = .loggedOut; return }
        do {
            let c = try await makeBuilder().homeserverUrl(url: s.homeserverUrl).build()
            try await c.restoreSession(session: Session(accessToken: s.accessToken, refreshToken: s.refreshToken,
                userId: s.userId, deviceId: s.deviceId, homeserverUrl: s.homeserverUrl,
                oauthData: nil, slidingSyncVersion: .native))
            await begin(c, fromLogin: false)
        } catch {
            Log.session.error("restore session failed: \(error.localizedDescription, privacy: .public)")
            self.error = "\(error)"
            state = .failed("\(error)")
        }
    }

    func retryStart() async {
        guard case .failed = state else { return }
        error = nil
        state = .starting
        await start()
    }

    func login(server: String, user: String, password: String) async {
        error = nil
        wipeStores()
        do {
            let c = try await makeBuilder().serverNameOrHomeserverUrl(serverNameOrUrl: server).build()
            try await c.login(username: user, password: password, initialDeviceName: "Elemelek", deviceId: nil)
            let s = try c.session()
            let stored = StoredSession(accessToken: s.accessToken, refreshToken: s.refreshToken,
                userId: s.userId, deviceId: s.deviceId, homeserverUrl: s.homeserverUrl)
            if !sessions.save(stored) { Log.session.error("could not save the session to the Keychain") }
            await begin(c, fromLogin: true)
        } catch {
            self.error = "\(error)"
        }
    }

    func begin(_ c: Client, fromLogin: Bool = false) async {
        client = c
        AvatarStore.shared.client = c
        Task { myAvatar = await Log.session.attempt("load own avatar") { try await c.avatarUrl() } ?? nil }
        do {
            let sync = try await c.syncService().finish()
            syncService = sync
            let service = sync.roomListService()
            roomListService = service
            let list = try await service.allRooms()
            roomList = list
            roomListGeneration += 1
            let roomGen = roomListGeneration
            roomDiffSink?.finish()
            let (roomStream, roomSink) = AsyncStream.makeStream(of: (gen: Int, updates: [RoomListEntriesUpdate]).self)
            roomDiffSink = roomSink
            Task { [weak self] in
                for await batch in roomStream {
                    guard let self, batch.gen == self.roomListGeneration else { continue }
                    self.apply(batch.updates)
                }
            }
            let listener = RoomsListener { updates in
                roomSink.yield((roomGen, updates))
            }
            let res = list.entriesWithDynamicAdapters(pageSize: 200, listener: listener)
            _ = res.controller().setFilter(kind: .all(filters: [.nonLeft]))
            handles.append(res)
            setUpSyncLifecycle(sync: sync, roomListService: service)
            await sync.start()
            verified = c.encryption().verificationState() == .verified
            handles.append(c.encryption().verificationStateListener(listener: VerifyStateListener { [weak self] status in
                Task { @MainActor in self?.verified = status == .verified }
            }))
            state = .syncing
            setUpNotifications()
        } catch {
            Log.session.error("begin sync failed: \(error.localizedDescription, privacy: .public)")
            tearDownSyncLifecycle()
            handles = []
            client = nil; syncService = nil; roomListService = nil; roomList = nil
            AvatarStore.shared.client = nil
            self.error = "\(error)"
            state = fromLogin ? .loggedOut : .failed("\(error)")
        }
    }

    func recover(_ key: String) async {
        guard let client else { return }
        recoveryMessage = nil
        do {
            try await client.encryption().recover(recoveryKey: key.trimmingCharacters(in: .whitespacesAndNewlines))
            verified = client.encryption().verificationState() == .verified
            recoveryMessage = verified ? nil : String(localized: "Recovery key accepted; waiting for sync to finish.")
        } catch { recoveryMessage = "\(error)" }
    }

    func logout() async {
        tearDownSyncLifecycle()
        roomListGeneration += 1; roomDiffSink?.finish(); roomDiffSink = nil
        resetThreadList()
        searchGeneration += 1; searchDiffSink?.finish(); searchDiffSink = nil; searchActive = false
        await Log.session.attempt("logout") { try await client?.logout() }
        sessions.clear()
        await syncService?.stop()
        indexTask?.cancel(); indexTask = nil; indexStarted = false; indexDone = 0; indexTotal = 0
        infoHandles.values.forEach { $0.cancel() }; infoHandles = [:]; roomInfos = [:]
        typingHandle?.cancel(); typingHandle = nil; typingNames = []; typingSent = nil
        threadHandle?.cancel(); threadHandle = nil
        threadPageHandle?.cancel(); threadPageHandle = nil
        threadService = nil; rawThreads = []; threads = []
        searchHandle?.cancel(); searchHandle = nil; searchService = nil; rawHits = []; searchHits = []
        verifyController?.setDelegate(delegate: nil); verifyController = nil; verifyDelegate = nil; verification = .idle
        handles = []; notifiedCounts = [:]; myAvatar = nil; error = nil; recoveryMessage = nil
        NSApp.dockTile.badgeLabel = nil
        PasteRouter.current = nil
        AvatarStore.shared.clear()
        client = nil; syncService = nil; roomListService = nil; roomList = nil; currentRoom = nil
        roomObjects = []; rooms = []; timeline = nil; thread = nil; selectedRoomID = nil
        sidePanel = .none; lightbox = nil
        wipeStores()
        state = .loggedOut
    }


    func apply(_ updates: [RoomListEntriesUpdate]) {
        let out = roomObjects.apply(updates.map { u -> ListDiff<Room> in
            switch u {
            case .append(let v): .append(v)
            case .clear: .clear
            case .pushFront(let v): .pushFront(v)
            case .pushBack(let v): .pushBack(v)
            case .popFront: .popFront
            case .popBack: .popBack
            case .insert(let i, let v): .insert(Int(i), v)
            case .set(let i, let v): .set(Int(i), v)
            case .remove(let i): .remove(Int(i))
            case .truncate(let n): .truncate(Int(n))
            case .reset(let v): .reset(v)
            }
        })
        if out.outOfRange > 0 {
            Log.sync.fault("room list diff out of range (\(out.outOfRange, privacy: .public))")
        }
        let activeIDs = Set(roomObjects.map { $0.id() })
        for staleID in infoHandles.keys where !activeIDs.contains(staleID) {
            infoHandles.removeValue(forKey: staleID)?.cancel()
            roomInfos.removeValue(forKey: staleID)
        }
        for r in roomObjects where infoHandles[r.id()] == nil {
            let id = r.id()
            infoHandles[id] = r.subscribeToRoomInfoUpdates(listener: RoomInfoSink { [weak self] info in
                Task { @MainActor in
                    guard let self, self.infoHandles[id] != nil else { return }
                    self.roomInfos[id] = info
                    self.rebuildRooms()
                }
            })
            Task { [weak self] in
                if let info = await Log.sync.attempt("load room info", { try await r.roomInfo() }) {
                    guard let self, self.infoHandles[id] != nil else { return }
                    self.roomInfos[id] = info
                    self.rebuildRooms()
                }
            }
        }
        rebuildRooms()
        if !indexStarted, !roomObjects.isEmpty {
            indexStarted = true
            startIndexing()
        }
    }

    func rebuildRooms() {
        rooms = roomObjects.map { r in
            let id = r.id()
            let i = roomInfos[id]
            return RoomEntry(id: id, name: r.displayName() ?? i?.displayName ?? id, avatarURL: i?.avatarUrl, isDirect: i?.isDirect ?? false,
                             isSpace: i?.isSpace ?? false, notifications: i?.notificationCount ?? 0,
                             highlights: i?.highlightCount ?? 0, markedUnread: i?.isMarkedUnread ?? false,
                             unreadMessages: i?.numUnreadMessages ?? 0, mentions: i?.numUnreadMentions ?? 0,
                             invited: i?.membership == .invited,
                             inviter: i?.inviter.map { $0.displayName ?? $0.userId })
        }
        notifyAboutNew()
        let total = rooms.filter { !$0.isSpace && !$0.invited }.reduce(0) { $0 + Int($1.notifications) }
        NSApp.dockTile.badgeLabel = total > 0 ? "\(total)" : nil
    }



    // MARK: Rooms and threads

    /// Bumped by every `select` and `openThread`; a call that finds it moved on was overtaken and drops its result.
    var roomOpening = 0
    var threadOpening = 0

    func select(_ id: String?) async {
        roomOpening += 1
        let mine = roomOpening
        selectedRoomID = id
        timeline = nil; thread = nil; sidePanel = .none; typingHandle = nil; typingNames = []
        resetThreadList()
        // The old room's rows and pictures are gone now; hand the freed pages back instead of keeping them.
        malloc_zone_pressure_relief(nil, 0)
        Task { await subscribeToOpenRoom() }
        guard let id, let client else { return }
        // A room the list has not shown yet (a notification clicked at launch, a room just joined) is still a room.
        guard let room = roomObjects.first(where: { $0.id() == id }) ?? (try? client.getRoom(roomId: id)) else {
            Log.timeline.error("open room failed: not in the room list yet")
            return
        }
        currentRoom = room
        typingSent = nil
        watchTyping(room)
        do {
            let t = try await room.timelineWithConfiguration(configuration: TimelineConfiguration(
                focus: .live(hideThreadedEvents: true), filter: .all, internalIdPrefix: nil,
                dateDividerMode: .daily, trackReadReceipts: .allEvents, reportUtds: false))
            // A room was picked again while this one was opening (even the same one): the later pick wins.
            guard roomOpening == mine else { return }
            let m = TimelineModel(timeline: t, client: client, roomID: id)
            timeline = m
            await m.start()
            guard timeline === m else { return }
            m.markRead(force: true)
            // The SDK often leaves a root's thread summary empty; the thread list knows the counts.
            Task { [weak self] in
                guard let self, self.roomOpening == mine else { return }
                await self.startThreadList(room, allPages: true)
            }
        } catch {
            Log.timeline.error("open room failed: \(error.localizedDescription, privacy: .public)")
            if roomOpening == mine { self.error = "\(error)" }
        }
    }

    /// Only a subscribed room gets every new event from sync. The room list asks for one event per room per
    /// response; when more arrive at once the answer is "limited" and the SDK drops the room's loaded timeline,
    /// keeping only the newest event with a gap before it — the open room would lose messages. So the open room
    /// is subscribed (twenty events per response, like Element X does), and the one left behind is not:
    /// `setRoomSubscriptions` sets the subscriptions to exactly these rooms, removing the others (matrix-sdk
    /// `SlidingSync::set_room_subscriptions`), so an empty list unsubscribes all.
    func subscribeToOpenRoom() async {
        guard let service = roomListService else { return }
        var wanted = selectedRoomID
        // Two quick picks can finish out of order; repeat until the call that landed last is for the room now open.
        for _ in 0..<5 {
            do {
                try await service.setRoomSubscriptions(roomIds: wanted.map { [$0] } ?? [])
                Log.sync.debug("room subscription set (\(wanted == nil ? 0 : 1, privacy: .public) rooms)")
            } catch {
                Log.sync.error("room subscription failed: \(error.localizedDescription, privacy: .public)")
                return
            }
            if selectedRoomID == wanted { return }
            wanted = selectedRoomID
        }
    }
}

enum SidePanel: Equatable {
    case none, threads, thread(String)
}

struct Lightbox {
    let row: TimelineRow
    let model: TimelineModel
}

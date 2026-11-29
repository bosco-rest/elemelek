import AppKit
import ElemelekCore
import MatrixRustSDK
import Network

final class SyncStateListener: SyncServiceStateObserver, @unchecked Sendable {
    let onState: @Sendable (SyncServiceState) -> Void
    init(_ f: @escaping @Sendable (SyncServiceState) -> Void) { onState = f }
    func onUpdate(state: SyncServiceState) { onState(state) }
}

final class RoomListStateSink: RoomListServiceStateListener, @unchecked Sendable {
    let onState: @Sendable (RoomListServiceState) -> Void
    init(_ f: @escaping @Sendable (RoomListServiceState) -> Void) { onState = f }
    func onUpdate(state: RoomListServiceState) { onState(state) }
}

extension SyncRecovery.State {
    init(_ state: SyncServiceState) {
        switch state {
        case .idle: self = .idle
        case .running: self = .running
        case .offline: self = .offline
        case .error: self = .error
        case .terminated: self = .terminated
        }
    }
}

extension AppModel {
    /// Observes sync service state, room-list state, macOS sleep/wake, and network path changes so sliding sync
    /// (both room-list and encryption loops) recovers automatically instead of stopping silently until restart.
    func setUpSyncLifecycle(sync: SyncService, roomListService: RoomListService) {
        tearDownSyncLifecycle()
        let gen = syncGeneration

        syncStateHandles = [
            sync.state(listener: SyncStateListener { [weak self] state in
                Task { @MainActor in
                    guard let self, self.syncGeneration == gen else { return }
                    self.handleSyncState(SyncRecovery.State(state))
                }
            }),
            roomListService.state(listener: RoomListStateSink { state in
                Task { @MainActor in Self.logRoomListState(state) }
            }),
        ]

        let ws = NSWorkspace.shared.notificationCenter
        syncObservers = [
            ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleWillSleep() }
            },
            ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleDidWake() }
            },
        ]

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.syncGeneration == gen else { return }
                if satisfied { self.handleNetworkSatisfied() } else { self.handleNetworkUnsatisfied() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "rest.bosco.elemelek.network"))
        pathMonitor = monitor
    }

    func tearDownSyncLifecycle() {
        syncGeneration += 1
        syncLifecycleTask?.cancel()
        syncLifecycleTask = nil
        syncSteadyTask?.cancel()
        syncSteadyTask = nil
        syncWakeTask?.cancel()
        syncWakeTask = nil
        syncStateHandles.forEach { $0.cancel() }
        syncStateHandles = []
        let ws = NSWorkspace.shared.notificationCenter
        syncObservers.forEach { ws.removeObserver($0) }
        syncObservers = []
        pathMonitor?.cancel()
        pathMonitor = nil
        syncRecovery = SyncRecovery()
    }

    private func handleSyncState(_ state: SyncRecovery.State) {
        switch state {
        case .error, .terminated:
            Log.sync.error("sync service state: \(state.rawValue, privacy: .public)")
        case .idle, .running, .offline:
            Log.sync.notice("sync service state: \(state.rawValue, privacy: .public)")
        }
        if state != .running {
            syncSteadyTask?.cancel()
            syncSteadyTask = nil
        }
        perform(syncRecovery.syncStateChanged(state))
    }

    private static func logRoomListState(_ state: RoomListServiceState) {
        let label = switch state {
        case .initial: "initial"
        case .settingUp: "settingUp"
        case .recovering: "recovering"
        case .running: "running"
        case .error: "error"
        case .terminated: "terminated"
        }
        switch state {
        case .error, .terminated:
            Log.sync.error("room list state: \(label, privacy: .public)")
        default:
            Log.sync.notice("room list state: \(label, privacy: .public)")
        }
    }

    private func handleWillSleep() {
        Log.sync.notice("system going to sleep; stopping sync")
        perform(syncRecovery.willSleep())
    }

    private func handleDidWake() {
        Log.sync.notice("system woke up; restarting sync")
        perform(syncRecovery.didWake())
        syncWakeTask?.cancel()
        syncWakeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(SyncRecovery.wakeGraceMilliseconds))
            guard !Task.isCancelled else { return }
            self?.syncRecovery.wakeSettled()
        }
    }

    private func handleNetworkUnsatisfied() {
        if syncRecovery.networkUp { Log.sync.notice("network path unsatisfied") }
        syncRecovery.networkUnsatisfied()
    }

    private func handleNetworkSatisfied() {
        let wasDown = !syncRecovery.networkUp
        let action = syncRecovery.networkSatisfied()
        // A send can fail and disable its room's queue while sync never leaves `running` (a short drop the long
        // poll outlasts), so the queues come back with the network, not only with a sync restart.
        if wasDown { enableSendQueues() }
        if action != .none {
            Log.sync.notice("network path satisfied while sync is \(self.syncRecovery.state.rawValue, privacy: .public); restarting sync")
        }
        perform(action)
    }

    /// The SDK disables a room's send queue after a recoverable send error (no network, a server hiccup) and
    /// leaves it disabled; without this, a message written during an outage would stay unsent after sync is back.
    private func enableSendQueues() {
        guard let client else { return }
        Task { await client.enableAllSendQueues(enable: true) }
    }

    /// Runs `body` after the previous lifecycle call has finished, cancelling it first: an FFI call already under
    /// way cannot be cancelled, so waiting for it keeps the SDK seeing start, stop and expiry in the order asked.
    private func enqueueLifecycle(restart: Bool, _ body: @escaping @MainActor (SyncService) async -> Void) {
        guard let sync = syncService else { return }
        let previous = syncLifecycleTask
        previous?.cancel()
        syncLifecycleRestarts = restart
        syncLifecycleTask = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self, self.syncService === sync else { return }
            await body(sync)
        }
    }

    private func perform(_ action: SyncRecovery.Action) {
        switch action {
        case .none:
            break
        case .stop:
            enqueueLifecycle(restart: false) { sync in await sync.stop() }
        case .resubscribe:
            // A restart still waiting must not expire the sessions of a sync that is running again. Only a
            // restart: a stop queued for sleep behind the start that got here must still run.
            if syncLifecycleRestarts { syncLifecycleTask?.cancel() }
            // The open room's subscription lives in the sliding sync instance and survives a restart, but the
            // call that set it may have failed while sync was down.
            if selectedRoomID != nil {
                Task { await subscribeToOpenRoom() }
            }
            enableSendQueues()
            syncSteadyTask?.cancel()
            syncSteadyTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(SyncRecovery.steadyAfterMilliseconds))
                guard !Task.isCancelled, let self else { return }
                if self.syncRecovery.consecutiveFailures > 0 {
                    Log.sync.notice("sync stayed running; forgetting \(self.syncRecovery.consecutiveFailures, privacy: .public) failures")
                }
                self.syncRecovery.runningSteadily()
            }
        case .restart(let delayMs, let expireSessions):
            Log.sync.notice("scheduling sync restart in \(delayMs, privacy: .public)ms (expireSessions: \(expireSessions, privacy: .public))")
            enqueueLifecycle(restart: true) { [weak self] sync in
                if delayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard !Task.isCancelled else { return }
                }
                if expireSessions {
                    Log.sync.notice("expiring sliding sync sessions before restart")
                    // Not cancellable once under way: it stops sync, expires, and leaves sync stopped.
                    await sync.expireSessions()
                    self?.syncRecovery.sessionsExpired()
                    // Overtaken while expiring: whatever was asked next (another restart, a stop) decides.
                    guard !Task.isCancelled else { return }
                }
                await sync.start()
            }
        }
    }
}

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
        syncRecovery = SyncRecovery()

        syncStateHandles = [
            sync.state(listener: SyncStateListener { [weak self] state in
                Task { @MainActor in self?.handleSyncState(SyncRecovery.State(state)) }
            }),
            roomListService.state(listener: RoomListStateSink { [weak self] state in
                Task { @MainActor in self?.handleRoomListState(state) }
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
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.handleNetworkSatisfied() }
        }
        monitor.start(queue: DispatchQueue(label: "rest.bosco.elemelek.network"))
        pathMonitor = monitor
    }

    func tearDownSyncLifecycle() {
        syncRestartTask?.cancel()
        syncRestartTask = nil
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
        perform(syncRecovery.syncStateChanged(state))
    }

    private func handleRoomListState(_ state: RoomListServiceState) {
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
    }

    private func handleNetworkSatisfied() {
        let action = syncRecovery.networkSatisfied()
        if action != .none {
            Log.sync.notice("network path satisfied while sync is \(self.syncRecovery.state.rawValue, privacy: .public); restarting sync")
        }
        perform(action)
    }

    private func perform(_ action: SyncRecovery.Action) {
        switch action {
        case .none:
            break
        case .stop:
            syncRestartTask?.cancel()
            syncRestartTask = nil
            guard let sync = syncService else { return }
            Task { await sync.stop() }
        case .resubscribe:
            // A restart still waiting must not expire the sessions of a sync that is running again.
            syncRestartTask?.cancel()
            syncRestartTask = nil
            // Sync came back on its own (or a restart landed). The open room's subscription lives in the sliding
            // sync instance and survives a restart, but the call that set it may have failed while sync was down.
            if selectedRoomID != nil {
                Task { await subscribeToOpenRoom() }
            }
        case .restartNow:
            syncRestartTask?.cancel()
            syncRestartTask = nil
            guard let sync = syncService else { return }
            // Reaching `.running` resubscribes the open room (see `.resubscribe`).
            syncRestartTask = Task { await sync.start() }
        case .restart(let delayMs, let expireSessions):
            syncRestartTask?.cancel()
            guard let sync = syncService else { return }
            Log.sync.notice("scheduling sync restart in \(delayMs, privacy: .public)ms (expireSessions: \(expireSessions, privacy: .public))")
            syncRestartTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, self?.syncService === sync else { return }
                if expireSessions {
                    Log.sync.notice("expiring sliding sync sessions before restart")
                    await sync.expireSessions()
                    guard !Task.isCancelled, self?.syncService === sync else { return }
                }
                await sync.start()
            }
        }
    }
}

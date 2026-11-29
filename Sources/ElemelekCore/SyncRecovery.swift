/// Decides how the sync service should recover after state changes, macOS sleep/wake, and network changes.
///
/// Without explicit recovery, `SyncService` stops on an unhandled error or termination and never resumes until
/// the app restarts. This reducer keeps backoff, session-expiration escalation, sleep suppression, and
/// open-room resubscription deterministic and testable without the SDK.
public struct SyncRecovery: Equatable, Sendable {
    /// Mirrors `MatrixRustSDK.SyncServiceState`.
    public enum State: String, Equatable, Sendable {
        case idle, running, offline, error, terminated
    }

    /// What the app should do in response to a lifecycle event.
    public enum Action: Equatable, Sendable {
        /// Nothing to do.
        case none
        /// Start syncing after `afterMilliseconds` (0: now), replacing any restart still waiting; when
        /// `expireSessions` is true, expire sliding sync sessions first so a stuck server-side position is cleared,
        /// then report it with `sessionsExpired()`.
        case restart(afterMilliseconds: Int, expireSessions: Bool)
        /// Stop syncing cleanly (e.g., before system sleep).
        case stop
        /// Sync just entered `.running`: re-apply what an earlier call may have failed to set while sync was down
        /// (the open room's subscription, the send queues), and call `runningSteadily()` once it has stayed
        /// running for `steadyAfterMilliseconds`.
        case resubscribe
    }

    /// Expire sliding sync sessions every N consecutive failures with the network up, to recover from a stuck
    /// server-side session. Failures while the network is down say nothing about the session, and an expiry run
    /// then would only throw away the saved position the reconnect could resume from.
    public static let expireEveryFailures = 3
    /// Maximum backoff delay between automatic restart attempts, in milliseconds.
    public static let maxDelayMilliseconds = 30_000
    /// The SDK reports `running` as soon as its loops are spawned, before any request has succeeded; a sync that
    /// fails on its first request goes restart → running → error. Only a run this long counts as recovered, so
    /// the backoff and the session expiry keep growing across such cycles. Longer than one long-poll request.
    public static let steadyAfterMilliseconds = 60_000

    public private(set) var state: State = .idle
    public private(set) var consecutiveFailures = 0
    /// Failures counted towards session expiry: only those while the network was up.
    public private(set) var reachableFailures = 0
    /// What the network path monitor last reported; assumed up until it says otherwise.
    public private(set) var networkUp = true
    /// Just woken: the path monitor can still call the network satisfied before Wi-Fi is really back, so failures
    /// do not count towards expiry until `wakeSettled()` (after `wakeGraceMilliseconds`) or a steady run.
    public private(set) var wakeGrace = false
    public static let wakeGraceMilliseconds = 30_000
    public private(set) var sleeping = false
    /// A session expiry was asked for and has not run yet: the next restart, however it comes, carries it.
    public private(set) var expiryDue = false

    public init() {}

    /// Records a new state from `SyncService` and returns the action to take.
    public mutating func syncStateChanged(_ next: State) -> Action {
        let previous = state
        state = next
        switch next {
        case .running:
            return previous != .running ? .resubscribe : .none
        case .error, .terminated:
            guard !sleeping else { return .none }
            consecutiveFailures += 1
            let shift = min(consecutiveFailures - 1, 5)
            let delay = min(Self.maxDelayMilliseconds, 1_000 << shift)
            if networkUp, !wakeGrace {
                reachableFailures += 1
                if reachableFailures % Self.expireEveryFailures == 0 { expiryDue = true }
            }
            return .restart(afterMilliseconds: delay, expireSessions: expiryDue)
        case .offline, .idle:
            return .none
        }
    }

    /// Sync has stayed running for `steadyAfterMilliseconds`: it has recovered, forget the failures.
    public mutating func runningSteadily() {
        guard state == .running else { return }
        consecutiveFailures = 0
        reachableFailures = 0
        wakeGrace = false
        expiryDue = false
    }

    /// The app expired the sliding sync sessions it was asked to.
    public mutating func sessionsExpired() {
        expiryDue = false
    }

    /// Called when the Mac is about to sleep.
    public mutating func willSleep() -> Action {
        guard !sleeping else { return .none }
        sleeping = true
        return .stop
    }

    /// Called when the Mac wakes from sleep. The failures before sleep say nothing about the network after it.
    public mutating func didWake() -> Action {
        sleeping = false
        consecutiveFailures = 0
        reachableFailures = 0
        wakeGrace = true
        return .restart(afterMilliseconds: 0, expireSessions: expiryDue)
    }

    /// The grace after waking is over: failures count towards expiry again.
    public mutating func wakeSettled() {
        wakeGrace = false
    }

    /// Called when the network path stops being satisfied: failures from now on do not count towards expiry.
    public mutating func networkUnsatisfied() {
        networkUp = false
    }

    /// Called when the network path is satisfied (e.g., Wi-Fi or VPN reconnects): a failed sync need not wait out
    /// its backoff, but an expiry already due still runs.
    public mutating func networkSatisfied() -> Action {
        networkUp = true
        guard !sleeping else { return .none }
        switch state {
        case .offline, .error, .terminated:
            return .restart(afterMilliseconds: 0, expireSessions: expiryDue)
        case .idle, .running:
            return .none
        }
    }
}

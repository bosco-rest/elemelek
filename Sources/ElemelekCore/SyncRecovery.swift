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
        /// Schedule a restart after `afterMilliseconds`; when `expireSessions` is true, expire sliding sync
        /// sessions first so a stuck server-side position is cleared.
        case restart(afterMilliseconds: Int, expireSessions: Bool)
        /// Cancel any pending delayed restart and start syncing immediately.
        case restartNow
        /// Stop syncing cleanly (e.g., before system sleep).
        case stop
        /// Sync just entered `.running`: re-apply the open room subscription in case an earlier call failed.
        case resubscribe
    }

    /// Expire sliding sync sessions every N consecutive failures to recover from a stuck server-side session.
    public static let expireEveryFailures = 3
    /// Maximum backoff delay between automatic restart attempts, in milliseconds.
    public static let maxDelayMilliseconds = 30_000

    public private(set) var state: State = .idle
    public private(set) var consecutiveFailures = 0
    public private(set) var sleeping = false

    public init() {}

    /// Records a new state from `SyncService` and returns the action to take.
    public mutating func syncStateChanged(_ next: State) -> Action {
        let previous = state
        state = next
        switch next {
        case .running:
            consecutiveFailures = 0
            return previous != .running ? .resubscribe : .none
        case .error, .terminated:
            guard !sleeping else { return .none }
            consecutiveFailures += 1
            let shift = min(consecutiveFailures - 1, 5)
            let delay = min(Self.maxDelayMilliseconds, 1_000 << shift)
            let expire = consecutiveFailures % Self.expireEveryFailures == 0
            return .restart(afterMilliseconds: delay, expireSessions: expire)
        case .offline, .idle:
            return .none
        }
    }

    /// Called when the Mac is about to sleep.
    public mutating func willSleep() -> Action {
        guard !sleeping else { return .none }
        sleeping = true
        return .stop
    }

    /// Called when the Mac wakes from sleep.
    public mutating func didWake() -> Action {
        sleeping = false
        consecutiveFailures = 0
        return .restartNow
    }

    /// Called when the network path becomes satisfied (e.g., Wi-Fi or VPN reconnects).
    public mutating func networkSatisfied() -> Action {
        guard !sleeping else { return .none }
        switch state {
        case .offline, .error, .terminated:
            return .restartNow
        case .idle, .running:
            return .none
        }
    }
}

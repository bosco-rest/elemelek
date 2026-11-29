import Testing
@testable import ElemelekCore

@Suite struct SyncRecoveryTests {
    @Test func enteringRunningResubscribesOnce() {
        var r = SyncRecovery()
        #expect(r.syncStateChanged(.running) == .resubscribe)
        // Staying in running does not resubscribe again.
        #expect(r.syncStateChanged(.running) == .none)
    }

    @Test func consecutiveFailuresBackOffAndExpireEveryThird() {
        var r = SyncRecovery()
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 1_000, expireSessions: false))
        #expect(r.syncStateChanged(.terminated) == .restart(afterMilliseconds: 2_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 4_000, expireSessions: true))
        r.sessionsExpired()
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 8_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 16_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 30_000, expireSessions: true))
        r.sessionsExpired()
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 30_000, expireSessions: false))
    }

    /// The SDK says `running` before any request has succeeded, so a sync failing on its first request cycles
    /// restart → running → error; that must still back off and expire sessions.
    @Test func briefRunsBetweenFailuresDoNotResetBackoff() {
        var r = SyncRecovery()
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 1_000, expireSessions: false))
        #expect(r.syncStateChanged(.running) == .resubscribe)
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 2_000, expireSessions: false))
        #expect(r.syncStateChanged(.running) == .resubscribe)
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 4_000, expireSessions: true))
    }

    @Test func aSteadyRunForgetsFailures() {
        var r = SyncRecovery()
        _ = r.syncStateChanged(.error)
        _ = r.syncStateChanged(.error)
        _ = r.syncStateChanged(.running)
        r.runningSteadily()
        #expect(r.consecutiveFailures == 0)
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 1_000, expireSessions: false))
    }

    @Test func steadinessReportedAfterSyncLeftRunningIsIgnored() {
        var r = SyncRecovery()
        _ = r.syncStateChanged(.error)
        _ = r.syncStateChanged(.running)
        _ = r.syncStateChanged(.error)
        r.runningSteadily()
        #expect(r.consecutiveFailures == 2)
    }

    /// A restart that skips its backoff (network back, wake) still carries an expiry that has not run yet.
    @Test func dueExpiryIsKeptUntilItRuns() {
        var r = SyncRecovery()
        _ = r.syncStateChanged(.error)
        _ = r.syncStateChanged(.error)
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 4_000, expireSessions: true))
        #expect(r.networkSatisfied() == .restart(afterMilliseconds: 0, expireSessions: true))
        r.sessionsExpired()
        #expect(r.networkSatisfied() == .restart(afterMilliseconds: 0, expireSessions: false))
    }

    @Test func sleepStopsAndSuppressesTerminationRestartsUntilWake() {
        var r = SyncRecovery()
        _ = r.syncStateChanged(.running)

        #expect(r.willSleep() == .stop)
        // Duplicate sleep notification is a no-op.
        #expect(r.willSleep() == .none)

        // Stopping during sleep emits terminated/idle; must not restart while asleep.
        #expect(r.syncStateChanged(.terminated) == .none)
        #expect(r.syncStateChanged(.idle) == .none)
        #expect(r.networkSatisfied() == .none)

        // Waking restarts immediately and clears failure history.
        #expect(r.didWake() == .restart(afterMilliseconds: 0, expireSessions: false))
        #expect(!r.sleeping)
        #expect(r.consecutiveFailures == 0)
        #expect(r.syncStateChanged(.running) == .resubscribe)
    }

    @Test func failureAfterWakeStartsBackoffFromScratch() {
        var r = SyncRecovery()
        _ = r.syncStateChanged(.error)
        _ = r.syncStateChanged(.error)
        _ = r.willSleep()
        _ = r.didWake()
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 1_000, expireSessions: false))
    }

    @Test func networkRestoredKicksOfflineErrorOrTerminatedSync() {
        var r = SyncRecovery()
        // Initial idle state does not trigger a redundant start.
        #expect(r.networkSatisfied() == .none)

        _ = r.syncStateChanged(.running)
        #expect(r.networkSatisfied() == .none)

        #expect(r.syncStateChanged(.offline) == .none)
        #expect(r.consecutiveFailures == 0)
        #expect(r.networkSatisfied() == .restart(afterMilliseconds: 0, expireSessions: false))

        _ = r.syncStateChanged(.error)
        #expect(r.networkSatisfied() == .restart(afterMilliseconds: 0, expireSessions: false))

        _ = r.syncStateChanged(.terminated)
        #expect(r.networkSatisfied() == .restart(afterMilliseconds: 0, expireSessions: false))
    }

    /// A plain outage must not expire sessions: the reconnect should resume from the saved position.
    @Test func failuresWhileOfflineBackOffButDoNotExpire() {
        var r = SyncRecovery()
        r.networkUnsatisfied()
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 1_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 2_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 4_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 8_000, expireSessions: false))
        #expect(r.networkSatisfied() == .restart(afterMilliseconds: 0, expireSessions: false))
        // Back online, failures count again: the third with the server reachable expires.
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 16_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 30_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 30_000, expireSessions: true))
    }

    /// Right after waking the path monitor may still say "satisfied" before Wi-Fi is back: no expiry then.
    @Test func failuresJustAfterWakeDoNotExpire() {
        var r = SyncRecovery()
        _ = r.willSleep()
        _ = r.didWake()
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 1_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 2_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 4_000, expireSessions: false))
        r.wakeSettled()
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 8_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 16_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 30_000, expireSessions: true))
    }
}

import Testing
@testable import ElemelekCore

@Suite struct SyncRecoveryTests {
    @Test func transitioningToRunningResubscribesAndResetsFailures() {
        var r = SyncRecovery()
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 1_000, expireSessions: false))
        #expect(r.consecutiveFailures == 1)

        #expect(r.syncStateChanged(.running) == .resubscribe)
        #expect(r.consecutiveFailures == 0)

        // Staying in running does not resubscribe again.
        #expect(r.syncStateChanged(.running) == .none)
    }

    @Test func consecutiveFailuresBackOffAndExpireEveryThird() {
        var r = SyncRecovery()
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 1_000, expireSessions: false))
        #expect(r.syncStateChanged(.terminated) == .restart(afterMilliseconds: 2_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 4_000, expireSessions: true))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 8_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 16_000, expireSessions: false))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 30_000, expireSessions: true))
        #expect(r.syncStateChanged(.error) == .restart(afterMilliseconds: 30_000, expireSessions: false))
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
        #expect(r.didWake() == .restartNow)
        #expect(!r.sleeping)
        #expect(r.consecutiveFailures == 0)
    }

    @Test func networkRestoredKicksOfflineErrorOrTerminatedSync() {
        var r = SyncRecovery()
        // Initial idle state does not trigger a redundant start.
        #expect(r.networkSatisfied() == .none)

        _ = r.syncStateChanged(.running)
        #expect(r.networkSatisfied() == .none)

        #expect(r.syncStateChanged(.offline) == .none)
        #expect(r.networkSatisfied() == .restartNow)

        _ = r.syncStateChanged(.error)
        #expect(r.networkSatisfied() == .restartNow)

        _ = r.syncStateChanged(.terminated)
        #expect(r.networkSatisfied() == .restartNow)
    }
}

@Suite struct SyncRecoveryEdgeTests {
    @Test func offlineDoesNotCountAsFailureNorScheduleRestart() {
        var r = SyncRecovery()
        _ = r.syncStateChanged(.running)
        #expect(r.syncStateChanged(.offline) == .none)
        #expect(r.consecutiveFailures == 0)
    }

    @Test func recoveringToRunningAfterSleepResubscribes() {
        var r = SyncRecovery()
        _ = r.syncStateChanged(.running)
        _ = r.willSleep()
        _ = r.syncStateChanged(.idle)
        #expect(r.didWake() == .restartNow)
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
}

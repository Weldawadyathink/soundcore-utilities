import Foundation
import Testing
@testable import Soundcore_Utilities

@MainActor
struct ControlSessionOwnershipTests {
    @Test func coldBackgroundLaunchHasNoIdleDemand() {
        var releases = 0
        let session = ControlSessionOwnership { releases += 1 }
        session.setForegroundActive(false)
        #expect(!session.hasDemand)
        #expect(releases == 0)
    }

    @Test func foregroundSessionReleasesWhenAppLeaves() {
        var releases = 0
        let session = ControlSessionOwnership { releases += 1 }
        session.setForegroundActive(true)
        #expect(session.hasDemand)
        session.setForegroundActive(false)
        session.setForegroundActive(false)
        #expect(!session.hasDemand)
        #expect(releases == 1)
    }

    @Test func isolatedActionReleasesAtCompletion() {
        var releases = 0
        let session = ControlSessionOwnership { releases += 1 }
        let action = session.acquireAction()
        #expect(session.hasDemand)
        session.releaseAction(action)
        #expect(!session.hasDemand)
        #expect(releases == 1)
        let next = session.acquireAction()
        #expect(session.hasDemand)
        session.releaseAction(next)
        #expect(releases == 2)
    }

    @Test func queuedActionKeepsSessionUntilLastCompletion() {
        var releases = 0
        let session = ControlSessionOwnership { releases += 1 }
        let running = session.acquireAction()
        let queued = session.acquireAction()
        session.releaseAction(running)
        #expect(session.hasDemand)
        #expect(releases == 0)
        session.releaseAction(queued)
        #expect(!session.hasDemand)
        #expect(releases == 1)
    }

    @Test func cancellingWaiterDoesNotReleaseRunningAction() {
        var releases = 0
        let session = ControlSessionOwnership { releases += 1 }
        let running = session.acquireAction()
        let cancelled = session.acquireAction()
        session.releaseAction(cancelled)
        #expect(session.hasDemand)
        #expect(releases == 0)
        session.releaseAction(running)
        #expect(releases == 1)
    }

    @Test func leavingForegroundDuringActionWaitsForAction() {
        var releases = 0
        let session = ControlSessionOwnership { releases += 1 }
        session.setForegroundActive(true)
        let action = session.acquireAction()
        session.setForegroundActive(false)
        #expect(session.hasDemand)
        #expect(releases == 0)
        session.releaseAction(action)
        #expect(releases == 1)
    }

    @Test func openingAppDuringActionRetainsForegroundConnection() {
        var releases = 0
        let session = ControlSessionOwnership { releases += 1 }
        let action = session.acquireAction()
        session.setForegroundActive(true)
        session.releaseAction(action)
        #expect(session.hasDemand)
        #expect(releases == 0)
        session.setForegroundActive(false)
        #expect(releases == 1)
    }

    @Test func repeatedOrUnknownReleaseCannotEndAnotherAction() {
        var releases = 0
        let session = ControlSessionOwnership { releases += 1 }
        let first = session.acquireAction()
        let second = session.acquireAction()
        session.releaseAction(first)
        session.releaseAction(first)
        session.releaseAction(UUID())
        #expect(session.hasDemand)
        #expect(releases == 0)
        session.releaseAction(second)
        session.releaseAction(second)
        #expect(releases == 1)
    }

    @Test func throwingActionStillReleasesLease() throws {
        var releases = 0
        let session = ControlSessionOwnership { releases += 1 }
        func action() throws {
            let token = session.acquireAction()
            defer { session.releaseAction(token) }
            throw CancellationError()
        }
        do {
            try action()
            Issue.record("Expected cancellation")
        } catch is CancellationError { }
        #expect(!session.hasDemand)
        #expect(releases == 1)
    }
}

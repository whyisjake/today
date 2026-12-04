//
//  BackgroundSyncManagerTests.swift
//  TodayTests
//
//  Tests for the sync in-progress flag lifecycle (U5).
//
//  The bug these pin down: `performBackgroundSync` set `isSyncInProgress = true`, then
//  returned early when `modelContainer` was nil without ever clearing it. On an iOS
//  background launch nothing renders, so `ContentView.onAppear` — the only place the
//  container is assigned — never runs and the container really is nil. The flag then stayed
//  true for the rest of the process, so every later sync (background, launch and manual)
//  silently no-opped while `handleBackgroundSync` still reported success. Feeds went stale
//  with no symptom.
//
//  `BackgroundSyncManager` is a singleton, so every test here saves and restores the
//  container and the flag. Syncs run against an *empty* in-memory store: both
//  `BackgroundFeedSync.syncAllFeeds` (no active feeds) and `syncAllSubscriptions` (no OPML
//  subscriptions) return immediately, so nothing touches the network.
//

import XCTest
import Combine
import SwiftData
@testable import Today

final class BackgroundSyncManagerTests: XCTestCase {

    private var manager: BackgroundSyncManager!
    private var container: ModelContainer!
    private var savedContainer: ModelContainer?
    private var cancellables: Set<AnyCancellable> = []

    @MainActor
    override func setUpWithError() throws {
        try super.setUpWithError()
        manager = BackgroundSyncManager.shared
        savedContainer = manager.modelContainer

        let schema = Schema([Feed.self, Article.self, OPMLSubscription.self])
        container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
        manager.isSyncInProgress = false
    }

    @MainActor
    override func tearDownWithError() throws {
        cancellables.removeAll()
        manager.modelContainer = savedContainer
        manager.isSyncInProgress = false
        manager = nil
        container = nil
        savedContainer = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    /// Records every value `isSyncInProgress` publishes for the duration of `body`.
    ///
    /// A sync that gets past the overlap guard must publish `true` then `false`; one that
    /// no-ops publishes nothing beyond the initial replay. That is the only externally
    /// visible difference between "ran" and "silently skipped", since a sync over an empty
    /// store has no other side effect.
    @MainActor
    private func recordingFlag(during body: () async -> Void) async -> [Bool] {
        var observed: [Bool] = []
        var bag: Set<AnyCancellable> = []
        manager.$isSyncInProgress
            .sink { observed.append($0) }
            .store(in: &bag)
        await body()
        bag.removeAll()
        return observed
    }

    /// Polls `condition` until it holds or the budget runs out. Polling rather than a fixed
    /// sleep so the test is not tied to how long a sync happens to take.
    @MainActor
    private func waitUntil(
        _ what: String,
        timeout: TimeInterval = 5,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    // MARK: - Happy path

    @MainActor
    func testCompletedSyncLeavesTheFlagClear() async {
        manager.modelContainer = container

        await manager.performBackgroundSync()

        XCTAssertFalse(
            manager.isSyncInProgress,
            "a sync that ran to completion must release the flag"
        )
    }

    @MainActor
    func testCompletedSyncActuallyRaisedTheFlagWhileRunning() async {
        manager.modelContainer = container

        let observed = await recordingFlag { await manager.performBackgroundSync() }

        XCTAssertTrue(
            observed.contains(true),
            "the sync should have claimed the flag; observed \(observed)"
        )
        XCTAssertEqual(observed.last, false, "and released it again; observed \(observed)")
    }

    // MARK: - Regression: nil container must not wedge sync

    /// The actual bug. A background launch reaches `performBackgroundSync` with a nil
    /// container; that return path must still clear the flag.
    @MainActor
    func testNilContainerReturnsWithoutLeavingTheFlagSet() async {
        manager.modelContainer = nil

        await manager.performBackgroundSync()

        XCTAssertFalse(
            manager.isSyncInProgress,
            "the nil-container early return left the sync flag set, which permanently "
                + "disables every future sync in this process"
        )
    }

    /// The consequence of the bug, stated as behaviour: a nil-container sync must not stop
    /// the next sync from running once the container is available.
    @MainActor
    func testSyncAfterNilContainerStillProceeds() async {
        manager.modelContainer = nil
        await manager.performBackgroundSync()

        manager.modelContainer = container
        let observed = await recordingFlag { await manager.performBackgroundSync() }

        XCTAssertTrue(
            observed.contains(true),
            "the follow-up sync never started — it was blocked by the flag the "
                + "nil-container return left behind; observed \(observed)"
        )
        XCTAssertFalse(manager.isSyncInProgress)
    }

    // MARK: - Cancellation

    /// A cancelled sync is the other way the flag can be abandoned: iOS cancels the sync task
    /// from `BGAppRefreshTask.expirationHandler` on every expiry.
    @MainActor
    func testCancelledSyncStillReleasesTheFlag() async {
        manager.modelContainer = container

        let task = Task { @MainActor in
            await self.manager.performBackgroundSync()
        }
        task.cancel()
        await task.value

        XCTAssertFalse(
            manager.isSyncInProgress,
            "a cancelled sync must release the flag, or expiry wedges sync permanently"
        )
    }

    @MainActor
    func testSyncAfterCancellationStillProceeds() async {
        manager.modelContainer = container

        let cancelled = Task { @MainActor in
            await self.manager.performBackgroundSync()
        }
        cancelled.cancel()
        await cancelled.value

        let observed = await recordingFlag { await manager.performBackgroundSync() }
        XCTAssertTrue(
            observed.contains(true),
            "a cancelled sync must not block the next one; observed \(observed)"
        )
    }

    // MARK: - Overlap guard

    /// The flag still has to do its original job: a caller rejected by the overlap guard must
    /// return without work, and must *not* clear the flag out from under the sync that owns
    /// it. This is the failure mode a naively placed `defer` would introduce.
    @MainActor
    func testRejectedCallerDoesNotClearAnotherSyncsFlag() async {
        manager.modelContainer = container
        manager.isSyncInProgress = true  // stand in for a sync already in flight

        await manager.performBackgroundSync()

        XCTAssertTrue(
            manager.isSyncInProgress,
            "a caller turned away by the overlap guard must leave the in-flight sync's flag alone"
        )
        manager.isSyncInProgress = false
    }

    /// Integration: two `triggerManualSync()` calls back to back. The first claims the flag
    /// and suspends at the `@concurrent` hop into `BackgroundFeedSync`, which lets the second
    /// run and hit the guard.
    @MainActor
    func testTwoRapidManualSyncsRunOnlyOnce() async {
        manager.modelContainer = container

        // Wait on what the flag *published*, not on its value at the moment of a poll. A
        // sync over an empty store can claim and release the flag inside one 5 ms poll
        // interval, and did once `Perf` stopped hopping to the main actor on the sync path:
        // sampling `isSyncInProgress` then never saw `true` and timed out, although the
        // sync had run exactly once.
        var history: [Bool] = []
        let historyToken = manager.$isSyncInProgress.sink { history.append($0) }
        defer { historyToken.cancel() }

        let observed = await recordingFlag {
            manager.triggerManualSync()
            manager.triggerManualSync()
            await waitUntil("a sync starts") { history.contains(true) }
            await waitUntil("it finishes") { history.contains(true) && history.last == false }
            // Give a second sync, had the guard failed to turn it away, time to show up.
            try? await Task.sleep(for: .milliseconds(200))
        }

        XCTAssertEqual(
            observed.filter { $0 }.count, 1,
            "the second sync should have been turned away by the overlap guard; observed \(observed)"
        )
        XCTAssertFalse(manager.isSyncInProgress, "the flag must be clear once both calls settle")
    }
}

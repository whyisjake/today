//
//  BackgroundSyncManagerTests.swift
//  TodayTests
//
//  Tests for the sync in-progress flag lifecycle (U5), the awaitable sync, and the gated
//  launch/activation trigger.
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
    private var savedFeedSync: (@Sendable (ModelContainer) async -> Void)?
    private var savedFirstActivation = false
    private var savedSyncDate: Any?
    private var cancellables: Set<AnyCancellable> = []

    private static let syncDateKey = FeedManager.lastGlobalSyncKey

    @MainActor
    override func setUp() async throws {
        try await super.setUp()
        manager = BackgroundSyncManager.shared

        // The test host is the real app, and its launch schedules a sync on this same
        // singleton about 1.5 s in — typically in the middle of the first test here. Left
        // alone it hands its pending task to a test's `syncIfStale` call, or runs a sync
        // through a test's substituted feed stage. Let it finish before taking over. When
        // this suite runs first the host may not have reached `onAppear` yet, so wait for
        // its launch trigger to have fired at all before looking for what it scheduled.
        let hostLaunchDeadline = Date().addingTimeInterval(10)
        while !manager.hasHandledFirstActivation && Date() < hostLaunchDeadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if let hostLaunchSync = manager.pendingStaleSync {
            await hostLaunchSync.value
        }
        let hostSyncDeadline = Date().addingTimeInterval(60)
        while manager.isSyncInProgress && Date() < hostSyncDeadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        savedContainer = manager.modelContainer
        savedFeedSync = manager.feedSyncOverride
        savedFirstActivation = manager.hasHandledFirstActivation
        savedSyncDate = UserDefaults.standard.object(forKey: Self.syncDateKey)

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
        manager.feedSyncOverride = savedFeedSync
        manager.hasHandledFirstActivation = savedFirstActivation
        if let savedSyncDate {
            UserDefaults.standard.set(savedSyncDate, forKey: Self.syncDateKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.syncDateKey)
        }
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
            _ = await self.manager.performBackgroundSync()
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
            _ = await self.manager.performBackgroundSync()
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

    // MARK: - Awaitable sync (KTD9, R10)

    /// Holds the feed stage of a sync open until the test releases it, so "a sync is in
    /// flight" is a state a test can stand in rather than a window it has to hit.
    private final class SyncGate: @unchecked Sendable {
        private let lock = NSLock()
        private var _isOpen = false
        private var _entries = 0

        var isOpen: Bool { lock.withLock { _isOpen } }
        var entries: Int { lock.withLock { _entries } }
        func open() { lock.withLock { _isOpen = true } }
        func enter() { lock.withLock { _entries += 1 } }
    }

    /// Replaces the feed stage with one that blocks on `gate`. `stopsOnCancel` makes it
    /// behave like the real pipeline, which winds down when its task is cancelled.
    @MainActor
    private func holdSyncOpen(with gate: SyncGate, stopsOnCancel: Bool = false) {
        manager.feedSyncOverride = { _ in
            gate.enter()
            while !gate.isOpen {
                if stopsOnCancel && Task.isCancelled { return }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    /// Awaits `task`, failing instead of hanging the suite if it never finishes.
    @MainActor
    private func awaitWithTimeout(
        _ what: String,
        _ task: Task<Void, Never>,
        timeout: TimeInterval = 5
    ) async {
        var finished = false
        let watcher = Task { @MainActor in
            await task.value
            finished = true
        }
        await waitUntil(what, timeout: timeout) { finished }
        watcher.cancel()
    }

    /// The poll this replaces read `isSyncInProgress` before the spawned sync task had set
    /// it, saw `false`, and returned at once — so pull-to-refresh dismissed its indicator
    /// before the sync had even begun.
    @MainActor
    func testSyncAndWaitReturnsOnlyAfterTheSyncHasFinished() async {
        manager.modelContainer = container

        let observed = await recordingFlag { await manager.syncAndWait() }

        XCTAssertTrue(
            observed.contains(true),
            "syncAndWait returned before its sync had started; observed \(observed)"
        )
        XCTAssertEqual(observed.last, false, "and it must not return mid-sync; observed \(observed)")
        XCTAssertFalse(manager.isSyncInProgress)
    }

    /// Same contract with the sync held open: the caller must still be waiting while the
    /// sync is in flight, and must return once it ends.
    @MainActor
    func testSyncAndWaitKeepsWaitingWhileTheSyncIsInFlight() async {
        manager.modelContainer = container
        let gate = SyncGate()
        holdSyncOpen(with: gate)

        var returned = false
        let caller = Task { @MainActor in
            await self.manager.syncAndWait()
            returned = true
        }
        await waitUntil("the sync reaches its feed stage") { gate.entries == 1 }
        try? await Task.sleep(for: .milliseconds(150))

        XCTAssertFalse(returned, "syncAndWait returned while its sync was still running")
        XCTAssertTrue(manager.isSyncInProgress)

        gate.open()
        await awaitWithTimeout("syncAndWait returns after the sync ends", caller)
        XCTAssertFalse(manager.isSyncInProgress, "the flag must be clear by the time the caller resumes")
    }

    /// R10: a pull-to-refresh that arrives mid-sync waits on *that* sync. It neither returns
    /// early nor starts a second one.
    @MainActor
    func testSecondCallerJoinsTheRunningSyncInsteadOfStartingAnother() async {
        manager.modelContainer = container
        let gate = SyncGate()
        holdSyncOpen(with: gate)

        var history: [Bool] = []
        let historyToken = manager.$isSyncInProgress.dropFirst().sink { history.append($0) }
        defer { historyToken.cancel() }

        let first = Task { @MainActor in await self.manager.syncAndWait() }
        await waitUntil("the first sync reaches its feed stage") { gate.entries == 1 }

        var secondReturned = false
        let second = Task { @MainActor in
            await self.manager.syncAndWait()
            secondReturned = true
        }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(secondReturned, "the joining caller returned while the sync it joined was still running")

        gate.open()
        await awaitWithTimeout("the first caller returns", first)
        await awaitWithTimeout("the joining caller returns", second)
        // Time for a second sync to show itself, had the join started one.
        try? await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(gate.entries, 1, "the joining caller started a sync of its own")
        XCTAssertEqual(history, [true, false], "exactly one sync should have run; observed \(history)")
    }

    /// Two callers in the same main-actor turn, before any sync task has had a chance to
    /// claim the flag. This is the window the old poll fell into.
    @MainActor
    func testTwoSimultaneousCallersShareOneSync() async {
        manager.modelContainer = container

        let observed = await recordingFlag {
            async let first: Void = manager.syncAndWait()
            async let second: Void = manager.syncAndWait()
            _ = await (first, second)
            try? await Task.sleep(for: .milliseconds(200))
        }

        XCTAssertEqual(
            observed.filter { $0 }.count, 1,
            "two simultaneous callers should share one sync; observed \(observed)"
        )
        XCTAssertFalse(manager.isSyncInProgress)
    }

    /// A caller can also join a sync it did not start through `syncAndWait` at all — the
    /// BGAppRefreshTask path calls `performBackgroundSync` directly.
    @MainActor
    func testCallerJoinsASyncStartedByTheBackgroundTaskPath() async {
        manager.modelContainer = container
        let gate = SyncGate()
        holdSyncOpen(with: gate)

        let background = Task { @MainActor in _ = await self.manager.performBackgroundSync() }
        await waitUntil("the background sync reaches its feed stage") { gate.entries == 1 }

        var returned = false
        let caller = Task { @MainActor in
            await self.manager.syncAndWait()
            returned = true
        }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(returned, "the caller did not wait for the background sync it joined")

        gate.open()
        await awaitWithTimeout("the background sync ends", background)
        await awaitWithTimeout("the joined caller returns", caller)
        XCTAssertEqual(gate.entries, 1, "joining must not start a second sync")
    }

    @MainActor
    func testSyncAndWaitWithNilContainerReturnsPromptlyAndLeavesTheFlagClear() async {
        manager.modelContainer = nil

        let caller = Task { @MainActor in await self.manager.syncAndWait() }
        await awaitWithTimeout("syncAndWait returns with no container", caller, timeout: 2)

        XCTAssertFalse(manager.isSyncInProgress)

        // And the manager is not wedged: the next awaitable sync still runs.
        manager.modelContainer = container
        let observed = await recordingFlag { await manager.syncAndWait() }
        XCTAssertTrue(observed.contains(true), "a nil-container sync blocked the next one; observed \(observed)")
    }

    /// iOS cancels the sync from `BGAppRefreshTask.expirationHandler`. Anyone waiting on that
    /// sync — a pull-to-refresh, say — must be released, not left suspended for good.
    @MainActor
    func testCancelledSyncStillReleasesEveryWaiter() async {
        manager.modelContainer = container
        let gate = SyncGate()
        holdSyncOpen(with: gate, stopsOnCancel: true)

        let background = Task { @MainActor in _ = await self.manager.performBackgroundSync() }
        await waitUntil("the sync reaches its feed stage") { gate.entries == 1 }

        var released = 0
        let waiters = (0..<3).map { _ in
            Task { @MainActor in
                await self.manager.syncAndWait()
                released += 1
            }
        }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(released, 0, "waiters returned before the sync they joined had ended")

        background.cancel()
        for waiter in waiters {
            await awaitWithTimeout("a waiter is released by the cancelled sync", waiter)
        }

        XCTAssertEqual(released, 3)
        XCTAssertEqual(gate.entries, 1, "releasing the waiters must not have started another sync")
        XCTAssertFalse(manager.isSyncInProgress)
    }

    /// A waiter whose own task is cancelled (the refreshing view went away) must neither
    /// cancel the shared sync nor be left suspended.
    @MainActor
    func testCancellingAWaiterDoesNotCancelTheSyncItJoined() async {
        manager.modelContainer = container
        let gate = SyncGate()
        holdSyncOpen(with: gate, stopsOnCancel: true)

        let caller = Task { @MainActor in await self.manager.syncAndWait() }
        await waitUntil("the sync reaches its feed stage") { gate.entries == 1 }

        caller.cancel()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(
            manager.isSyncInProgress,
            "cancelling the refresh task cancelled the sync itself"
        )

        gate.open()
        await awaitWithTimeout("the cancelled waiter is still released", caller)
        XCTAssertFalse(manager.isSyncInProgress)
    }

    // MARK: - Gated launch / activation trigger (R9)

    @MainActor
    func testActivationWithAThreeHourOldSyncDateStartsASync() async throws {
        manager.modelContainer = container
        manager.hasHandledFirstActivation = true
        UserDefaults.standard.set(Date().addingTimeInterval(-3 * 60 * 60), forKey: Self.syncDateKey)

        var started: Task<Void, Never>?
        let observed = await recordingFlag {
            started = manager.syncIfStale()
            if let started { await awaitWithTimeout("the activation sync finishes", started) }
        }

        XCTAssertNotNil(started, "a three-hour-old sync date is past the two-hour gate")
        XCTAssertEqual(
            observed.filter { $0 }.count, 1,
            "activation past the gate should have run one sync by the time its task ends; observed \(observed)"
        )
    }

    /// The two-hour global gate is gone: an activation always runs an automatic pass, and
    /// `SyncPlanner` decides per feed what is due. A recent global date no longer suppresses
    /// it — with an empty store the pass simply has nothing to fetch.
    @MainActor
    func testActivationWithATenMinuteOldSyncDateStillRunsAnAutomaticPass() async {
        manager.modelContainer = container
        manager.hasHandledFirstActivation = true
        UserDefaults.standard.set(Date().addingTimeInterval(-10 * 60), forKey: Self.syncDateKey)

        let started = manager.syncIfStale()
        XCTAssertNotNil(started, "the planner, not the global date, decides what an activation fetches")
        if let started { await awaitWithTimeout("the activation pass finishes", started) }
    }

    @MainActor
    func testActivationWithNoSyncDateStartsASync() async {
        manager.modelContainer = container
        manager.hasHandledFirstActivation = true
        UserDefaults.standard.removeObject(forKey: Self.syncDateKey)

        XCTAssertNotNil(manager.syncIfStale(), "a store that has never synced is stale")
    }

    /// R9: cold launch keeps its delay, so the first frame and its queries are not competing
    /// with the sync.
    @MainActor
    func testFirstActivationWaitsForTheLaunchDelay() async {
        manager.modelContainer = container
        manager.hasHandledFirstActivation = false

        var history: [Bool] = []
        let token = manager.$isSyncInProgress.dropFirst().sink { history.append($0) }
        defer { token.cancel() }

        let started = manager.syncIfStale(needsSync: { true }, launchDelay: .milliseconds(600))
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(history, [], "the first activation's sync started before the launch delay had passed")

        if let started { await awaitWithTimeout("the delayed launch sync finishes", started) }
        XCTAssertEqual(history, [true, false], "and it must run once the delay is up; observed \(history)")
        XCTAssertTrue(manager.hasHandledFirstActivation)
    }

    /// Only the first activation is a cold launch. Coming back to a running app has no first
    /// frame to protect, so its sync starts at once.
    @MainActor
    func testLaterActivationSyncsWithoutTheLaunchDelay() async {
        manager.modelContainer = container
        manager.hasHandledFirstActivation = true

        let clock = ContinuousClock()
        let began = clock.now
        let started = manager.syncIfStale(needsSync: { true }, launchDelay: .seconds(3))
        XCTAssertNotNil(started)
        if let started { await awaitWithTimeout("the activation sync finishes", started) }

        XCTAssertLessThan(
            clock.now - began, .seconds(2),
            "a later activation should not sit through the cold-launch delay"
        )
    }

    /// A first activation inside the gate still uses up the launch delay: the next one is a
    /// return to a running app, not a cold launch.
    @MainActor
    func testFirstActivationInsideTheGateStillConsumesTheLaunchDelay() async {
        manager.modelContainer = container
        manager.hasHandledFirstActivation = false

        XCTAssertNil(manager.syncIfStale(needsSync: { false }, launchDelay: .seconds(3)))
        XCTAssertTrue(manager.hasHandledFirstActivation)

        let clock = ContinuousClock()
        let began = clock.now
        let started = manager.syncIfStale(needsSync: { true }, launchDelay: .seconds(3))
        if let started { await awaitWithTimeout("the activation sync finishes", started) }
        XCTAssertLessThan(clock.now - began, .seconds(2))
    }

    /// On a cold launch `onAppear` and the scene becoming active arrive together. That is
    /// one launch and must be one sync.
    @MainActor
    func testLaunchAndFirstActivationTogetherProduceOneSync() async {
        manager.modelContainer = container
        manager.hasHandledFirstActivation = false

        let observed = await recordingFlag {
            let launch = manager.syncIfStale(needsSync: { true }, launchDelay: .milliseconds(200))
            let activation = manager.syncIfStale(needsSync: { true }, launchDelay: .milliseconds(200))
            if let launch { await awaitWithTimeout("the launch sync finishes", launch) }
            if let activation { await awaitWithTimeout("the activation's view of it finishes", activation) }
            try? await Task.sleep(for: .milliseconds(300))
        }

        XCTAssertEqual(
            observed.filter { $0 }.count, 1,
            "launch and first activation should coalesce into one sync; observed \(observed)"
        )
    }

    /// An activation that lands while a sync is already running must not queue another
    /// behind it.
    @MainActor
    func testActivationDuringARunningSyncDoesNotStartAnother() async {
        manager.modelContainer = container
        manager.hasHandledFirstActivation = true
        let gate = SyncGate()
        holdSyncOpen(with: gate)

        let running = Task { @MainActor in await self.manager.syncAndWait() }
        await waitUntil("the sync reaches its feed stage") { gate.entries == 1 }

        let activation = manager.syncIfStale(needsSync: { true })
        gate.open()
        await awaitWithTimeout("the running sync ends", running)
        if let activation { await awaitWithTimeout("the activation settles", activation) }
        try? await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(gate.entries, 1, "an activation mid-sync queued a second sync")
    }

    /// The prerequisite is how the DEBUG stale-store harness holds the launch sync back
    /// until its deletions have landed.
    @MainActor
    func testGatedSyncWaitsForItsPrerequisite() async {
        manager.modelContainer = container
        manager.hasHandledFirstActivation = true
        let gate = SyncGate()

        var history: [Bool] = []
        let token = manager.$isSyncInProgress.dropFirst().sink { history.append($0) }
        defer { token.cancel() }

        let started = manager.syncIfStale(needsSync: { true }, after: {
            while !gate.isOpen { try? await Task.sleep(for: .milliseconds(5)) }
        })
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(history, [], "the sync started before its prerequisite had finished")

        gate.open()
        if let started { await awaitWithTimeout("the sync runs after the prerequisite", started) }
        XCTAssertEqual(history, [true, false])
    }
}

//
//  BackgroundSyncManager.swift
//  Today
//
//  Manages background fetching of RSS feeds
//

import Foundation
#if os(iOS)
import BackgroundTasks
#endif
import SwiftData
import Combine
import os

/// `nonisolated` so the `@Sendable` expiration handler and nonisolated scheduling code can
/// log without hopping to the main actor (the module default).
nonisolated private let logger = Logger(subsystem: "com.today.app", category: "BackgroundSync")

class BackgroundSyncManager: ObservableObject {
    static let shared = BackgroundSyncManager()

    #if os(iOS)
    private let syncTaskIdentifier = "com.today.feedsync"
    #elseif os(macOS)
    private var syncTimer: Timer?
    private let syncInterval: TimeInterval = 3600 // 1 hour
    #endif

    /// Shared ModelContainer for background sync operations
    /// Set by TodayApp on launch
    var modelContainer: ModelContainer?

    /// Track whether a sync is currently in progress.
    /// Always read and written on the main actor to avoid data races.
    @MainActor @Published var isSyncInProgress = false

    /// A full user-initiated sync asked for while another pass was running. Run once the
    /// current pass ends instead of being dropped — pull to refresh during a launch pass used
    /// to do nothing, because the launch pass only fetches due feeds.
    @MainActor private var queuedFullSync = false

    /// The policy of the pass in progress, so a request it already covers is not queued.
    @MainActor private var runningPolicy: SyncPolicy?

    /// Test seam: when set, passes fetch through this session instead of the policy's.
    @MainActor var sessionOverride: URLSession?

    /// Callers of `syncAndWait()` parked until the current sync releases the flag.
    private var syncWaiters: [CheckedContinuation<Void, Never>] = []

    /// Set between `syncAndWait()` spawning a sync task and that task starting to run: the
    /// policy the task will run with. A full request in that gap upgrades it.
    private var scheduledStartPolicy: SyncPolicy?

    /// The launch or activation sync that has been scheduled and has not yet finished.
    /// Readable so tests can wait out the one the test host's own launch schedules.
    private(set) var pendingStaleSync: Task<Void, Never>?

    /// Whether `syncIfStale` has been called in this process. Only the first call is a cold
    /// launch and carries the launch delay. Internal so tests can put the singleton into
    /// either state.
    var hasHandledFirstActivation = false

    /// Test seam: replaces the feed stage of a pass, so `BackgroundSyncManagerTests` can hold
    /// a sync open, or cancel one mid-flight, without touching the network. Nil in
    /// production, where the pass runs `BackgroundFeedSync.syncAllFeeds` with its policy.
    var feedSyncOverride: (@Sendable (ModelContainer) async -> Void)?

    /// What a call to `performBackgroundSync` did. Lets the BGTask handler report its result
    /// honestly, and lets tests assert the guard paths without a real `BGTask`.
    enum SyncPassResult: Equatable {
        /// Another pass was already running; it is doing the work.
        case skippedAlreadyRunning
        /// No container yet. Should be impossible now that `TodayApp.init` sets it.
        case skippedNoContainer
        case ran(SyncOutcome)
    }

    /// Internal rather than private so tests can exercise an instance without touching the
    /// app's shared one.
    init() {}

    // MARK: - iOS Background Tasks

    #if os(iOS)
    /// Register background task on app launch
    nonisolated func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: syncTaskIdentifier, using: nil) { task in
            // handleBackgroundSync is not @MainActor, so no cross-actor call needed
            Task {
                await self.handleBackgroundSync(task: task as! BGAppRefreshTask)
            }
        }
    }

    /// Schedule the next background sync. Submitting again replaces the pending request.
    /// - Parameter delay: earliest start. iOS treats it as a floor, not a promise, and will
    ///   not honour anything under about 15 minutes.
    nonisolated func scheduleBackgroundSync(after delay: TimeInterval = 60 * 60) {
        let request = BGAppRefreshTaskRequest(identifier: syncTaskIdentifier)
        let scheduledDate = Date(timeIntervalSinceNow: max(delay, 15 * 60))
        request.earliestBeginDate = scheduledDate

        do {
            try BGTaskScheduler.shared.submit(request)
            logger.info("Background sync scheduled for \(scheduledDate.formatted(date: .omitted, time: .standard), privacy: .public)")
        } catch {
            logger.error("Failed to schedule background sync: \(error.localizedDescription, privacy: .public)")
            // Background sync not available (needs Info.plist configuration)
            // This is optional, so we silently ignore the error
        }
    }

    /// Handle background sync task
    @MainActor
    private func handleBackgroundSync(task: BGAppRefreshTask) async {
        logger.info("Background sync task triggered by iOS")

        // Schedule the next one up front, so a crash or kill mid-pass cannot end the chain.
        scheduleBackgroundSync()

        let syncTask = Task { await performBackgroundSync(policy: .backgroundRefresh) }

        // Explicitly @Sendable: iOS calls this off the main thread, and a closure inferred
        // as main-actor isolated (the module default) would trap on the isolation check.
        task.expirationHandler = { @Sendable in
            logger.error("Background sync task expired (iOS terminated it)")
            syncTask.cancel()
        }

        let result = await syncTask.value

        // A large library cannot be covered in one ~30s grant. When due feeds were left over,
        // ask to come back at the 15-minute floor rather than in an hour, so consecutive
        // passes walk the library oldest-first.
        if case .ran(let outcome) = result, outcome.remaining > 0 {
            scheduleBackgroundSync(after: 15 * 60)
        }

        let success = Self.reportsSuccess(result)
        task.setTaskCompleted(success: success)
        if success {
            logger.info("Background sync task completed")
        } else {
            logger.error("Background sync task did not finish: \(String(describing: result), privacy: .public)")
        }
    }
    #endif

    /// Whether a pass counts as a completed BGTask. Previously always `true`, which tells iOS
    /// the work finished even when it expired with most feeds unfetched.
    nonisolated static func reportsSuccess(_ result: SyncPassResult) -> Bool {
        switch result {
        case .skippedAlreadyRunning: return true // a foreground pass is doing the work
        case .skippedNoContainer: return false
        case .ran(let outcome): return !outcome.cancelled
        }
    }

    // MARK: - macOS Timer-based Sync

    #if os(macOS)
    /// Start timer-based background sync for macOS
    @MainActor
    func startBackgroundSync() {
        stopBackgroundSync()

        syncTimer = Timer.scheduledTimer(withTimeInterval: syncInterval, repeats: true) { [weak self] _ in
            self?.triggerManualSync(policy: .automatic)
        }
        logger.info("macOS background sync timer started (interval: \(Int(self.syncInterval / 60)) minutes)")
    }

    /// Stop the background sync timer
    @MainActor
    func stopBackgroundSync() {
        syncTimer?.invalidate()
        syncTimer = nil
    }
    #endif

    /// Perform the actual background sync
    /// Parsing and insertion run entirely off the main thread via BackgroundFeedSync
    ///
    /// Internal rather than private so tests can drive it directly and assert the flag is
    /// released on every exit path.
    @MainActor
    @discardableResult
    func performBackgroundSync(
        policy: SyncPolicy = .userInitiated,
        onlyFeedIDs: Set<PersistentIdentifier>? = nil
    ) async -> SyncPassResult {
        // Check the container *before* taking the in-progress flag. The old order took the
        // flag, then returned on a nil container without clearing it — wedging every later
        // sync, manual ones included, until the app was killed. A background launch hit this
        // because the container used to be assigned only in `.onAppear`.
        guard let container = modelContainer else {
            logger.error("Sync skipped: no model container yet")
            // Nothing will run, so nothing would ever release a `syncAndWait()` caller.
            if !isSyncInProgress { releaseWaiters() }
            return .skippedNoContainer
        }
        // Check-and-set with no suspension point in between, so two concurrent callers can
        // never both pass the guard.
        guard !isSyncInProgress else {
            queueFullSyncIfNotCovered(policy: policy, onlyFeedIDs: onlyFeedIDs)
            return .skippedAlreadyRunning
        }
        isSyncInProgress = true
        // A queued request belongs to the pass it arrived during. One left over from a
        // caller turned away when no pass was really running (a flag set from outside, as
        // tests do) must not turn this pass into two.
        queuedFullSync = false

        // Released on *every* exit path, and only by the caller that claimed it — the defer
        // sits after the guard above so a caller turned away cannot clear the running sync's
        // flag. The same release wakes everyone parked in `syncAndWait()`, so a sync that is
        // cancelled cannot leave a pull-to-refresh suspended. The flag is cleared first: a
        // waiter resumes to find the sync over.
        defer {
            isSyncInProgress = false
            runningPolicy = nil
            releaseWaiters()
        }

        // isSyncInProgress stays true across a queued pass, so a pull-to-refresh spinner
        // waiting on it ends when the work it asked for has actually happened.
        var outcome = await runPass(container: container, policy: policy, onlyFeedIDs: onlyFeedIDs)
        while queuedFullSync && !Task.isCancelled {
            queuedFullSync = false
            outcome = await runPass(container: container, policy: .userInitiated, onlyFeedIDs: nil)
        }
        queuedFullSync = false
        return .ran(outcome)
    }

    /// A full request that arrives mid-pass runs after it, unless the pass is already full.
    @MainActor
    private func queueFullSyncIfNotCovered(policy: SyncPolicy, onlyFeedIDs: Set<PersistentIdentifier>?) {
        if policy == .userInitiated && onlyFeedIDs == nil && runningPolicy != .userInitiated {
            queuedFullSync = true
        }
    }

    @MainActor
    private func releaseWaiters() {
        let waiters = syncWaiters
        syncWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// One sync pass followed, where appropriate, by OPML subscriptions.
    @MainActor
    private func runPass(
        container: ModelContainer,
        policy: SyncPolicy,
        onlyFeedIDs: Set<PersistentIdentifier>?
    ) async -> SyncOutcome {
        runningPolicy = onlyFeedIDs == nil ? policy : nil

        // BackgroundFeedSync runs parsing and insertion entirely off the main thread
        let outcome: SyncOutcome
        if let feedSyncOverride {
            await feedSyncOverride(container)
            outcome = SyncOutcome()
        } else {
            outcome = await BackgroundFeedSync.syncAllFeeds(
                container: container, policy: policy, session: sessionOverride, onlyFeedIDs: onlyFeedIDs
            )
        }

        // The OPML managers stay main-actor because they own @Published state and
        // mainContext, but their expensive stages no longer run there: fetch, XML parse,
        // the managed-feed snapshot and deactivations are all @concurrent. Only adding a
        // newly-discovered feed still hops to the main actor.
        //
        // Skipped when the pass was cancelled: it is network work that cannot finish inside
        // an expired BGTask, and the next full pass picks it up. Automatic passes also skip
        // it when no feed was due, so a launch with fresh content does no network at all.
        let opmlDue = onlyFeedIDs == nil && (policy == .userInitiated || outcome.attempted > 0)
        if policy.runsOPML && opmlDue && !outcome.cancelled && !Task.isCancelled {
            await Perf.measureAsync(.syncOPML) {
                await syncOPMLSubscriptions(container: container)
            }
        }
        return outcome
    }

    /// Sync OPML subscriptions on the main actor (FeedManager requires mainContext)
    @MainActor
    private func syncOPMLSubscriptions(container: ModelContainer) async {
        let context = container.mainContext
        let feedManager = FeedManager(modelContext: context)
        let opmlManager = OPMLSubscriptionManager(modelContext: context, feedManager: feedManager)
        await opmlManager.syncAllSubscriptions()
    }

    /// Start a sync without waiting for it. Use `syncAndWait()` when the caller needs to know
    /// it has finished.
    /// Note: This is safe to call multiple times - isSyncInProgress guard in performBackgroundSync prevents overlaps
    /// - Parameter policy: `.userInitiated` (the default) fetches every feed — pull to
    ///   refresh and the Sync buttons. Launch, foreground and the Mac timer pass `.automatic`,
    ///   which fetches only feeds not refreshed in the last 30 minutes.
    func triggerManualSync(policy: SyncPolicy = .userInitiated) {
        Task {
            await self.performBackgroundSync(policy: policy)
        }
    }

    /// Fetch just these feeds now, ignoring staleness and backoff — "Retry Now" on a feed in
    /// the Not Responding group. A success clears its failure count and moves it back.
    func retryFeeds(_ ids: Set<PersistentIdentifier>) {
        Task {
            await self.performBackgroundSync(policy: .retry, onlyFeedIDs: ids)
        }
    }

    // MARK: - Awaitable sync

    /// Sync, and return when the sync this call started *or joined* has finished.
    ///
    /// This is what pull-to-refresh awaits. Calling `triggerManualSync()` and then polling
    /// `isSyncInProgress` does not work: the spawned task has not yet claimed the flag when
    /// the first poll runs, so the poll sees `false` and the refresh indicator goes away
    /// before the sync has started.
    ///
    /// The caller is parked as a waiter rather than awaiting `performBackgroundSync`
    /// directly, for two reasons. A caller that arrives mid-sync has nothing of its own to
    /// await, yet must still return when that sync ends. And SwiftUI cancels a
    /// `.refreshable` task when its view goes away; the sync is shared with launch,
    /// activation and background refresh, so it must not be cancelled along with one
    /// caller. It therefore always runs in its own unstructured task.
    ///
    /// - Parameter policy: `.userInitiated` for pull to refresh. Joining a running pass that
    ///   does not cover it queues a full pass after it, and this call waits for that too.
    @MainActor
    func syncAndWait(policy: SyncPolicy = .userInitiated) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // Registered before anything can suspend. Whichever sync next releases the flag
            // resumes this waiter, whether that is the task started below or a sync already
            // in flight that turns the task below away at the overlap guard.
            syncWaiters.append(continuation)
            if isSyncInProgress {
                queueFullSyncIfNotCovered(policy: policy, onlyFeedIDs: nil)
            } else if let scheduled = scheduledStartPolicy {
                // A task is about to start; a second caller in the same main-actor turn finds
                // the flag still unclaimed and would otherwise start a task of its own.
                if policy == .userInitiated && scheduled != .userInitiated {
                    scheduledStartPolicy = .userInitiated
                }
            } else {
                scheduledStartPolicy = policy
                Task {
                    let start = self.scheduledStartPolicy ?? policy
                    self.scheduledStartPolicy = nil
                    await self.performBackgroundSync(policy: start)
                }
            }
        }
    }

    // MARK: - Launch and activation

    /// The one trigger for "sync because the content may be stale". Launch and every later
    /// activation come through here, so they share one pass and cannot double up.
    ///
    /// There is no global staleness gate by default: an `.automatic` pass asks `SyncPlanner`
    /// which feeds are due, and when none are it issues no requests at all. The old two-hour
    /// gate (`FeedManager.needsSync()`) was all-or-nothing — inside it nothing synced, past it
    /// every feed did.
    ///
    /// - Returns: the task that will run the sync and finishes when it has, or `nil` when
    ///   this call started nothing — the gate is closed, or a sync is already running.
    ///   A call that lands while an earlier one is still pending gets that same task back.
    /// - Parameters:
    ///   - policy: `.automatic` for activations; the launch passes `TodayApp.launchSyncPolicy()`.
    ///   - needsSync: an optional extra gate, for tests and the stale-store harness.
    ///   - launchDelay: applied to the first activation only, where the first frame and its
    ///     `@Query` fetches are still in progress. Returning to a running app has no first
    ///     frame to protect.
    ///   - prerequisite: work that must finish before the sync reads the store.
    @discardableResult
    @MainActor
    func syncIfStale(
        policy: SyncPolicy = .automatic,
        needsSync: @MainActor () -> Bool = { true },
        launchDelay: Duration = .milliseconds(1500),
        after prerequisite: (@Sendable () async -> Void)? = nil
    ) -> Task<Void, Never>? {
        // The first activation is the cold launch whether or not it ends up syncing.
        let isFirstActivation = !hasHandledFirstActivation
        hasHandledFirstActivation = true

        // On a cold launch `onAppear` and the scene becoming active arrive together, and the
        // first of them is still sitting in its delay with the flag unclaimed. Hand the
        // second the same task rather than a sync of its own.
        if let pendingStaleSync { return pendingStaleSync }

        guard !isSyncInProgress, needsSync() else { return nil }

        let task = Task(priority: .utility) { [weak self] in
            await prerequisite?()
            if isFirstActivation {
                try? await Task.sleep(for: launchDelay)
            }
            await self?.syncAndWait(policy: policy)
            self?.pendingStaleSync = nil
        }
        pendingStaleSync = task
        return task
    }
}

// MARK: - App Extension for Background Fetch

extension BackgroundSyncManager {
    /// Enable background fetch when user opens the app
    #if os(iOS)
    nonisolated func enableBackgroundFetch() {
        scheduleBackgroundSync()
    }
    #elseif os(macOS)
    @MainActor
    func enableBackgroundFetch() {
        startBackgroundSync()
    }
    #endif
}

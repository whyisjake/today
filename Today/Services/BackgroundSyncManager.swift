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

    /// Callers of `syncAndWait()` parked until the current sync releases the flag.
    private var syncWaiters: [CheckedContinuation<Void, Never>] = []

    /// True between `syncAndWait()` spawning a sync task and that task starting to run.
    private var isSyncStartScheduled = false

    /// The launch or activation sync that has been scheduled and has not yet finished.
    /// Readable so tests can wait out the one the test host's own launch schedules.
    private(set) var pendingStaleSync: Task<Void, Never>?

    /// Whether `syncIfStale` has been called in this process. Only the first call is a cold
    /// launch and carries the launch delay. Internal so tests can put the singleton into
    /// either state.
    var hasHandledFirstActivation = false

    /// The feed stage of a sync. A property so `BackgroundSyncManagerTests` can hold a sync
    /// open, or cancel one mid-flight, without touching the network.
    var feedSync: @Sendable (ModelContainer) async -> Void = { container in
        await BackgroundFeedSync.syncAllFeeds(container: container)
    }

    private init() {}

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

    /// Schedule the next background sync
    nonisolated func scheduleBackgroundSync() {
        let request = BGAppRefreshTaskRequest(identifier: syncTaskIdentifier)
        // Schedule for 1 hour from now (minimum is 15 minutes for BGAppRefreshTask)
        let scheduledDate = Date(timeIntervalSinceNow: 60 * 60)
        request.earliestBeginDate = scheduledDate

        do {
            try BGTaskScheduler.shared.submit(request)
            print("⏰ Background sync scheduled for \(scheduledDate.formatted(date: .omitted, time: .standard))")
        } catch {
            print("⚠️ Failed to schedule background sync: \(error.localizedDescription)")
            // Background sync not available (needs Info.plist configuration)
            // This is optional, so we silently ignore the error
        }
    }

    /// Handle background sync task
    private func handleBackgroundSync(task: BGAppRefreshTask) async {
        print("🔔 Background sync task triggered by iOS")

        // Schedule the next sync
        scheduleBackgroundSync()

        // Create a task to perform the sync
        let syncTask = Task {
            await performBackgroundSync()
        }

        // Handle task expiration
        task.expirationHandler = {
            print("⏱️ Background sync task expired (iOS terminated it)")
            syncTask.cancel()
        }

        // Wait for sync to complete, then mark the BGTask done
        await syncTask.value
        task.setTaskCompleted(success: true)
        print("✅ Background sync task completed successfully")
    }
    #endif

    // MARK: - macOS Timer-based Sync

    #if os(macOS)
    /// Start timer-based background sync for macOS
    @MainActor
    func startBackgroundSync() {
        stopBackgroundSync()

        syncTimer = Timer.scheduledTimer(withTimeInterval: syncInterval, repeats: true) { [weak self] _ in
            self?.triggerManualSync()
        }
        print("⏰ macOS background sync timer started (interval: \(Int(syncInterval / 60)) minutes)")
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
    /// Internal rather than private so `BackgroundSyncManagerTests` can drive it directly and
    /// assert the flag is released on every exit path.
    func performBackgroundSync() async {
        // Check-and-set with no suspension point in between, so two concurrent callers can
        // never both pass the guard. This method is main-actor isolated (the whole type is,
        // under SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor), which is what makes the flag —
        // declared @MainActor — reachable directly here.
        guard !isSyncInProgress else { return }
        isSyncInProgress = true

        // Released on *every* exit path, and only by the caller that claimed it. The defer
        // sits after the guard above for that reason: a caller turned away by the overlap
        // guard must not clear the running sync's flag.
        //
        // The nil-container return below used to skip the reset entirely. On an iOS
        // background launch no window is created, so ContentView.onAppear — the only place
        // modelContainer is assigned — never runs and the container is genuinely nil. The
        // flag then stayed set for the life of the process and silently disabled every
        // later sync, background and manual alike, while the BGTask still reported success.
        //
        // The same release wakes everyone parked in `syncAndWait()`, so a sync that is
        // cancelled or returns early cannot leave a pull-to-refresh suspended. The flag is
        // cleared first: a waiter resumes to find the sync over.
        defer {
            isSyncInProgress = false
            let waiters = syncWaiters
            syncWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }

        guard let container = modelContainer else {
            print("⚠️ Background sync skipped: no ModelContainer (background launch before the UI existed)")
            return
        }

        // BackgroundFeedSync runs parsing and insertion entirely off the main thread
        await feedSync(container)

        // The OPML managers stay main-actor because they own @Published state and
        // mainContext, but their expensive stages no longer run there: fetch, XML parse,
        // the managed-feed snapshot and deactivations are all @concurrent. Only adding a
        // newly-discovered feed still hops to the main actor.
        await Perf.measureAsync(.syncOPML) {
            await syncOPMLSubscriptions(container: container)
        }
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
    func triggerManualSync() {
        Task {
            await self.performBackgroundSync()
        }
    }

    // MARK: - Awaitable sync

    /// Sync, and return when the sync this call started *or joined* has finished.
    ///
    /// This is what pull-to-refresh awaits. It replaces a loop in `TodayView.refreshFeeds`
    /// that called `triggerManualSync()` and then polled `isSyncInProgress`: the spawned
    /// task had not yet claimed the flag when the first poll ran, so the loop saw `false`
    /// and the refresh indicator went away before the sync had started.
    ///
    /// The caller is parked as a waiter rather than awaiting `performBackgroundSync`
    /// directly, for two reasons. A caller that arrives mid-sync has nothing of its own to
    /// await, yet must still return when that sync ends. And SwiftUI cancels a
    /// `.refreshable` task when its view goes away; the sync is shared with launch,
    /// activation and background refresh, so it must not be cancelled along with one
    /// caller. It therefore always runs in its own unstructured task.
    func syncAndWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // Registered before anything can suspend. Whichever sync next releases the flag
            // resumes this waiter, whether that is the task started below or a sync already
            // in flight that turns the task below away at the overlap guard.
            syncWaiters.append(continuation)
            // `isSyncStartScheduled` covers the gap the old poll fell into: a second caller
            // in the same main-actor turn finds the flag still unclaimed, and would
            // otherwise start a task of its own.
            if !isSyncInProgress && !isSyncStartScheduled {
                isSyncStartScheduled = true
                Task {
                    self.isSyncStartScheduled = false
                    await self.performBackgroundSync()
                }
            }
        }
    }

    // MARK: - Launch and activation

    /// The one trigger for "sync because the content is stale". Launch and every later
    /// activation come through here, so they share the gate and cannot double up.
    ///
    /// - Returns: the task that will run the sync and finishes when it has, or `nil` when
    ///   this call started nothing — the gate is closed, or a sync is already running.
    ///   A call that lands while an earlier one is still pending gets that same task back.
    /// - Parameters:
    ///   - needsSync: the staleness gate. `FeedManager.needsSync()` (two hours) in production.
    ///   - launchDelay: applied to the first activation only, where the first frame and its
    ///     `@Query` fetches are still in progress. Returning to a running app has no first
    ///     frame to protect.
    ///   - prerequisite: work that must finish before the sync reads the store.
    @discardableResult
    func syncIfStale(
        needsSync: @MainActor () -> Bool = { FeedManager.needsSync() },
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
            await self?.syncAndWait()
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

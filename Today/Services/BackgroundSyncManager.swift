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

    /// A full user-initiated sync asked for while another pass was running. Run once the
    /// current pass ends instead of being dropped — pull to refresh during a launch pass used
    /// to do nothing, because the launch pass only fetches due feeds.
    @MainActor private var queuedFullSync = false

    /// The policy of the pass in progress, so a request it already covers is not queued.
    @MainActor private var runningPolicy: SyncPolicy?

    /// Test seam: when set, passes fetch through this session instead of the policy's.
    @MainActor var sessionOverride: URLSession?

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
            print("⏰ Background sync scheduled for \(scheduledDate.formatted(date: .omitted, time: .standard))")
        } catch {
            print("⚠️ Failed to schedule background sync: \(error.localizedDescription)")
            // Background sync not available (needs Info.plist configuration)
            // This is optional, so we silently ignore the error
        }
    }

    /// Handle background sync task
    @MainActor
    private func handleBackgroundSync(task: BGAppRefreshTask) async {
        print("🔔 Background sync task triggered by iOS")

        // Schedule the next one up front, so a crash or kill mid-pass cannot end the chain.
        scheduleBackgroundSync()

        let syncTask = Task { await performBackgroundSync(policy: .backgroundRefresh) }

        // Explicitly @Sendable: iOS calls this off the main thread, and a closure inferred
        // as main-actor isolated (the module default) would trap on the isolation check.
        task.expirationHandler = { @Sendable in
            print("⏱️ Background sync task expired (iOS terminated it)")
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
        print(success ? "✅ Background sync task completed" : "⚠️ Background sync task did not finish: \(result)")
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
            print("⚠️ Sync skipped: no model container yet")
            return .skippedNoContainer
        }
        guard !isSyncInProgress else {
            // Queue a full sync only if the running pass will not already do one.
            if policy == .userInitiated && onlyFeedIDs == nil && runningPolicy != .userInitiated {
                queuedFullSync = true
            }
            return .skippedAlreadyRunning
        }
        isSyncInProgress = true
        defer {
            isSyncInProgress = false
            runningPolicy = nil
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

    /// One sync pass followed, where appropriate, by OPML subscriptions.
    @MainActor
    private func runPass(
        container: ModelContainer,
        policy: SyncPolicy,
        onlyFeedIDs: Set<PersistentIdentifier>?
    ) async -> SyncOutcome {
        runningPolicy = onlyFeedIDs == nil ? policy : nil

        // BackgroundFeedSync runs parsing and insertion entirely off the main thread
        let outcome = await BackgroundFeedSync.syncAllFeeds(
            container: container, policy: policy, session: sessionOverride, onlyFeedIDs: onlyFeedIDs
        )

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

    /// Start a sync without waiting for it.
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
            await self.performBackgroundSync(policy: .userInitiated, onlyFeedIDs: ids)
        }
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

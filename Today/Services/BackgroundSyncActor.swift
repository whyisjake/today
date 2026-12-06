//
//  BackgroundSyncActor.swift
//  Today
//
//  Background feed syncing that parses feeds off main thread,
//  then inserts articles using a background ModelContext to avoid blocking the UI
//

import Foundation
import os
import SwiftData

/// Parsed feed data ready for insertion
///
/// The value types in this file are `nonisolated`: the pipeline that builds and reads them
/// is, and under the module's main-actor default their initialisers and computed properties
/// would otherwise be main-actor isolated.
nonisolated struct ParsedFeedData: Sendable {
    let feedID: PersistentIdentifier
    let articles: [RSSParser.ParsedArticle]
    let wasModified: Bool
    let newLastModified: String?
    let newEtag: String?
    let finalURL: URL?  // Non-nil if there was a 301 permanent redirect
}

/// One feed's inputs for a fetch, as Sendable values.
///
/// A struct rather than a labelled tuple so it can be handed to a task group task without
/// destructuring it at every call site.
nonisolated struct FeedFetchRequest: Sendable {
    let id: PersistentIdentifier
    let url: String
    let lastModified: String?
    let etag: String?
}

/// A feed whose fetch or parse failed. `Error` so it can ride in a `Result`.
nonisolated struct FeedFailure: Sendable, Error {
    let id: PersistentIdentifier
    let message: String
    /// The request timed out. Background passes use short timeouts and do not count these
    /// against the feed's health (see `SyncPolicy.timeoutsCountAsFailures`).
    var isTimeout = false
    /// The host answered 429. That is the host limiting this app, not the feed being broken,
    /// so it never counts against the feed's health.
    var isRateLimited = false
}

/// Everything the fetch phase learned. Failures are carried rather than dropped so the sync
/// can tell "nothing changed" apart from "nothing worked".
nonisolated struct FetchPhaseResults: Sendable {
    var parsed: [ParsedFeedData] = []
    var failures: [FeedFailure] = []

    /// At least one feed responded — a 304 counts, since the server confirmed freshness.
    var hadAnySuccess: Bool { !parsed.isEmpty }
}

/// What one sync pass actually did.
///
/// Returned so callers can be honest about it: a background refresh that iOS expired
/// part-way through used to be reported as a success *and* recorded as a full sync, which
/// then suppressed the launch sync for two hours while most feeds were still stale.
nonisolated struct SyncOutcome: Sendable, Equatable {
    /// Active feeds the pass set out to fetch.
    var attempted = 0
    /// Feeds whose results were saved, including 304s.
    var committed = 0
    /// Feeds that genuinely failed. Requests cut off by cancellation are not counted.
    var failed = 0
    /// The pass was cancelled (BGTask expiry) before it finished.
    var cancelled = false
    /// Due feeds the pass never got to (deadline or cancellation). Lets the background
    /// handler come back sooner when it could not finish.
    var remaining = 0
}

/// Marks a task as part of the sync pipeline, and guards the work that must stay off-main
/// while it is.
///
/// The parsers and `Texturizer` are legitimately called from the main actor too
/// (`FeedManager.addFeed`, OPML import in `FeedListView`, `RedditPostView`), so they cannot
/// assert `!Thread.isMainThread` unconditionally. Instead the pipeline sets this task-local
/// for its duration and each guarded entry asserts only while it is set. A task-local follows
/// the task across an actor hop, so if a parser is ever made main-actor again the assertion
/// fires on the main thread, inside the parse — the one place the entry-point asserts in
/// `syncAllFeeds` and `insertArticlesInChunks` cannot see.
nonisolated enum SyncIsolation {
    /// True for the duration of `BackgroundFeedSync.syncAllFeeds` and
    /// `OPMLSubscriptionManager.fetchAndParse`, including their child tasks.
    @TaskLocal static var isSyncPipeline = false

    /// The entries that carry the guard.
    enum Site: String, CaseIterable, Sendable {
        case rssParser = "RSSParser.parse"
        case jsonFeedParser = "JSONFeedParser.parse"
        case redditParser = "RedditJSONParser.parse"
        case opmlParser = "OPMLParser.parse"
        case texturizer = "Texturizer.texturize"
    }

    /// The condition the guard traps on, as a value, so it can be tested without trapping.
    static func isViolation(onMainThread: Bool = Thread.isMainThread) -> Bool {
        isSyncPipeline && onMainThread
    }

    /// Call as the first statement of a guarded entry. A no-op outside DEBUG and outside
    /// the sync pipeline.
    static func assertOffMainDuringSync(_ site: Site) {
        #if DEBUG
        guard isSyncPipeline else { return }
        guardedEntries.increment(site)
        assert(!isViolation(), "\(site.rawValue) ran on the main thread during a sync")
        #endif
    }

    #if DEBUG
    /// How many times each guarded entry has run with the marker set.
    ///
    /// Exists so a test can tell that the pipeline really does set the marker. Without it,
    /// deleting the `withValue` in `syncAllFeeds` would leave every assertion above in place
    /// and switched off — an annotation that looks right and does nothing.
    static let guardedEntries = GuardedEntryCounter()

    final class GuardedEntryCounter: Sendable {
        private let counts = OSAllocatedUnfairLock<[Site: Int]>(initialState: [:])

        fileprivate func increment(_ site: Site) {
            counts.withLock { $0[site, default: 0] += 1 }
        }

        func count(_ site: Site) -> Int {
            counts.withLock { $0[site, default: 0] }
        }
    }
    #endif
}

/// Service for background feed syncing
/// Both parsing and database insertion run off the main thread
///
/// `nonisolated` at type level so a member added without an annotation does not land on the
/// main actor by default — `maxConcurrentRequests` did. The async entry points still need
/// `@concurrent` each: `nonisolated` alone would run them on the caller's executor.
nonisolated enum BackgroundFeedSync {

    /// Sync all active feeds
    /// - Parsing and insertion both happen on background threads via a background ModelContext
    ///
    /// - Parameters:
    ///   - policy: which feeds are due and how the pass behaves. Defaults to fetching
    ///     everything, which is what tests and explicit user syncs want.
    ///   - session: injected by tests; otherwise chosen from the policy.
    ///   - now: injected by tests to control staleness.
    ///   - onlyFeedIDs: restrict the pass to these feeds — the "Retry Now" action.
    @discardableResult
    @concurrent nonisolated static func syncAllFeeds(
        container: ModelContainer,
        policy: SyncPolicy = .userInitiated,
        session: URLSession? = nil,
        now: Date = Date(),
        onlyFeedIDs: Set<PersistentIdentifier>? = nil
    ) async -> SyncOutcome {
        let session = session ?? (policy.usesShortTimeouts
            ? ConditionalHTTPClient.backgroundRefreshSession
            : ConditionalHTTPClient.defaultSession)
        #if DEBUG
        // Guards the @concurrent annotations above. This module builds with
        // SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor and SWIFT_APPROACHABLE_CONCURRENCY = YES,
        // which together mean an unannotated — or merely `nonisolated` — async function runs
        // on the caller's executor, i.e. the main thread. Both were true here until measured:
        // parsing, article insertion and the SwiftData save were all main-thread work.
        // If someone drops @concurrent, this trips immediately instead of silently
        // reintroducing a main-thread stall during every sync.
        assert(!Thread.isMainThread, "syncAllFeeds must not run on the main thread")
        #endif
        // Mark everything below, child tasks included, as sync work. The parsers and
        // Texturizer assert against this marker from inside the parse.
        return await SyncIsolation.$isSyncPipeline.withValue(true) {
            await runSync(
                container: container,
                policy: policy,
                session: session,
                now: now,
                onlyFeedIDs: onlyFeedIDs
            )
        }
    }

    /// The body of `syncAllFeeds`, run with the sync marker set.
    @concurrent nonisolated private static func runSync(
        container: ModelContainer,
        policy: SyncPolicy,
        session: URLSession,
        now: Date,
        onlyFeedIDs: Set<PersistentIdentifier>?
    ) async -> SyncOutcome {
        let syncStartTime = Date()
        let syncInterval = Perf.begin(.syncTotal)
        defer { Perf.end(syncInterval) }
        var outcome = SyncOutcome()

        do {
            // Fetch active feeds using a background context
            let context = ModelContext(container)
            let descriptor = FetchDescriptor<Feed>(
                predicate: #Predicate<Feed> { $0.isActive }
            )
            var feeds = try context.fetch(descriptor)

            // Repoint Reddit feeds from the blocked .json endpoint before planning, so the
            // first pass after updating fetches .rss instead of recording a 403 per feed.
            // DatabaseMigration does the same three seconds after launch, too late for a
            // launch pass that no longer waits.
            if DatabaseMigration.repointRedditJSONFeeds(feeds, existingURLs: Set(feeds.map(\.url))) > 0 {
                try? context.save()
            }

            if let onlyFeedIDs {
                feeds = feeds.filter { onlyFeedIDs.contains($0.persistentModelID) }
            }

            // Extract only Sendable values before leaving this context's scope, then plan.
            let snapshots = feeds.map {
                FeedSyncSnapshot(
                    request: FeedFetchRequest(
                        id: $0.persistentModelID,
                        url: $0.url,
                        lastModified: $0.httpLastModified,
                        etag: $0.httpEtag
                    ),
                    // Stores from before lastSyncAttempt existed fall back to the last
                    // success, so an upgrade does not make every feed due at once.
                    lastAttempt: $0.lastSyncAttempt ?? $0.lastFetched,
                    consecutiveFailures: $0.consecutiveSyncFailureCount ?? 0
                )
            }
            let planned = SyncPlanner.select(snapshots, policy: policy, now: now)
            let requests = planned.map(\.request)
            let totalFeeds = requests.count
            outcome.attempted = totalFeeds
            Perf.event(.syncTotal, "\(policy.name): \(totalFeeds) of \(feeds.count) feeds due")

            guard totalFeeds > 0 else {
                return outcome
            }

            // Fetch and commit as a stream. Each result is applied the moment its fetch
            // finishes, so new articles reach the list about one feed-latency into the pass
            // instead of after the slowest feed — previously nothing was saved until every
            // feed had been fetched, which at 300 feeds meant a minute or more of nothing.
            //
            // One writer context, used only from this consuming loop, so writes stay strictly
            // serial even though fetches run concurrently. Never move commits into child tasks.
            let writer = ModelContext(container)
            var anyResponded = false
            var modifiedCount = 0
            var notModifiedCount = 0
            var pendingCommitted = 0   // feeds applied to `writer` but not yet saved
            var pendingFailures = 0    // failure records applied but not yet saved
            var firstCommitAt: Date?

            func flush() {
                guard pendingCommitted + pendingFailures > 0 else { return }
                do {
                    try writer.save()
                    outcome.committed += pendingCommitted
                    if firstCommitAt == nil && pendingCommitted > 0 {
                        let now = Date()
                        firstCommitAt = now
                        let ms = Int(now.timeIntervalSince(syncStartTime) * 1000)
                        Perf.event(.syncInsert, "first commit after \(ms)ms")
                    }
                } catch {
                    // Drop this batch so one bad save cannot poison every later one.
                    Perf.logError("❌ [Sync] Save failed for \(pendingCommitted + pendingFailures) feeds: \(error.localizedDescription)")
                    writer.rollback()
                }
                pendingCommitted = 0
                pendingFailures = 0
            }

            // begin/end around the stream: the interval covers fetching and committing, which
            // interleave and so cannot be timed as separate phases any more.
            let streamInterval = Perf.begin(.syncFetchParse, "\(totalFeeds) feeds")
            var handled = 0
            let deadline = policy.deadline.map { syncStartTime.addingTimeInterval($0) }
            await forEachFetchResult(requests: requests, session: session, deadline: deadline) { result in
                handled += 1
                switch result {
                case .success(let data):
                    anyResponded = true
                    if data.wasModified { modifiedCount += 1 } else { notModifiedCount += 1 }
                    // nil: the feed was deleted mid-sync.
                    guard let inserted = applyFeedResult(data, in: writer) else { return }
                    pendingCommitted += 1
                    // Save at once when there is something new to show (live updates were
                    // chosen over an "N new" affordance); coalesce feeds that changed
                    // nothing visible, so 300 304s cost a handful of saves rather than 300
                    // @Query invalidations.
                    if inserted > 0 || pendingCommitted + pendingFailures >= Self.coalescedSaveBatch {
                        flush()
                    }
                case .failure(let failure):
                    outcome.failed += 1
                    let counts = !failure.isRateLimited
                        && (!failure.isTimeout || policy.timeoutsCountAsFailures)
                    if applyFeedFailure(failure, in: writer, countsAgainstHealth: counts) { pendingFailures += 1 }
                    if pendingCommitted + pendingFailures >= Self.coalescedSaveBatch { flush() }
                }
            }
            flush()
            Perf.end(streamInterval)
            outcome.cancelled = Task.isCancelled
            outcome.remaining = totalFeeds - handled

            Perf.log("📡 [Sync] \(modifiedCount) fetched, \(notModifiedCount) not modified (304), \(outcome.failed) failed, \(outcome.committed) saved")

            // Only claim a successful sync if at least one feed actually responded.
            //
            // This timestamp no longer gates launch (SyncPlanner does, per feed); it remains
            // for FeedManager.getLastSyncDate() and the legacy needsSync(). Historically,
            // writing it after a total failure made the app refuse to retry for two hours.
            //
            // A cancelled pass is never recorded either, even if some feeds were saved: the
            // rest were never fetched, and advancing the date would stop the next launch from
            // finishing the job. Saved feeds answer 304 next time, so the retry is cheap.
            if outcome.cancelled {
                Perf.event(.syncTotal, "cancelled after \(outcome.committed)/\(totalFeeds) feeds — not recording a sync")
                Perf.log("↩️ [Sync] Cancelled; kept \(outcome.committed) of \(totalFeeds) feeds, last-sync date untouched")
            } else if anyResponded {
                UserDefaults.standard.set(syncStartTime, forKey: FeedManager.lastGlobalSyncKey)
                let duration = Date().timeIntervalSince(syncStartTime)
                Perf.log("✅ [Sync] Completed in \(String(format: "%.1f", duration))s")
            } else {
                Perf.event(.syncTotal, "every feed failed — not recording a successful sync")
                Perf.logError("❌ [Sync] All \(totalFeeds) feeds failed; leaving last-sync date untouched so the next launch retries")
            }

        } catch {
            Perf.logError("❌ [Sync] Error: \(error.localizedDescription)")
        }
        return outcome
    }

    /// Maximum feed requests in flight at once.
    static let maxConcurrentRequests = 5

    /// How many article-bearing feeds are inserted before their changes are saved.
    ///
    /// Each save refreshes every `@Query` on the main context, so saving per feed makes a
    /// catch-up refresh the list once per feed. One save for the whole sync is the other
    /// extreme: a single large invalidation, and a failure part-way loses every feed's
    /// work. Five keeps a flush well short of a whole sync.
    static let articleFeedsPerSave = 5

    /// Fetch and parse every feed off the main thread, keeping a fixed number in flight.
    ///
    /// Previously this processed feeds in sequential chunks of five, which made the phase cost
    /// the *sum of each chunk's slowest feed* rather than the slowest feed overall — one
    /// unresponsive feed stalled every feed behind it. Measured on a 31-feed store: 4385ms for
    /// the phase against a 1650ms slowest feed, and later 16.3s when five dead feeds landed in
    /// one chunk and each burned the full 15s request timeout.
    ///
    /// This version starts a replacement task as each one finishes, so a hung feed occupies
    /// one slot and never blocks the others.
    ///
    /// - Parameter session: injected by tests; production uses the timeout-configured default.
    @concurrent nonisolated static func parseAllFeedsInBackground(
        requests: [FeedFetchRequest],
        session: URLSession = ConditionalHTTPClient.defaultSession
    ) async -> FetchPhaseResults {
        var results = FetchPhaseResults()
        results.parsed.reserveCapacity(requests.count)
        await forEachFetchResult(requests: requests, session: session) { result in
            switch result {
            case .success(let data): results.parsed.append(data)
            case .failure(let failure): results.failures.append(failure)
            }
        }
        return results
    }

    /// Saves are coalesced up to this many feeds when nothing new needs showing.
    static let coalescedSaveBatch = 20

    /// The fetch engine: keeps `maxConcurrentRequests` in flight and hands each result to
    /// `handle` as it completes, serially, on the calling task. `syncAllFeeds` commits from
    /// `handle`; `parseAllFeedsInBackground` just collects.
    ///
    /// On cancellation it stops scheduling new work and drains what is in flight; requests
    /// cut off by the cancellation yield nothing rather than a failure.
    @concurrent nonisolated static func forEachFetchResult(
        requests: [FeedFetchRequest],
        session: URLSession = ConditionalHTTPClient.defaultSession,
        deadline: Date? = nil,
        _ handle: (Result<ParsedFeedData, FeedFailure>) -> Void
    ) async {
        #if DEBUG
        assert(!Thread.isMainThread, "forEachFetchResult must not run on the main thread")
        #endif
        guard !requests.isEmpty else { return }

        // Throttled hosts (HostThrottle — Reddit) get one request in flight at a time. The
        // throttle spaces their requests seconds apart, and it waits *inside* the fetch, so a
        // second Reddit request in flight would only sit in a slot doing nothing. Enough Reddit
        // feeds at the head of the queue used to occupy all five slots, stalling every other
        // host behind them. Unthrottled hosts are unaffected.
        let throttleKeys: [String?] = requests.map { request in
            URL(string: request.url).flatMap(HostThrottle.key(for:))
        }

        await withTaskGroup(of: (key: String?, result: Result<ParsedFeedData, FeedFailure>?).self) { group in
            var pending = Array(requests.indices)   // planned order: oldest first
            var busyKeys = Set<String>()
            var inFlight = 0

            /// Start eligible requests, in planned order, until the slots are full.
            func fill() {
                var index = 0
                while inFlight < Self.maxConcurrentRequests && index < pending.count {
                    let candidate = pending[index]
                    let key = throttleKeys[candidate]
                    if let key, busyKeys.contains(key) {
                        index += 1 // this host already has a request out; look further down
                        continue
                    }
                    pending.remove(at: index)
                    if let key { busyKeys.insert(key) }
                    inFlight += 1
                    let request = requests[candidate]
                    group.addTask { (key, await fetchOne(request, session: session)) }
                }
            }

            fill()

            while let (key, result) = await group.next() {
                inFlight -= 1
                if let key { busyKeys.remove(key) }
                if let result { handle(result) } // nil: cancelled before or during the request

                // On cancellation stop scheduling new work, but keep draining what is already
                // in flight — feeds that already succeeded should not be thrown away.
                //
                // Past the deadline, likewise: let in-flight requests land and be saved, start
                // nothing new. The planner hands the rest to the next pass, oldest first.
                guard !Task.isCancelled else { continue }
                if let deadline, Date() >= deadline { continue }
                fill()
            }
        }
    }

    /// One feed's fetch and parse, with the failure boundary and cancellation checks.
    @concurrent nonisolated private static func fetchOne(
        _ request: FeedFetchRequest,
        session: URLSession
    ) async -> Result<ParsedFeedData, FeedFailure>? {
        // Cheap early exit so a cancelled sync stops issuing requests promptly.
        if Task.isCancelled { return nil }

        // A host that has just answered 429 is skipped for the rest of the pass: no request,
        // no recorded attempt, so the feed stays due and the next pass picks it up.
        if let url = URL(string: request.url), await HostThrottle.shared.isPenalized(url) {
            Perf.log("⏭️ [Sync] \(request.url): host is rate limiting; left for the next pass")
            return nil
        }

        let feedInterval = Perf.begin(.syncFeedFetch, request.url)
        defer { Perf.end(feedInterval) }

        do {
            let result = try await fetchAndParseFeed(
                url: request.url,
                lastModified: request.lastModified,
                etag: request.etag,
                session: session
            )
            return .success(ParsedFeedData(
                feedID: request.id,
                articles: result.articles,
                wasModified: result.wasModified,
                newLastModified: result.lastModified,
                newEtag: result.etag,
                finalURL: result.finalURL
            ))
        } catch is CancellationError {
            // Not a feed problem — do not record it against the feed's health.
            return nil
        } catch let error as URLError where error.code == .cancelled {
            // Cancelling the sync cancels in-flight URLSession requests, which surface as
            // URLError.cancelled rather than CancellationError. Every BGTask expiry used to
            // charge a failure to each feed still in flight.
            return nil
        } catch let error as URLError where error.code == .timedOut {
            if Task.isCancelled { return nil }
            return .failure(FeedFailure(id: request.id, message: error.localizedDescription, isTimeout: true))
        } catch let error as HTTPError where error.isRateLimited {
            Perf.logError("❌ [Sync] \(request.url): \(error.localizedDescription)")
            return .failure(FeedFailure(id: request.id, message: error.localizedDescription, isRateLimited: true))
        } catch {
            // Any other error raised after cancellation is a side effect of it, not the feed.
            if Task.isCancelled { return nil }
            // Per-feed failure boundary: one bad feed must never abort the sync. Logged per
            // feed: the summary line's failure count alone does not say which or why.
            Perf.logError("❌ [Sync] \(request.url): \(error.localizedDescription)")
            return .failure(FeedFailure(id: request.id, message: error.localizedDescription))
        }
    }

    /// Result of fetching and parsing a feed with conditional GET support
    nonisolated private struct FetchParseResult {
        let articles: [RSSParser.ParsedArticle]
        let wasModified: Bool
        let lastModified: String?
        let etag: String?
        let finalURL: URL?
    }

    /// Reddit refuses requests without a descriptive User-Agent, for its `.rss` feeds as much
    /// as its `.json` ones.
    static let redditUserAgent = "ios:com.today.app:v1.0 (by /u/TodayApp)"

    nonisolated static func isRedditURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "reddit.com" || host.hasSuffix(".reddit.com")
    }

    /// Fetch and parse a single feed with conditional GET (runs on background thread)
    @concurrent nonisolated private static func fetchAndParseFeed(
        url: String,
        lastModified: String?,
        etag: String?,
        session: URLSession
    ) async throws -> FetchParseResult {
        if url.contains("reddit.com") && url.hasSuffix(".json") {
            return try await fetchRedditFeed(url: url, lastModified: lastModified, etag: etag, session: session)
        } else if isJSONFeed(url) {
            return try await fetchJSONFeed(url: url, lastModified: lastModified, etag: etag, session: session)
        } else {
            return try await fetchWithFallback(url: url, lastModified: lastModified, etag: etag, session: session)
        }
    }

    nonisolated private static func isJSONFeed(_ url: String) -> Bool {
        if url.contains("reddit.com") { return false }
        let lowercased = url.lowercased()
        return lowercased.hasSuffix(".json") ||
               lowercased.hasSuffix(".jsonfeed") ||
               lowercased.contains("feed.json") ||
               lowercased.contains("/feeds/json")
    }

    @concurrent nonisolated private static func fetchRedditFeed(
        url: String,
        lastModified: String?,
        etag: String?,
        session: URLSession
    ) async throws -> FetchParseResult {
        // Scheme allow-list: a stored feed URL predating the ingestion guard could still be
        // `file://`, and this is the point where it would be handed to URLSession.
        guard let feedURL = SafeURL.webOpenable(url) else { throw SyncError.invalidURL }

        let response = try await ConditionalHTTPClient.conditionalFetch(
            url: feedURL,
            lastModified: lastModified,
            etag: etag,
            additionalHeaders: ["User-Agent": redditUserAgent],
            session: session
        )
        try Task.checkCancellation()

        // Handle 304 Not Modified
        guard response.wasModified, let data = response.data else {
            return FetchParseResult(
                articles: [],
                wasModified: false,
                lastModified: lastModified,
                etag: etag,
                finalURL: response.hadPermanentRedirect ? response.finalURL : nil
            )
        }

        let parser = RedditJSONParser()
        // Parse-only interval. The parser call below is deliberately left as a plain
        // statement: wrapping it in a closure would change the isolation it is called
        // from, and the thread it runs on is what this interval is here to report.
        let parseInterval = Perf.beginParse(url)
        defer { Perf.endParse(parseInterval, probe: parser.parseThreadProbe) }
        let (_, _, redditPosts) = try parser.parseSubredditFeed(data: data)
        return FetchParseResult(
            articles: redditPosts.map { $0.toArticle() },
            wasModified: true,
            lastModified: response.lastModified,
            etag: response.etag,
            finalURL: response.hadPermanentRedirect ? response.finalURL : nil
        )
    }

    @concurrent nonisolated private static func fetchJSONFeed(
        url: String,
        lastModified: String?,
        etag: String?,
        session: URLSession
    ) async throws -> FetchParseResult {
        // Scheme allow-list: a stored feed URL predating the ingestion guard could still be
        // `file://`, and this is the point where it would be handed to URLSession.
        guard let feedURL = SafeURL.webOpenable(url) else { throw SyncError.invalidURL }

        let response = try await ConditionalHTTPClient.conditionalFetch(
            url: feedURL,
            lastModified: lastModified,
            etag: etag,
            session: session
        )
        // Parsing is the expensive part; skip it if the sync was cancelled mid-flight.
        try Task.checkCancellation()

        // Handle 304 Not Modified
        guard response.wasModified, let data = response.data else {
            return FetchParseResult(
                articles: [],
                wasModified: false,
                lastModified: lastModified,
                etag: etag,
                finalURL: response.hadPermanentRedirect ? response.finalURL : nil
            )
        }

        let parser = JSONFeedParser()
        let parseInterval = Perf.beginParse(url)
        defer { Perf.endParse(parseInterval, probe: parser.parseThreadProbe) }
        guard try parser.parse(data: data) else { throw SyncError.parsingFailed }

        return FetchParseResult(
            articles: parser.articles,
            wasModified: true,
            lastModified: response.lastModified,
            etag: response.etag,
            finalURL: response.hadPermanentRedirect ? response.finalURL : nil
        )
    }

    @concurrent nonisolated private static func fetchWithFallback(
        url: String,
        lastModified: String?,
        etag: String?,
        session: URLSession
    ) async throws -> FetchParseResult {
        // Scheme allow-list: a stored feed URL predating the ingestion guard could still be
        // `file://`, and this is the point where it would be handed to URLSession.
        guard let feedURL = SafeURL.webOpenable(url) else { throw SyncError.invalidURL }

        let response = try await ConditionalHTTPClient.conditionalFetch(
            url: feedURL,
            lastModified: lastModified,
            etag: etag,
            additionalHeaders: isRedditURL(feedURL) ? ["User-Agent": redditUserAgent] : [:],
            session: session
        )
        // Parsing is the expensive part; skip it if the sync was cancelled mid-flight.
        try Task.checkCancellation()

        // Handle 304 Not Modified
        guard response.wasModified, let data = response.data else {
            return FetchParseResult(
                articles: [],
                wasModified: false,
                lastModified: lastModified,
                etag: etag,
                finalURL: response.hadPermanentRedirect ? response.finalURL : nil
            )
        }

        // Try RSS parser first
        let rssParser = RSSParser()
        let rssInterval = Perf.beginParse(url)
        let rssParsed = rssParser.parse(data: data)
        Perf.endParse(rssInterval, probe: rssParser.parseThreadProbe)
        if rssParsed && !rssParser.articles.isEmpty {
            return FetchParseResult(
                articles: rssParser.articles,
                wasModified: true,
                lastModified: response.lastModified,
                etag: response.etag,
                finalURL: response.hadPermanentRedirect ? response.finalURL : nil
            )
        }

        // Fallback to JSON Feed parser
        let jsonParser = JSONFeedParser()
        let jsonInterval = Perf.beginParse(url)
        let jsonParsed = try? jsonParser.parse(data: data)
        Perf.endParse(jsonInterval, probe: jsonParser.parseThreadProbe)
        if let parsed = jsonParsed, parsed {
            return FetchParseResult(
                articles: jsonParser.articles,
                wasModified: true,
                lastModified: response.lastModified,
                etag: response.etag,
                finalURL: response.hadPermanentRedirect ? response.finalURL : nil
            )
        }

        throw SyncError.parsingFailed
    }

    /// Insert articles using a background ModelContext — does not touch the main actor
    /// Not private: SyncOutcomeTests drives this directly to exercise the deleted-feed path,
    /// which cannot be produced through the normal sync entry point.
    ///
    /// The streaming sync does not use this — it applies each result as its fetch lands and
    /// saves as soon as there is something new to show. This is the batch form: everything
    /// in hand, applied in one go.
    ///
    /// Saves are batched. Article-bearing feeds are flushed every `articleFeedsPerSave`
    /// feeds. Feeds that produced no new article (a 304, or a body with nothing new) do not
    /// count towards a batch and ride along with the next flush. Whatever is left, plus feed
    /// health for `failures`, goes in one final save, which also runs on cancellation.
    ///
    /// - Parameters:
    ///   - failures: feeds whose fetch failed. Recorded here rather than in a pass of their
    ///     own so feed health does not cost a save.
    ///   - afterEachFeed: called with the number of feeds processed so far. Tests use it to
    ///     cancel at an exact point.
    @discardableResult @concurrent nonisolated static func insertArticlesInChunks(
        parsedResults: [ParsedFeedData],
        failures: [FeedFailure] = [],
        container: ModelContainer,
        afterEachFeed: (@Sendable (Int) -> Void)? = nil
    ) async -> InsertionSummary {
        #if DEBUG
        assert(!Thread.isMainThread, "insertArticlesInChunks must not run on the main thread")
        #endif
        // Background context: all writes stay off the main thread.
        // SwiftData notifies @Query observers automatically on save.
        let context = ModelContext(container)
        var summary = InsertionSummary()
        // Article-bearing feeds inserted since the last save.
        var unsavedArticleFeeds = 0

        for (index, feedData) in parsedResults.enumerated() {
            defer { afterEachFeed?(index + 1) }

            // Stop between feeds rather than mid-feed, so no feed is left half-updated.
            if Task.isCancelled {
                Perf.log("↩️ [Sync] Insertion cancelled; saving the feeds already processed")
                break
            }

            // nil: the feed was deleted mid-sync.
            guard let inserted = applyFeedResult(feedData, in: context) else { continue }
            summary.committedFeeds += 1
            summary.insertedArticleCount += inserted
            guard inserted > 0 else { continue }

            // Flush every few article-bearing feeds: not per feed, which refreshed the list
            // once per feed, and not once at the end, which is one large @Query invalidation
            // and loses every feed's work if it fails. A failed flush is logged and the loop
            // carries on, so its changes stay pending and go out with the next one.
            unsavedArticleFeeds += 1
            if unsavedArticleFeeds >= Self.articleFeedsPerSave {
                Self.save(context, label: "batch of \(unsavedArticleFeeds) feeds")
                summary.saveCount += 1
                unsavedArticleFeeds = 0
            }
        }

        // Feed health joins the final flush. Recorded on cancellation too: the failures
        // happened whether or not the insertion ran to the end.
        for failure in failures {
            applyFeedFailure(failure, in: context)
        }

        // The final flush: the last partial batch, every feed that had nothing new, and feed
        // health. Reached on cancellation as well, so the feeds processed before it are kept.
        if context.hasChanges {
            Self.save(context, label: "final flush")
            summary.saveCount += 1
        }
        return summary
    }

    /// What one insertion pass did. Returned so the save cadence can be tested: each save
    /// is one refresh of every `@Query` on the main context.
    nonisolated struct InsertionSummary: Sendable, Equatable {
        var saveCount = 0
        var insertedArticleCount = 0
        /// Feeds whose results were applied, 304s included; deleted feeds are not counted.
        var committedFeeds = 0
    }

    /// Apply one feed's fetch result to `context` without saving: validators, redirect, health
    /// reset, new articles and audio backfill.
    ///
    /// - Returns: the number of articles inserted, or nil if the feed was deleted mid-sync.
    @discardableResult
    nonisolated static func applyFeedResult(_ feedData: ParsedFeedData, in context: ModelContext) -> Int? {
        let feedID = feedData.feedID
        // Fetch rather than context.model(for:), which can hand back an unrealised stub
        // for an identifier that no longer exists — the `as? Feed` cast would then skip
        // the feed silently. A miss here means the feed was deleted mid-sync.
        let matches = (try? context.fetch(FetchDescriptor<Feed>(
            predicate: #Predicate<Feed> { $0.persistentModelID == feedID }
        ))) ?? []
        guard let feed = matches.first else {
            Perf.log("⚠️ [Sync] Feed deleted mid-sync; skipping its results")
            return nil
        }

        // Update cache headers regardless of modification status
        feed.httpLastModified = feedData.newLastModified
        feed.httpEtag = feedData.newEtag

        // Update URL only if there was a permanent redirect. `finalURL` is nil for
        // 302/303/307 precisely so a temporary redirect cannot overwrite a subscription.
        if let newURL = feedData.finalURL {
            feed.url = newURL.absoluteString
        }

        // A response is a success even when unchanged, so clear any recorded failure.
        feed.lastSyncError = nil
        feed.consecutiveSyncFailureCount = 0
        feed.lastSyncAttempt = Date()

        // If feed wasn't modified, just update lastFetched and move on
        if !feedData.wasModified {
            feed.lastFetched = Date()
            return 0
        }

        // Look up only the articles this response could possibly collide with, instead of
        // faulting in the feed's entire history. The old code walked `feed.articles` twice
        // — once for GUID dedup and again for the audio backfill — so insertion cost grew
        // with everything the feed had ever published. U2 indexed `guid` for this.
        let parsedGUIDs = feedData.articles.map(\.guid)
        let colliding = (try? context.fetch(FetchDescriptor<Article>(
            predicate: #Predicate<Article> {
                $0.feed?.persistentModelID == feedID && parsedGUIDs.contains($0.guid)
            }
        ))) ?? []
        let existingByGUID = Dictionary(
            colliding.map { ($0.guid, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // Filter to only new articles
        let newArticles = feedData.articles.filter { existingByGUID[$0.guid] == nil }

        for parsedArticle in newArticles {
            let article = Article(
                title: parsedArticle.title,
                link: parsedArticle.link,
                articleDescription: parsedArticle.description,
                content: parsedArticle.content,
                contentEncoded: parsedArticle.contentEncoded,
                imageUrl: parsedArticle.imageUrl,
                publishedDate: parsedArticle.publishedDate ?? Date(),
                author: parsedArticle.author,
                guid: parsedArticle.guid,
                feed: feed,
                redditSubreddit: parsedArticle.redditSubreddit,
                redditCommentsUrl: parsedArticle.redditCommentsUrl,
                redditPostId: parsedArticle.redditPostId,
                audioUrl: parsedArticle.audioUrl,
                audioDuration: parsedArticle.audioDuration,
                audioType: parsedArticle.audioType
            )
            context.insert(article)
        }

        // Backfill audio onto articles that already existed. One pass over the parsed
        // articles using the GUID map, rather than the old nested loop over every
        // existing article with a linear `first(where:)` inside it — that was
        // O(existing × parsed) and grew with the feed's whole history.
        for parsedArticle in feedData.articles {
            guard let audioUrl = parsedArticle.audioUrl,
                  let existing = existingByGUID[parsedArticle.guid],
                  existing.audioUrl == nil else { continue }
            existing.audioUrl = audioUrl
            existing.audioDuration = parsedArticle.audioDuration
            existing.audioType = parsedArticle.audioType
        }

        feed.lastFetched = Date()
        return newArticles.count
    }

    /// Record a feed's fetch failure on `context` without saving.
    ///
    /// - Parameter countsAgainstHealth: false records the attempt only, so the planner still
    ///   moves on to other feeds, without growing the failure count or error.
    /// - Returns: false if the feed no longer exists.
    @discardableResult
    nonisolated static func applyFeedFailure(
        _ failure: FeedFailure,
        in context: ModelContext,
        countsAgainstHealth: Bool = true
    ) -> Bool {
        let feedID = failure.id
        let matches = (try? context.fetch(FetchDescriptor<Feed>(
            predicate: #Predicate<Feed> { $0.persistentModelID == feedID }
        ))) ?? []
        guard let feed = matches.first else { return false }
        feed.lastSyncAttempt = Date()
        guard countsAgainstHealth else { return true }
        feed.lastSyncError = failure.message
        feed.consecutiveSyncFailureCount = (feed.consecutiveSyncFailureCount ?? 0) + 1
        return true
    }

    /// Save, logging rather than throwing: one feed's save failure must not abort the rest.
    private nonisolated static func save(_ context: ModelContext, label: String) {
        do {
            try context.save()
        } catch {
            Perf.logError("❌ [Sync] Save failed for \(label): \(error.localizedDescription)")
        }
    }

    nonisolated enum SyncError: LocalizedError {
        case invalidURL
        case parsingFailed

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "Invalid feed URL"
            case .parsingFailed: return "Failed to parse feed"
            }
        }
    }
}


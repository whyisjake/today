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
}

/// Everything the fetch phase learned. Failures are carried rather than dropped so the sync
/// can tell "nothing changed" apart from "nothing worked".
nonisolated struct FetchPhaseResults: Sendable {
    var parsed: [ParsedFeedData] = []
    var failures: [FeedFailure] = []

    /// At least one feed responded — a 304 counts, since the server confirmed freshness.
    var hadAnySuccess: Bool { !parsed.isEmpty }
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
    /// - Parameter session: injected by tests; production uses the timeout-configured default.
    @concurrent nonisolated static func syncAllFeeds(
        container: ModelContainer,
        session: URLSession = ConditionalHTTPClient.defaultSession
    ) async {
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
        await SyncIsolation.$isSyncPipeline.withValue(true) {
            await runSync(container: container, session: session)
        }
    }

    /// The body of `syncAllFeeds`, run with the sync marker set.
    @concurrent nonisolated private static func runSync(
        container: ModelContainer,
        session: URLSession
    ) async {
        let syncStartTime = Date()
        let syncInterval = Perf.begin(.syncTotal)
        defer { Perf.end(syncInterval) }

        do {
            // Fetch active feeds using a background context
            let context = ModelContext(container)
            let descriptor = FetchDescriptor<Feed>(
                predicate: #Predicate<Feed> { $0.isActive }
            )
            let activeFeeds = try context.fetch(descriptor)
            // Feeds that keep failing are tried less often (FeedBackoff).
            let feeds = activeFeeds.filter {
                FeedBackoff.shouldFetch(
                    failures: $0.consecutiveSyncFailureCount,
                    lastAttempt: $0.lastFailedSyncAttempt,
                    now: syncStartTime
                )
            }
            if feeds.count < activeFeeds.count {
                Perf.log("⏸️ [Sync] Skipping \(activeFeeds.count - feeds.count) failing feed(s) until their next retry")
            }
            let totalFeeds = feeds.count

            guard totalFeeds > 0 else {
                return
            }

            // Extract only Sendable values before leaving this context's scope
            let requests = feeds.map {
                FeedFetchRequest(
                    id: $0.persistentModelID,
                    url: $0.url,
                    lastModified: $0.httpLastModified,
                    etag: $0.httpEtag
                )
            }

            // PHASE 1: Parse all feeds in background (no SwiftData access)
            let parsedResults = await Perf.measureAsync(.syncFetchParse, "\(totalFeeds) feeds") {
                await parseAllFeedsInBackground(requests: requests, session: session)
            }

            let notModifiedCount = parsedResults.parsed.filter { !$0.wasModified }.count
            let successCount = parsedResults.parsed.filter { $0.wasModified && !$0.articles.isEmpty }.count
            Perf.log("📡 [Sync] \(successCount) fetched, \(notModifiedCount) not modified (304), \(parsedResults.failures.count) failed")

            // PHASE 2: Insert articles using a background ModelContext
            await Perf.measureAsync(.syncInsert) {
                await insertArticlesInChunks(
                    parsedResults: parsedResults.parsed,
                    failures: parsedResults.failures,
                    container: container
                )
            }

            // Only claim a successful sync if at least one feed actually responded.
            //
            // needsSync() gates on this timestamp with a 2-hour window, so writing it after a
            // total failure meant the app refused to retry for two hours precisely when it
            // most needed to — offline at launch, or a DNS blip, and the feeds stay stale.
            if parsedResults.hadAnySuccess {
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
        guard !requests.isEmpty else { return FetchPhaseResults() }

        var results = FetchPhaseResults()
        results.parsed.reserveCapacity(requests.count)

        await withTaskGroup(of: Result<ParsedFeedData, FeedFailure>?.self) { group in
            var next = 0

            // Prime the group.
            while next < min(Self.maxConcurrentRequests, requests.count) {
                let request = requests[next]
                group.addTask { await fetchOne(request, session: session) }
                next += 1
            }

            // Refill as each completes, so the slot count stays constant.
            while let result = await group.next() {
                switch result {
                case .success(let data): results.parsed.append(data)
                case .failure(let failure): results.failures.append(failure)
                case nil: break // cancelled before issuing
                }

                // On cancellation stop scheduling new work, but keep draining what is already
                // in flight — feeds that already succeeded should not be thrown away.
                guard !Task.isCancelled, next < requests.count else { continue }

                let request = requests[next]
                group.addTask { await fetchOne(request, session: session) }
                next += 1
            }
        }

        return results
    }

    /// One feed's fetch and parse, with the failure boundary and cancellation checks.
    @concurrent nonisolated private static func fetchOne(
        _ request: FeedFetchRequest,
        session: URLSession
    ) async -> Result<ParsedFeedData, FeedFailure>? {
        // Cheap early exit so a cancelled sync stops issuing requests promptly.
        if Task.isCancelled { return nil }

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
        } catch {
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

    /// Throws for an HTTP error status. Without this an error page went to the parsers and
    /// was reported as "Failed to parse feed": Reddit's 429s and 403s, and its 404, which is
    /// a well-formed Atom feed titled "Not Found" with no entries.
    nonisolated private static func requireSuccess(_ response: ConditionalHTTPResponse) throws {
        guard let code = response.statusCode, code != 304 else { return }
        guard (200..<300).contains(code) else { throw SyncError.httpStatus(code) }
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
        try requireSuccess(response)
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
        try requireSuccess(response)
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
        try requireSuccess(response)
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

            let feedID = feedData.feedID
            // Fetch rather than context.model(for:), which can hand back an unrealised stub
            // for an identifier that no longer exists — the `as? Feed` cast would then skip
            // the feed silently. A miss here means the feed was deleted mid-sync.
            let matches = (try? context.fetch(FetchDescriptor<Feed>(
                predicate: #Predicate<Feed> { $0.persistentModelID == feedID }
            ))) ?? []
            guard let feed = matches.first else {
                Perf.log("⚠️ [Sync] Feed deleted mid-sync; skipping its results")
                continue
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
            feed.lastFailedSyncAttempt = nil

            // If feed wasn't modified, just update lastFetched and move on. Not saved here:
            // nothing a list shows has changed, so it waits for the next flush.
            if !feedData.wasModified {
                feed.lastFetched = Date()
                continue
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

            summary.insertedArticleCount += newArticles.count
            guard !newArticles.isEmpty else { continue }

            // Flush every few article-bearing feeds: not per feed, which refreshed the list
            // once per feed, and not once at the end, which is one large @Query invalidation
            // and loses every feed's work if it fails. A failed flush is logged and the loop
            // carries on, so its changes stay pending and go out with the next one.
            unsavedArticleFeeds += 1
            if unsavedArticleFeeds >= Self.articleFeedsPerSave {
                Self.save(context, label: "batch ending at \(feed.url)")
                summary.saveCount += 1
                unsavedArticleFeeds = 0
            }
        }

        // Feed health joins the final flush. Recorded on cancellation too: the failures
        // happened whether or not the insertion ran to the end.
        recordFeedHealth(failures: failures, in: context)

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
    }

    /// Save, logging rather than throwing: one feed's save failure must not abort the rest.
    private nonisolated static func save(_ context: ModelContext, label: String) {
        do {
            try context.save()
        } catch {
            Perf.logError("❌ [Sync] Save failed for \(label): \(error.localizedDescription)")
        }
    }

    /// Record per-feed sync health for the feeds that failed. Success is cleared where the
    /// feed's results are applied. Does not save: the caller's final flush does.
    private static func recordFeedHealth(failures: [FeedFailure], in context: ModelContext) {
        for failure in failures {
            let feedID = failure.id
            let matches = (try? context.fetch(FetchDescriptor<Feed>(
                predicate: #Predicate<Feed> { $0.persistentModelID == feedID }
            ))) ?? []
            guard let feed = matches.first else { continue }

            feed.lastSyncError = failure.message
            feed.consecutiveSyncFailureCount = (feed.consecutiveSyncFailureCount ?? 0) + 1
            feed.lastFailedSyncAttempt = Date()
        }
    }

    nonisolated enum SyncError: LocalizedError {
        case invalidURL
        case parsingFailed
        case httpStatus(Int)

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "Invalid feed URL"
            case .parsingFailed: return "Failed to parse feed"
            case .httpStatus(let code): return "HTTP \(code)"
            }
        }
    }
}


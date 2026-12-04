//
//  StaleStoreHarnessTests.swift
//  TodayTests
//
//  Tests for the `-SimulateStaleDays` DEBUG harness.
//
//  The harness exists so "days away, then a full catch-up" can be reproduced from a launch
//  argument alone. What matters is that it leaves the store in exactly that state and
//  nothing else: recent articles gone, older ones untouched, every feed forced to return a
//  full body, and the sync gate open — and that it does the work off the main thread and
//  is finished before the launch sync starts.
//
//  `FeedManager.needsSync()` reads `UserDefaults.standard`, so the test that asserts on it
//  saves and restores the real key.
//

import XCTest
import SwiftData
@testable import Today

final class StaleStoreHarnessTests: XCTestCase {

    private static let syncDateKey = "com.today.lastGlobalSyncDate"

    private var container: ModelContainer!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var savedSyncDate: Any?

    override func setUpWithError() throws {
        try super.setUpWithError()
        let schema = Schema([Feed.self, Article.self, OPMLSubscription.self])
        container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
        suiteName = "StaleStoreHarnessTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        savedSyncDate = UserDefaults.standard.object(forKey: Self.syncDateKey)
    }

    override func tearDownWithError() throws {
        if let savedSyncDate {
            UserDefaults.standard.set(savedSyncDate, forKey: Self.syncDateKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.syncDateKey)
        }
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        container = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func daysAgo(_ days: Double) -> Date {
        now.addingTimeInterval(-days * 86_400)
    }

    /// Two feeds with cache headers, and one article at each of `ages` (days before `now`)
    /// per feed. Returns nothing: tests read the store back through a fresh context.
    private func seed(ages: [Double], before reference: Date? = nil) throws {
        let reference = reference ?? now
        let context = ModelContext(container)
        for feedIndex in 0..<2 {
            let feed = Feed(title: "Feed \(feedIndex)", url: "https://feed\(feedIndex).example.com/rss", category: "Tech")
            feed.httpEtag = "\"etag-\(feedIndex)\""
            feed.httpLastModified = "Wed, 01 Jan 2025 00:00:00 GMT"
            context.insert(feed)
            for age in ages {
                context.insert(Article(
                    title: "Article \(age)",
                    link: "https://feed\(feedIndex).example.com/\(age)",
                    publishedDate: reference.addingTimeInterval(-age * 86_400),
                    guid: "g-\(feedIndex)-\(age)",
                    feed: feed
                ))
            }
        }
        try context.save()
    }

    private func articleDates() throws -> [Date] {
        var descriptor = FetchDescriptor<Article>(sortBy: [SortDescriptor(\.publishedDate, order: .reverse)])
        descriptor.fetchLimit = 1000
        return try ModelContext(container).fetch(descriptor).map(\.publishedDate)
    }

    private func feeds() throws -> [Feed] {
        try ModelContext(container).fetch(FetchDescriptor<Feed>())
    }

    // MARK: - Deletion window

    func testDeletesTheLastNDaysAndLeavesOlderArticlesUntouched() async throws {
        // Newest article is from "today"; 5.5 and 30 days sit outside a 5-day window.
        try seed(ages: [0, 1, 4.9, 5.5, 30])

        let outcome = await StaleStoreHarness.run(days: 5, container: container, defaults: defaults, now: now)

        XCTAssertEqual(outcome.deletedArticles, 6, "three recent articles in each of two feeds")
        let remaining = try articleDates()
        XCTAssertEqual(remaining.count, 4)
        let newest = try XCTUnwrap(remaining.first)
        XCTAssertLessThan(newest, daysAgo(5), "the newest remaining article must be at least five days old")
        XCTAssertEqual(
            remaining,
            [daysAgo(5.5), daysAgo(5.5), daysAgo(30), daysAgo(30)],
            "older articles must survive with their dates unchanged"
        )
    }

    func testDrainsMoreThanOneBatch() async throws {
        // The fetch is bounded by `batchSize`, so a window larger than one batch only
        // empties if the loop keeps going.
        let context = ModelContext(container)
        let feed = Feed(title: "Big", url: "https://big.example.com/rss", category: "Tech")
        context.insert(feed)
        let count = StaleStoreHarness.batchSize + 25
        for index in 0..<count {
            context.insert(Article(
                title: "A\(index)", link: "https://big.example.com/\(index)",
                publishedDate: daysAgo(1), guid: "big-\(index)", feed: feed
            ))
        }
        context.insert(Article(
            title: "Old", link: "https://big.example.com/old",
            publishedDate: daysAgo(40), guid: "big-old", feed: feed
        ))
        try context.save()

        let outcome = await StaleStoreHarness.run(days: 5, container: container, defaults: defaults, now: now)

        XCTAssertEqual(outcome.deletedArticles, count)
        XCTAssertEqual(try articleDates(), [daysAgo(40)])
    }

    func testSecondRunDeletesNothingMore() async throws {
        try seed(ages: [0, 2, 9])

        let first = await StaleStoreHarness.run(days: 5, container: container, defaults: defaults, now: now)
        let afterFirst = try articleDates()
        let second = await StaleStoreHarness.run(days: 5, container: container, defaults: defaults, now: now)

        XCTAssertEqual(first.deletedArticles, 4)
        XCTAssertEqual(second.deletedArticles, 0, "the harness must be idempotent")
        XCTAssertEqual(try articleDates(), afterFirst)
    }

    func testEmptyStoreIsANoOp() async throws {
        let outcome = await StaleStoreHarness.run(days: 5, container: container, defaults: defaults, now: now)
        XCTAssertEqual(outcome.deletedArticles, 0)
        XCTAssertEqual(outcome.clearedFeeds, 0)
    }

    // MARK: - Forcing a full-body sync

    func testClearsCacheHeadersOnEveryFeedAndOpensTheSyncGate() async throws {
        try seed(ages: [0, 9])
        UserDefaults.standard.set(Date(), forKey: Self.syncDateKey)
        let neededSyncBefore = await FeedManager.needsSync()
        XCTAssertFalse(neededSyncBefore, "precondition: a sync just happened")

        let outcome = await StaleStoreHarness.run(days: 5, container: container, defaults: .standard, now: now)

        XCTAssertEqual(outcome.clearedFeeds, 2)
        for feed in try feeds() {
            XCTAssertNil(feed.httpEtag, "\(feed.url) kept its ETag and would answer 304")
            XCTAssertNil(feed.httpLastModified, "\(feed.url) kept Last-Modified and would answer 304")
        }
        let needsSyncAfter = await FeedManager.needsSync()
        XCTAssertTrue(needsSyncAfter)
    }

    // MARK: - Where and when it runs

    @MainActor
    func testRunsOffTheMainThreadEvenWhenCalledFromTheMainActor() async throws {
        try seed(ages: [0])
        let outcome = await StaleStoreHarness.run(days: 5, container: container, defaults: defaults, now: now)
        XCTAssertFalse(outcome.ranOnMainThread)
    }

    func testLaunchRunHasFinishedByTheTimeItsTaskIsAwaited() async throws {
        // The launch sync awaits this task before it starts, so everything the harness
        // does must be complete — and saved — when the await returns.
        // `run` takes `now` from the clock on this path, so seed against the real date.
        try seed(ages: [0, 1, 9], before: Date())
        defaults.set(3, forKey: "SimulateStaleDays")
        defaults.set(Date(), forKey: Self.syncDateKey)

        let task = try XCTUnwrap(StaleStoreHarness.startIfRequested(
            container: container,
            arguments: ["Today", "-SimulateStaleDays", "3"],
            defaults: defaults
        ))
        let outcome = await task.value

        XCTAssertEqual(outcome.days, 3)
        XCTAssertFalse(outcome.ranOnMainThread)
        XCTAssertEqual(outcome.deletedArticles, 4)
        let remaining = try articleDates()
        XCTAssertEqual(remaining.count, 2)
        let cutoff = Date().addingTimeInterval(-3 * 86_400)
        XCTAssertTrue(remaining.allSatisfy { $0 < cutoff }, "deletion must be saved before the sync could start")
        XCTAssertTrue(try feeds().allSatisfy { $0.httpEtag == nil && $0.httpLastModified == nil })
        XCTAssertNil(defaults.object(forKey: Self.syncDateKey))
    }

    // MARK: - Argument handling

    func testArgumentAbsentChangesNothing() throws {
        try seed(ages: [0, 1, 9])
        let syncDate = Date()
        defaults.set(syncDate, forKey: Self.syncDateKey)
        let before = try articleDates()

        let task = StaleStoreHarness.startIfRequested(
            container: container,
            arguments: ["Today", "-ForceSyncOnLaunch"],
            defaults: defaults
        )

        XCTAssertNil(task, "without the argument no run may start")
        XCTAssertEqual(try articleDates(), before)
        XCTAssertTrue(try feeds().allSatisfy { $0.httpEtag != nil && $0.httpLastModified != nil })
        XCTAssertEqual(defaults.object(forKey: Self.syncDateKey) as? Date, syncDate)
    }

    func testRequestedDaysReadsTheValueAndFallsBackToTheDefault() {
        XCTAssertNil(StaleStoreHarness.requestedDays(arguments: ["Today"], defaults: defaults))

        XCTAssertEqual(
            StaleStoreHarness.requestedDays(arguments: ["Today", "-SimulateStaleDays"], defaults: defaults),
            StaleStoreHarness.defaultDays,
            "a bare flag uses the default"
        )

        defaults.set(12, forKey: "SimulateStaleDays")
        XCTAssertEqual(
            StaleStoreHarness.requestedDays(arguments: ["Today", "-SimulateStaleDays", "12"], defaults: defaults),
            12
        )

        defaults.set(-4, forKey: "SimulateStaleDays")
        XCTAssertEqual(
            StaleStoreHarness.requestedDays(arguments: ["Today", "-SimulateStaleDays", "-4"], defaults: defaults),
            StaleStoreHarness.defaultDays,
            "a non-positive count is not a window"
        )
    }
}

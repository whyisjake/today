//
//  PerformanceSignpostsTests.swift
//  TodayTests
//
//  Tests for the Perf instrumentation wrapper.
//
//  Note on scope: OSSignposter does not expose emitted signposts for inspection, so
//  these tests cover what is actually verifiable — that instrumentation is transparent
//  to the code it wraps (values pass through, errors propagate, cancellation-abandoned
//  intervals don't corrupt later ones) and that the phase table has no name collisions.
//  Whether intervals appear correctly on the Instruments timeline is verified manually.
//

import XCTest
@testable import Today

final class PerformanceSignpostsTests: XCTestCase {

    // MARK: - Transparency: measure must not alter the wrapped work

    func testMeasureReturnsBodyValue() {
        let result = Perf.measure(.articleListDerivation) { 42 }
        XCTAssertEqual(result, 42)
    }

    func testMeasurePropagatesThrownError() {
        struct Boom: Error {}

        XCTAssertThrowsError(
            try Perf.measure(.articleListDerivation) { throw Boom() }
        ) { error in
            XCTAssertTrue(error is Boom, "measure must rethrow the body's error unchanged")
        }
    }

    func testMeasureAsyncReturnsBodyValue() async {
        let result = await Perf.measureAsync(.syncTotal) { "done" }
        XCTAssertEqual(result, "done")
    }

    func testMeasureAsyncPropagatesThrownError() async {
        struct Boom: Error {}

        do {
            _ = try await Perf.measureAsync(.syncTotal) { throw Boom() }
            XCTFail("measureAsync should have rethrown")
        } catch {
            XCTAssertTrue(error is Boom, "measureAsync must rethrow the body's error unchanged")
        }
    }

    func testMeasureEndsIntervalEvenWhenBodyThrows() {
        // The interval is ended via `defer`, so a throwing body must not leave it open.
        // If this leaked, the following measure on the same phase would misbehave.
        struct Boom: Error {}
        _ = try? Perf.measure(.syncInsert) { throw Boom() }

        let result = Perf.measure(.syncInsert) { "still works" }
        XCTAssertEqual(result, "still works")
    }

    // MARK: - Abandoned intervals

    func testAbandonedIntervalDoesNotAffectLaterIntervalOfSamePhase() {
        // Simulates a cancelled task: begin without a matching end.
        _ = Perf.begin(.syncFetchParse, "abandoned")

        // A fresh interval on the same phase must still open and close cleanly.
        let second = Perf.begin(.syncFetchParse, "second")
        Perf.end(second)

        let third = Perf.measure(.syncFetchParse) { 7 }
        XCTAssertEqual(third, 7, "an abandoned interval must not corrupt later intervals")
    }

    func testOverlappingIntervalsOfSamePhaseAreIndependent() {
        let first = Perf.begin(.syncFeedFetch, "feed-a")
        let second = Perf.begin(.syncFeedFetch, "feed-b")

        // Ending out of order must be safe — each interval carries its own signpost ID.
        Perf.end(second)
        Perf.end(first)
    }

    // MARK: - Isolation: the wrapper must not move the wrapped work

    /// Sync helper so the reading is not taken through an async-unavailable API.
    nonisolated private static func currentThreadIsMain() -> Bool { Thread.isMainThread }

    @concurrent nonisolated private static func measureAsyncFromConcurrentContext() async -> Bool {
        await Perf.measureAsync(.syncFetchParse) { currentThreadIsMain() }
    }

    @concurrent nonisolated private static func measureFromConcurrentContext() async -> Bool {
        Perf.measure(.syncInsert) { currentThreadIsMain() }
    }

    func testMeasureAsyncBodyRunsOffMainWhenCalledFromConcurrentFunction() async {
        // The app module is main-actor by default. While `Perf` was unannotated,
        // `await Perf.measureAsync` hopped to the main actor and ran its body there, so a
        // signpost wrapped around background work moved that work onto the main thread.
        let ranOnMain = await Self.measureAsyncFromConcurrentContext()
        XCTAssertFalse(ranOnMain, "measureAsync must run its body on the caller's executor")
    }

    func testMeasureBodyRunsOffMainWhenCalledFromConcurrentFunction() async {
        let ranOnMain = await Self.measureFromConcurrentContext()
        XCTAssertFalse(ranOnMain, "measure must run its body on the caller's executor")
    }

    // MARK: - Parse intervals record where the parse body ran

    /// Stands in for a parser left main-actor isolated, as every unannotated type in the
    /// app module is. The probe is written from inside `parse`, the way the real parsers
    /// write theirs.
    @MainActor private final class MainActorParserStub {
        nonisolated let parseThreadProbe = Perf.ParseThreadProbe()
        func parse() -> Bool {
            parseThreadProbe.recordCurrentThread()
            return true
        }
    }

    private final class NonisolatedParserStub: Sendable {
        let parseThreadProbe = Perf.ParseThreadProbe()
        nonisolated func parse() -> Bool {
            parseThreadProbe.recordCurrentThread()
            return true
        }
    }

    @concurrent nonisolated private static func parseIntervalAroundMainActorStub() async -> Bool? {
        let stub = await MainActorParserStub()
        let interval = Perf.beginParse("main-actor stub")
        _ = await stub.parse()
        return Perf.endParse(interval, probe: stub.parseThreadProbe)
    }

    @concurrent nonisolated private static func parseIntervalAroundNonisolatedStub() async -> Bool? {
        let stub = NonisolatedParserStub()
        let interval = Perf.beginParse("nonisolated stub")
        _ = stub.parse()
        return Perf.endParse(interval, probe: stub.parseThreadProbe)
    }

    func testParseIntervalRecordsMainForAMainActorParserCalledFromConcurrentFunction() async {
        // The call site is @concurrent and therefore off-main. A reading taken there would
        // say "off-main" here too, which is the mistake this interval exists to avoid.
        let recorded = await Self.parseIntervalAroundMainActorStub()
        XCTAssertEqual(recorded, true, "the interval must report the thread the parse body ran on")
    }

    func testParseIntervalRecordsOffMainForANonisolatedParser() async {
        let recorded = await Self.parseIntervalAroundNonisolatedStub()
        XCTAssertEqual(recorded, false)
    }

    func testParseIntervalRecordsUnknownWhenNoParseBodyRan() {
        // A parser that threw before reaching its entry point, or was never called.
        let interval = Perf.beginParse("never parsed")
        XCTAssertNil(Perf.endParse(interval, probe: Perf.ParseThreadProbe()))
    }

    func testRealParsersRecordTheThreadTheyParsedOn() {
        // Pins the wiring: each parser entry the sync pipeline calls writes its probe.
        let rss = RSSParser()
        XCTAssertNil(rss.parseThreadProbe.ranOnMainThread)
        _ = rss.parse(data: Data("<rss><channel></channel></rss>".utf8))
        XCTAssertEqual(rss.parseThreadProbe.ranOnMainThread, Thread.isMainThread)

        let json = JSONFeedParser()
        _ = try? json.parse(data: Data("{}".utf8))
        XCTAssertEqual(json.parseThreadProbe.ranOnMainThread, Thread.isMainThread)

        let reddit = RedditJSONParser()
        _ = try? reddit.parseSubredditFeed(data: Data("{}".utf8))
        XCTAssertEqual(reddit.parseThreadProbe.ranOnMainThread, Thread.isMainThread)
    }

    // MARK: - Phase table integrity

    func testEveryPhaseHasANonEmptyName() {
        for phase in PerfPhase.allCases {
            let name = String(describing: phase.name)
            XCTAssertFalse(name.isEmpty, "\(phase) has an empty signpost name")
        }
    }

    func testPhaseNamesAreUnique() {
        // Guards against copy-paste collisions in the name switch, which would make two
        // different phases indistinguishable on the timeline.
        let names = PerfPhase.allCases.map { String(describing: $0.name) }
        XCTAssertEqual(
            names.count,
            Set(names).count,
            "duplicate signpost names found: \(names.sorted())"
        )
    }

    func testEveryPhaseHasAPositiveLogThreshold() {
        for phase in PerfPhase.allCases {
            XCTAssertGreaterThan(
                phase.logThreshold,
                .zero,
                "\(phase) has a non-positive log threshold, which would log every call"
            )
        }
    }

    // MARK: - Point events

    func testEventAndLogDoNotCrash() {
        // Smoke coverage: these are fire-and-forget, but a malformed interpolation
        // would trap at runtime rather than fail to compile.
        Perf.event(.syncTotal, "every feed failed")
        Perf.log("sync completed")
        Perf.logError("sync error")
    }
}

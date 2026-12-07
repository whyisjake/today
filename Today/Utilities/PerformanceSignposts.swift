//
//  PerformanceSignposts.swift
//  Today
//
//  Centralized OSSignposter instrumentation for launch, sync, and article-list
//  derivation.
//
//  Why signposts instead of print/CFAbsoluteTimeGetCurrent: intervals show up on the
//  Instruments timeline alongside the main-thread trace, and they cost effectively
//  nothing when nothing is recording — so they are safe to leave in release builds.
//  A `print` costs string formatting unconditionally and is invisible in Instruments.
//

import Foundation
import os

/// The phases we measure. Keep this list small and meaningful — a signpost nobody
/// reads is just noise on the timeline.
///
/// `nonisolated` because this module is main-actor by default. See the note on `Perf`.
nonisolated enum PerfPhase: CaseIterable {
    // Launch
    case appInit
    /// `TodayApp.init` to the first article list on screen with rows in it: the number
    /// the reader feels as "launch". Ended by `Perf.markFirstListShown`.
    case launchToFirstList
    case defaultFeedSetup
    case databaseMigration
    case plainTextBackfill

    // Sync
    case syncTotal
    case syncFetchParse
    case syncFeedFetch
    case syncFeedParse
    case syncInsert
    case syncOPML

    // Read path
    case articleListDerivation
    case articleCountAggregate

    // Debug harness
    case staleStoreHarness

    var name: StaticString {
        switch self {
        case .appInit: return "app-init"
        case .launchToFirstList: return "launch-to-first-list"
        case .defaultFeedSetup: return "default-feed-setup"
        case .databaseMigration: return "database-migration"
        case .plainTextBackfill: return "plain-text-backfill"
        case .syncTotal: return "sync-total"
        case .syncFetchParse: return "sync-fetch-parse"
        case .syncFeedFetch: return "sync-feed-fetch"
        case .syncFeedParse: return "sync-feed-parse"
        case .syncInsert: return "sync-insert"
        case .syncOPML: return "sync-opml"
        case .articleListDerivation: return "article-list-derivation"
        case .articleCountAggregate: return "article-count-aggregate"
        case .staleStoreHarness: return "stale-store-harness"
        }
    }

    /// Durations above this are logged to Console as well as emitted as a signpost, so
    /// a regression is visible without attaching Instruments. Mirrors the 10ms threshold
    /// that was already being applied by hand in ContentView.
    var logThreshold: Duration {
        switch self {
        case .articleListDerivation, .articleCountAggregate:
            return .milliseconds(10)
        case .launchToFirstList:
            // Effectively always logged: it happens once per launch and is the headline
            // number. Positive, as PerformanceSignpostsTests requires of every phase.
            return .nanoseconds(1)
        case .appInit, .defaultFeedSetup:
            return .milliseconds(50)
        case .syncFeedParse:
            // Low on purpose: parse time has to be readable per feed, apart from network
            // time, from the log stream alone. A parse this short is not worth a line.
            return .milliseconds(1)
        default:
            return .milliseconds(250)
        }
    }
}

/// Performance instrumentation entry point.
///
/// Typical use:
/// ```
/// let result = Perf.measure(.articleListDerivation) { derive() }
/// ```
/// or, when the work spans suspension points:
/// ```
/// await Perf.measureAsync(.syncTotal) { await sync() }
/// ```
/// For work whose begin and end are not lexically adjacent, use `begin`/`end`.
///
/// `nonisolated`, and it has to stay that way. This module builds with
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, so an unannotated `Perf` was main-actor
/// isolated: every call from the `@concurrent` sync pipeline hopped to the main actor, and
/// `measure`/`measureAsync` ran their *body* there. A signpost wrapped around background
/// work moved that work onto the main thread. Nonisolated, the synchronous entry points
/// run on the calling thread and `measureAsync` runs on the caller's executor.
/// `PerformanceSignpostsTests` pins both.
nonisolated enum Perf {
    private static let subsystem = "com.today"

    static let signposter = OSSignposter(subsystem: subsystem, category: "performance")
    private static let logger = Logger(subsystem: subsystem, category: "performance")

    /// A single in-flight interval.
    ///
    /// Each interval carries its own signpost ID, so overlapping or abandoned intervals
    /// with the same phase name cannot be confused for one another. An interval that is
    /// begun and never ended (a cancelled task, an early return) simply never emits its
    /// end event — it holds no shared state and cannot corrupt a later interval.
    struct Interval {
        let phase: PerfPhase
        fileprivate let id: OSSignpostID
        fileprivate let state: OSSignpostIntervalState
        fileprivate let started: ContinuousClock.Instant
        /// The message `begin` was given, repeated in the Console line when `end` has none.
        /// Before this, "article-list-derivation took 2317.9ms" did not say over how many
        /// rows.
        fileprivate let beginMessage: String?
    }

    // MARK: - Interval API

    static func begin(_ phase: PerfPhase, _ message: String? = nil) -> Interval {
        let id = signposter.makeSignpostID()
        let state: OSSignpostIntervalState
        if let message {
            state = signposter.beginInterval(phase.name, id: id, "\(message, privacy: .public)")
        } else {
            state = signposter.beginInterval(phase.name, id: id)
        }
        return Interval(phase: phase, id: id, state: state, started: .now, beginMessage: message)
    }

    static func end(_ interval: Interval, _ message: String? = nil) {
        let elapsed = ContinuousClock.Instant.now - interval.started

        if let message {
            signposter.endInterval(interval.phase.name, interval.state, "\(message, privacy: .public)")
        } else {
            signposter.endInterval(interval.phase.name, interval.state)
        }

        guard elapsed > interval.phase.logThreshold else { return }
        let name = String(describing: interval.phase.name)
        let ms = Double(elapsed.components.attoseconds) / 1e15
            + Double(elapsed.components.seconds) * 1000
        if let message = message ?? interval.beginMessage {
            logger.info("⏱️ \(name, privacy: .public) took \(ms, format: .fixed(precision: 1))ms — \(message, privacy: .public)")
        } else {
            logger.info("⏱️ \(name, privacy: .public) took \(ms, format: .fixed(precision: 1))ms")
        }
    }

    // MARK: - Scoped measurement

    @discardableResult
    static func measure<T>(_ phase: PerfPhase, _ message: String? = nil, _ body: () throws -> T) rethrows -> T {
        let interval = begin(phase, message)
        defer { end(interval) }
        return try body()
    }

    @discardableResult
    static func measureAsync<T>(
        _ phase: PerfPhase,
        _ message: String? = nil,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let interval = begin(phase, message)
        defer { end(interval) }
        return try await body()
    }

    // MARK: - Parse intervals

    /// Records which thread a parse body ran on.
    ///
    /// The reading is taken *inside* the parser, by the parser, and handed back through
    /// this box. Reading `Thread.isMainThread` at the call site would say nothing: the
    /// caller is a `@concurrent` function and is off the main thread whatever the parser
    /// does, which is exactly how a main-actor parser went unnoticed behind entry-point
    /// asserts.
    final class ParseThreadProbe: Sendable {
        private let ranOnMain = OSAllocatedUnfairLock<Bool?>(initialState: nil)

        init() {}

        /// Call as the first statement of the parse body.
        func recordCurrentThread() {
            let isMain = Thread.isMainThread
            ranOnMain.withLock { $0 = isMain }
        }

        /// `nil` until a parse body has recorded a reading.
        var ranOnMainThread: Bool? {
            ranOnMain.withLock { $0 }
        }
    }

    /// An in-flight `sync-feed-parse` interval.
    struct ParseInterval {
        fileprivate let interval: Interval
        fileprivate let label: String
    }

    /// Begin a parse-only interval, so parse time is measurable apart from network time.
    ///
    /// Use `beginParse`/`endParse` around the parser call rather than a closure-taking
    /// wrapper: a closure would change the isolation context the parser is called from,
    /// and with it the thing being observed.
    static func beginParse(_ label: String) -> ParseInterval {
        ParseInterval(interval: begin(.syncFeedParse, label), label: label)
    }

    /// End a parse interval, recording where the parse body ran as `main=true|false|unknown`.
    /// Returns the reading so tests can assert on what the interval recorded.
    @discardableResult
    static func endParse(_ parse: ParseInterval, probe: ParseThreadProbe) -> Bool? {
        let ranOnMain = probe.ranOnMainThread
        let thread = ranOnMain.map { $0 ? "true" : "false" } ?? "unknown"
        end(parse.interval, "main=\(thread) \(parse.label)")
        return ranOnMain
    }

    // MARK: - Launch

    private static let launchLock = NSLock()
    nonisolated(unsafe) private static var launchInterval: Interval?
    nonisolated(unsafe) private static var launchStarted: ContinuousClock.Instant?
    nonisolated(unsafe) private static var hasShownFirstList = false

    /// Start of `launch-to-first-list`. Called first thing in `TodayApp.init`.
    static func markLaunchStarted() {
        launchLock.withLock {
            guard launchInterval == nil, !hasShownFirstList else { return }
            launchInterval = begin(.launchToFirstList)
            launchStarted = .now
        }
    }

    /// A step on the way to the first list, logged as time since launch:
    /// `🚀 launch +812ms: window resolved`. Silent once the first list has been shown, so
    /// the same call sites cost nothing for the rest of the session.
    static func launchMilestone(_ name: @autoclosure () -> String) {
        let started: ContinuousClock.Instant? = launchLock.withLock {
            hasShownFirstList ? nil : launchStarted
        }
        guard let started else { return }
        let elapsed = ContinuousClock.Instant.now - started
        let ms = Double(elapsed.components.attoseconds) / 1e15
            + Double(elapsed.components.seconds) * 1000
        let label = name()
        signposter.emitEvent("launch-milestone", "\(label, privacy: .public)")
        logger.info("🚀 launch +\(ms, format: .fixed(precision: 0))ms: \(label, privacy: .public)")
    }

    /// End of `launch-to-first-list`, from whichever list first appears with rows. Only
    /// the first call in a process counts.
    static func markFirstListShown(_ surface: String) {
        let interval: Interval? = launchLock.withLock {
            guard !hasShownFirstList else { return nil }
            hasShownFirstList = true
            defer { launchInterval = nil }
            return launchInterval
        }
        if let interval {
            end(interval, surface)
        }
    }

    // MARK: - Point events

    /// A one-off marker on the timeline — use for things with no duration, like
    /// "sync decided every feed failed".
    static func event(_ phase: PerfPhase, _ message: String) {
        signposter.emitEvent(phase.name, "\(message, privacy: .public)")
        logger.info("\(String(describing: phase.name), privacy: .public): \(message, privacy: .public)")
    }

    /// Durable log line for outcomes worth keeping regardless of whether Instruments
    /// is attached. Replaces the `print` calls that were on the sync path.
    static func log(_ message: String) {
        logger.info("\(message, privacy: .public)")
    }

    static func logError(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }
}

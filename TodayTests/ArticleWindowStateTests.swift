//
//  ArticleWindowStateTests.swift
//  TodayTests
//
//  ArticleWindowState decides which window a list shows: Today, "Latest from <date>" when
//  the normal window is empty, or the empty state. It is a value with one transition
//  function, so every arrow in the plan's state diagram is pinned here without a view.
//
//  The first half drives the transition function with hand-built resolutions. The second
//  half runs the real resolver against an in-memory store, for the rules that are only
//  true of the two together (podcasts, hide-read, and "a window switch never selects or
//  marks read").
//
//  A fixed `now` and a UTC calendar keep day boundaries independent of the machine's
//  time zone. `now` is 07:33 UTC.
//

import XCTest
import SwiftData
@testable import Today

@MainActor
final class ArticleWindowStateTests: XCTestCase {

    private typealias State = ArticleWindowState

    private let now = Date(timeIntervalSince1970: 1_760_000_000) // 2025-10-09T07:33:20Z, a Thursday
    private let day: TimeInterval = 86_400
    private let hour: TimeInterval = 3_600

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func fallback(_ date: Date) -> ArticleQuery.WindowResolution {
        .fallback(anchor: date, dayStart: utc.startOfDay(for: date))
    }

    private func bounds(_ state: State, file: StaticString = #filePath, line: UInt = #line) -> State.FallbackBounds? {
        guard case .latest(let bounds) = state.mode else {
            XCTFail("expected Latest, got \(state.mode)", file: file, line: line)
            return nil
        }
        return bounds
    }

    /// A state resolved to "Latest from three days ago".
    private func latestState() -> State {
        var state = State(referenceDate: now)
        _ = state.handle(.resolved(fallback(anchor), selection: .all, now: now))
        return state
    }

    /// The same, with newer articles waiting behind the control and a sync running.
    private func latestNewerState() -> State {
        var state = latestState()
        _ = state.handle(.syncStarted(now: now))
        _ = state.handle(.probeChanged(found: true))
        return state
    }

    private var anchor: Date { now.addingTimeInterval(-3 * day) }

    // MARK: - Resolving

    func testStartsResolvingSoNothingListShapedIsShownBeforeTheFirstResolve() {
        let state = State(referenceDate: now)
        XCTAssertEqual(state.mode, .resolving)
        XCTAssertFalse(state.showsNewArticlesControl)
    }

    func testResolveWithTodayEntersToday() {
        var state = State(referenceDate: now)
        XCTAssertEqual(state.handle(.resolved(.today, selection: .all, now: now)), .none)
        XCTAssertEqual(state.mode, .today)
    }

    func testResolveWithAnAnchorEntersLatestBoundedByTheAnchorDay() throws {
        let state = latestState()
        let bounds = try XCTUnwrap(bounds(state))
        XCTAssertEqual(bounds.lowerBound, utc.startOfDay(for: anchor))
        XCTAssertEqual(bounds.dayStart, utc.startOfDay(for: anchor))
        XCTAssertEqual(bounds.anchor, anchor)
        XCTAssertFalse(bounds.isExtended)
        XCTAssertFalse(state.showsNewArticlesControl)
        XCTAssertTrue(state.canLoadPrevious)
    }

    func testResolveWithNothingEntersEmpty() {
        var state = State(referenceDate: now)
        XCTAssertEqual(state.handle(.resolved(.empty, selection: .all, now: now)), .none)
        XCTAssertEqual(state.mode, .empty)
    }

    func testResolveMovesTheReferenceDateInTheSameStep() {
        var state = State(referenceDate: now)
        let later = now.addingTimeInterval(2 * day)
        _ = state.handle(.resolved(.today, selection: .all, now: later))
        XCTAssertEqual(state.referenceDate, later)
        XCTAssertEqual(state.probeReferenceDate, later)
    }

    // MARK: - Latest and the probe

    func testProbeHitDuringSyncShowsTheControlAndLeavesTheBoundsUnchanged() {
        var state = latestState()
        let before = state.mode
        _ = state.handle(.syncStarted(now: now))

        XCTAssertEqual(state.handle(.probeChanged(found: true)), .none)

        XCTAssertEqual(state.mode, before)
        XCTAssertTrue(state.showsNewArticlesControl)
    }

    func testProbeMissClearsTheControl() {
        var state = latestNewerState()
        XCTAssertEqual(state.handle(.probeChanged(found: false)), .none)
        XCTAssertFalse(state.showsNewArticlesControl)
    }

    func testSyncEndAtTopWithNothingOpenedRequestsAReResolve() {
        var state = latestNewerState()
        XCTAssertEqual(state.handle(.syncEnded(now: now)), .resolve)
    }

    func testSyncEndAfterOpeningAnArticleStaysPut() {
        var state = latestNewerState()
        let before = state.mode
        _ = state.handle(.articleOpened)

        XCTAssertEqual(state.handle(.syncEnded(now: now)), .none)
        XCTAssertEqual(state.mode, before)
        XCTAssertTrue(state.showsNewArticlesControl)
    }

    func testSyncEndWhenScrolledAwayFromTheTopStaysPut() {
        var state = latestNewerState()
        let before = state.mode
        _ = state.handle(.firstRowDisappeared)

        XCTAssertEqual(state.handle(.syncEnded(now: now)), .none)
        XCTAssertEqual(state.mode, before)
        XCTAssertTrue(state.showsNewArticlesControl)
    }

    /// Scrolling back to the top is not a moment the list may move at: only sync end,
    /// scene active and the tap are.
    func testReturningToTheTopAfterSyncEndDoesNotMoveTheList() {
        var state = latestNewerState()
        _ = state.handle(.firstRowDisappeared)
        _ = state.handle(.syncEnded(now: now))

        XCTAssertEqual(state.handle(.firstRowAppeared), .none)
        XCTAssertTrue(state.showsNewArticlesControl)
    }

    func testTapOnTheControlRequestsAReResolveRegardlessOfPosition() {
        var state = latestNewerState()
        _ = state.handle(.firstRowDisappeared)
        _ = state.handle(.articleOpened)
        XCTAssertEqual(state.handle(.newArticlesTapped), .resolve)
    }

    func testSyncEndInLatestWithNoProbeHitChangesNothing() {
        var state = latestState()
        _ = state.handle(.syncStarted(now: now))
        let before = state.mode

        XCTAssertEqual(state.handle(.syncEnded(now: now.addingTimeInterval(60))), .none)

        XCTAssertEqual(state.mode, before)
        XCTAssertFalse(state.showsNewArticlesControl)
    }

    /// The probe is clamped to a reference date so a future-dated row cannot raise the
    /// control. Sync start and end move that clamp forward, so an article published while
    /// the app was open is still found.
    func testSyncStartAndEndMoveTheProbeClampButNotTheWindowReference() {
        var state = latestState()
        let started = now.addingTimeInterval(120)
        let ended = now.addingTimeInterval(180)

        _ = state.handle(.syncStarted(now: started))
        XCTAssertEqual(state.probeReferenceDate, started)
        _ = state.handle(.syncEnded(now: ended))
        XCTAssertEqual(state.probeReferenceDate, ended)

        XCTAssertEqual(state.referenceDate, now)
    }

    /// The probe result that follows the clamp moving at sync end arrives after the sync
    /// has finished. It gets the same at-top and not-engaged rule sync end applies.
    func testProbeHitAfterSyncEndFollowsTheSyncEndRule() {
        var atTop = latestState()
        _ = atTop.handle(.syncStarted(now: now))
        _ = atTop.handle(.syncEnded(now: now))
        XCTAssertEqual(atTop.handle(.probeChanged(found: true)), .resolve)

        var engaged = latestState()
        _ = engaged.handle(.articleOpened)
        XCTAssertEqual(engaged.handle(.probeChanged(found: true)), .none)
        XCTAssertTrue(engaged.showsNewArticlesControl)

        var scrolled = latestState()
        _ = scrolled.handle(.firstRowDisappeared)
        XCTAssertEqual(scrolled.handle(.probeChanged(found: true)), .none)
        XCTAssertTrue(scrolled.showsNewArticlesControl)
    }

    func testReResolveFromLatestNewerToANewerDayEntersLatestWithTheNewerAnchor() throws {
        var state = latestNewerState()
        _ = state.handle(.articleOpened)
        let newer = now.addingTimeInterval(-2 * day)

        XCTAssertEqual(state.handle(.newArticlesTapped), .resolve)
        _ = state.handle(.resolved(fallback(newer), selection: .all, now: now))

        let bounds = try XCTUnwrap(bounds(state))
        XCTAssertEqual(bounds.anchor, newer)
        XCTAssertEqual(bounds.lowerBound, utc.startOfDay(for: newer))
        XCTAssertFalse(state.showsNewArticlesControl)
        XCTAssertFalse(state.isEngaged, "a new fallback has not been engaged with yet")
    }

    /// A re-resolve can come back with the anchor it already had, when the only newer row
    /// is one the resolver ignores. The control must not be lost: the probe result has not
    /// changed, so nothing would raise it again.
    func testReResolveToTheSameAnchorKeepsTheControlAndEngagement() throws {
        var state = latestNewerState()
        _ = state.handle(.articleOpened)

        _ = state.handle(.resolved(fallback(anchor), selection: .all, now: now))

        XCTAssertEqual(try XCTUnwrap(bounds(state)).anchor, anchor)
        XCTAssertTrue(state.showsNewArticlesControl)
        XCTAssertTrue(state.isEngaged)
    }

    func testReResolveFromLatestNewerToTodayEntersToday() {
        var state = latestNewerState()
        _ = state.handle(.syncEnded(now: now))
        _ = state.handle(.resolved(.today, selection: .all, now: now))

        XCTAssertEqual(state.mode, .today)
        XCTAssertFalse(state.showsNewArticlesControl)
    }

    // MARK: - Load Previous and the display filters

    func testLoadPreviousMovesOnlyTheLowerBound() throws {
        var state = latestState()
        let previous = now.addingTimeInterval(-6 * day)

        XCTAssertEqual(state.handle(.loadedPrevious(fallback(previous))), .none)

        let bounds = try XCTUnwrap(bounds(state))
        XCTAssertEqual(bounds.lowerBound, utc.startOfDay(for: previous))
        XCTAssertEqual(bounds.dayStart, utc.startOfDay(for: anchor))
        XCTAssertEqual(bounds.anchor, anchor)
        XCTAssertTrue(bounds.isExtended)
    }

    func testDisplayFilterChangeKeepsAnExtendedLowerBoundAndRequestsNoResolve() {
        var state = latestState()
        _ = state.handle(.loadedPrevious(fallback(now.addingTimeInterval(-6 * day))))
        let extended = state

        // Search, hide-read and favourites-only all arrive as this one event.
        XCTAssertEqual(state.handle(.displayFilterChanged), .none)
        XCTAssertEqual(state, extended)
    }

    func testLoadPreviousWithNothingEarlierHidesTheButtonAndKeepsTheBounds() {
        var state = latestState()
        let before = state.mode

        XCTAssertEqual(state.handle(.loadedPrevious(.empty)), .none)

        XCTAssertEqual(state.mode, before)
        XCTAssertFalse(state.canLoadPrevious)
    }

    func testFirstRowAppearingCollapsesAnExtendedRangeBackToTheAnchorDay() throws {
        var state = latestState()
        _ = state.handle(.firstRowDisappeared)
        _ = state.handle(.loadedPrevious(fallback(now.addingTimeInterval(-6 * day))))
        _ = state.handle(.loadedPrevious(.empty))

        XCTAssertEqual(state.handle(.firstRowAppeared), .none)

        let bounds = try XCTUnwrap(bounds(state))
        XCTAssertEqual(bounds.lowerBound, utc.startOfDay(for: anchor))
        XCTAssertEqual(bounds.anchor, anchor)
        XCTAssertTrue(state.canLoadPrevious, "the collapsed range has earlier days again")
        XCTAssertTrue(state.isAtTop)
    }

    func testLoadPreviousOutsideLatestIsIgnored() {
        var state = State(referenceDate: now)
        _ = state.handle(.resolved(.today, selection: .all, now: now))
        XCTAssertEqual(state.handle(.loadedPrevious(fallback(anchor))), .none)
        XCTAssertEqual(state.mode, .today)
    }

    // MARK: - Category and Alt

    func testCategoryChangeInLatestRequestsAReResolveAndClearsEngaged() {
        var state = latestNewerState()
        _ = state.handle(.articleOpened)
        XCTAssertTrue(state.isEngaged)

        XCTAssertEqual(state.handle(.visibilityChanged), .resolve)
        XCTAssertFalse(state.isEngaged)
    }

    func testCategoryChangeReResolvesFromEveryMode() {
        var today = State(referenceDate: now)
        _ = today.handle(.resolved(.today, selection: .all, now: now))
        XCTAssertEqual(today.handle(.visibilityChanged), .resolve)

        var empty = State(referenceDate: now)
        _ = empty.handle(.resolved(.empty, selection: .all, now: now))
        XCTAssertEqual(empty.handle(.visibilityChanged), .resolve)
    }

    /// The re-resolve after a filter change always starts from the anchor day, even when
    /// the new filter happens to share the old anchor article.
    func testResolveAfterACategoryChangeDropsAnExtendedLowerBound() throws {
        var state = latestState()
        _ = state.handle(.loadedPrevious(fallback(now.addingTimeInterval(-6 * day))))
        _ = state.handle(.loadedPrevious(.empty))

        _ = state.handle(.visibilityChanged)
        _ = state.handle(.resolved(fallback(anchor), selection: .category("News"), now: now))

        let bounds = try XCTUnwrap(bounds(state))
        XCTAssertFalse(bounds.isExtended)
        XCTAssertTrue(state.canLoadPrevious)
    }

    // MARK: - Scene active and day change

    func testSceneActiveInTodayOnTheSameDayChangesNothing() {
        var state = State(referenceDate: now)
        _ = state.handle(.resolved(.today, selection: .all, now: now))
        let before = state

        XCTAssertEqual(state.handle(.sceneBecameActive(now: now.addingTimeInterval(2 * hour), calendar: utc)), .none)
        XCTAssertEqual(state, before)
    }

    func testSceneActiveAfterADayChangeEntersLatestInOneStepWithNoIntermediateEmpty() throws {
        var state = State(referenceDate: now)
        _ = state.handle(.resolved(.today, selection: .all, now: now))
        let fourDaysOn = now.addingTimeInterval(4 * day)

        XCTAssertEqual(state.handle(.sceneBecameActive(now: fourDaysOn, calendar: utc)), .resolve)
        // Until the resolve lands the list is still the one it was: no Empty, no Resolving,
        // and the old reference date, so the old window is what is on screen.
        XCTAssertEqual(state.mode, .today)
        XCTAssertEqual(state.referenceDate, now)

        _ = state.handle(.resolved(fallback(now), selection: .all, now: fourDaysOn))
        XCTAssertEqual(try XCTUnwrap(bounds(state)).anchor, now)
        XCTAssertEqual(state.referenceDate, fourDaysOn)
    }

    func testDayChangeInTodayRequestsAReResolve() {
        var state = State(referenceDate: now)
        _ = state.handle(.resolved(.today, selection: .all, now: now))
        XCTAssertEqual(state.handle(.dayChanged(now: now.addingTimeInterval(day))), .resolve)
        XCTAssertEqual(state.mode, .today)
    }

    func testSceneActiveInLatestNewerFollowsTheAtTopAndEngagedRule() {
        var atTop = latestNewerState()
        _ = atTop.handle(.syncEnded(now: now)) // resolve requested; pretend it has not landed
        XCTAssertEqual(atTop.handle(.sceneBecameActive(now: now, calendar: utc)), .resolve)

        var engaged = latestNewerState()
        _ = engaged.handle(.articleOpened)
        _ = engaged.handle(.syncEnded(now: now))
        XCTAssertEqual(engaged.handle(.sceneBecameActive(now: now, calendar: utc)), .none)
        XCTAssertEqual(engaged.handle(.dayChanged(now: now.addingTimeInterval(day))), .none)

        var scrolled = latestNewerState()
        _ = scrolled.handle(.firstRowDisappeared)
        _ = scrolled.handle(.syncEnded(now: now))
        XCTAssertEqual(scrolled.handle(.sceneBecameActive(now: now, calendar: utc)), .none)
    }

    func testSceneActiveDuringASyncHoldsTheListStill() {
        var state = latestNewerState()
        XCTAssertEqual(state.handle(.sceneBecameActive(now: now, calendar: utc)), .none)
        XCTAssertTrue(state.showsNewArticlesControl)
    }

    func testSceneActiveInLatestOnTheSameDayWithNothingNewerChangesNoBounds() {
        var state = latestState()
        let before = state.mode
        XCTAssertEqual(state.handle(.sceneBecameActive(now: now.addingTimeInterval(hour), calendar: utc)), .none)
        XCTAssertEqual(state.mode, before)
    }

    func testSceneActiveWhileStillResolvingRequestsTheResolve() {
        var state = State(referenceDate: now)
        XCTAssertEqual(state.handle(.sceneBecameActive(now: now, calendar: utc)), .resolve)
    }

    // MARK: - Empty

    func testFirstVisibleArticleArrivingInEmptyRequestsAReResolveImmediately() {
        var state = State(referenceDate: now)
        _ = state.handle(.resolved(.empty, selection: .all, now: now))
        _ = state.handle(.syncStarted(now: now))

        // Mid-sync on purpose: there is no list to hold still in Empty.
        XCTAssertEqual(state.handle(.probeChanged(found: true)), .resolve)
    }

    func testSyncEndAndSceneActiveInEmptyRequestAReResolve() {
        var state = State(referenceDate: now)
        _ = state.handle(.resolved(.empty, selection: .all, now: now))

        XCTAssertEqual(state.handle(.syncEnded(now: now)), .resolve)
        XCTAssertEqual(state.handle(.sceneBecameActive(now: now, calendar: utc)), .resolve)
    }

    func testProbeMissInEmptyChangesNothing() {
        var state = State(referenceDate: now)
        _ = state.handle(.resolved(.empty, selection: .all, now: now))
        XCTAssertEqual(state.handle(.probeChanged(found: false)), .none)
        XCTAssertEqual(state.mode, .empty)
    }

    // MARK: - A window that empties underneath the list

    func testWindowEmptyingRequestsAReResolveFromTodayAndLatestEvenMidSync() {
        var today = State(referenceDate: now)
        _ = today.handle(.resolved(.today, selection: .all, now: now))
        _ = today.handle(.syncStarted(now: now))
        XCTAssertEqual(today.handle(.windowEmptied), .resolve)
        XCTAssertEqual(today.mode, .today, "no intermediate state before the resolve lands")

        var latest = latestNewerState()
        _ = latest.handle(.articleOpened)
        XCTAssertEqual(latest.handle(.windowEmptied), .resolve)
    }

    func testWindowEmptyingIsNotAnEventForEmptyOrResolving() {
        var resolving = State(referenceDate: now)
        XCTAssertEqual(resolving.handle(.windowEmptied), .none)

        var empty = State(referenceDate: now)
        _ = empty.handle(.resolved(.empty, selection: .all, now: now))
        XCTAssertEqual(empty.handle(.windowEmptied), .none)
    }

    // MARK: - Today ignores the fallback machinery

    func testProbeAndEngagementEventsDoNothingInToday() {
        var state = State(referenceDate: now)
        _ = state.handle(.resolved(.today, selection: .all, now: now))

        XCTAssertEqual(state.handle(.probeChanged(found: true)), .none)
        XCTAssertEqual(state.handle(.articleOpened), .none)
        XCTAssertEqual(state.handle(.syncEnded(now: now)), .none)
        XCTAssertEqual(state.handle(.newArticlesTapped), .none)

        XCTAssertEqual(state.mode, .today)
        XCTAssertFalse(state.showsNewArticlesControl)
        XCTAssertFalse(state.isEngaged)
    }

    // MARK: - Podcasts

    /// Podcasts ignore the date window, so the selection has no "normal window" to be
    /// empty and never falls back, whatever the resolver was asked.
    func testSelectionPodcastsNeverLeavesTodayMode() {
        var state = State(referenceDate: now)
        _ = state.handle(.resolved(fallback(anchor), selection: .podcasts, now: now))
        XCTAssertEqual(state.mode, .today)

        _ = state.handle(.resolved(.empty, selection: .podcasts, now: now))
        XCTAssertEqual(state.mode, .today)
    }

    // MARK: - Title

    func testTitleDateIsAWeekdayWithinSixDaysAndAMediumDateBeyond() {
        let locale = Locale(identifier: "en_US")
        // `now` is Thursday 9 October 2025.
        XCTAssertEqual(
            State.latestDateText(for: now.addingTimeInterval(-3 * day), now: now, calendar: utc, locale: locale),
            "Monday"
        )
        XCTAssertEqual(
            State.latestDateText(for: now.addingTimeInterval(-6 * day), now: now, calendar: utc, locale: locale),
            "Friday"
        )
        // Seven days back is also a Thursday, which is why the weekday stops at six.
        XCTAssertEqual(
            State.latestDateText(for: now.addingTimeInterval(-7 * day), now: now, calendar: utc, locale: locale),
            "Oct 2, 2025"
        )
    }

    func testTitleDateFollowsTheLocale() {
        let german = Locale(identifier: "de_DE")
        XCTAssertEqual(
            State.latestDateText(for: now.addingTimeInterval(-3 * day), now: now, calendar: utc, locale: german),
            "Montag"
        )
    }

    // MARK: - With the real resolver

    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let schema = Schema([Feed.self, Article.self, OPMLSubscription.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        container = try ModelContainer(for: schema, configurations: [config])
        context = ModelContext(container)
    }

    override func tearDownWithError() throws {
        context = nil
        container = nil
        try super.tearDownWithError()
    }

    private func addFeed(_ category: String) -> Feed {
        let feed = Feed(
            title: "Feed \(category)",
            url: "https://example.com/\(category)/feed.xml",
            category: category
        )
        context.insert(feed)
        return feed
    }

    @discardableResult
    private func addArticle(_ guid: String, at date: Date, feed: Feed?, audio: Bool = false) -> Article {
        let article = Article(
            title: guid,
            link: "https://example.com/a/\(guid)",
            publishedDate: date,
            guid: guid,
            feed: feed
        )
        if audio { article.audioUrl = "https://example.com/a/\(guid).mp3" }
        context.insert(article)
        return article
    }

    /// What the view does for a `.resolve` effect: run the resolver, hand the result back.
    private func resolve(
        _ state: inout State,
        selection: ArticleSelection = .all,
        altVisible: Bool = false,
        at date: Date? = nil
    ) {
        let date = date ?? now
        let resolution = ArticleQuery.resolveWindow(
            in: context,
            selection: selection,
            altVisible: altVisible,
            windowStart: State.normalWindowStart(selection: selection, now: date, calendar: utc),
            now: date,
            calendar: utc
        )
        _ = state.handle(.resolved(resolution, selection: selection, now: date))
    }

    private func fetchWindow(_ state: State, selection: ArticleSelection = .all) throws -> [Article] {
        try context.fetch(try XCTUnwrap(state.listDescriptor(selection: selection, daysToLoad: 1, calendar: utc)))
    }

    func testEmptyStoreResolvesToEmptyAndHasNoListDescriptor() throws {
        var state = State(referenceDate: now)
        resolve(&state)
        XCTAssertEqual(state.mode, .empty)
        XCTAssertNil(state.listDescriptor(selection: .all, daysToLoad: 1, calendar: utc))
    }

    func testStaleStoreOpensOnLatestAndTheListHoldsStillWhileNewerArticlesArrive() throws {
        let news = addFeed("News")
        addArticle("anchor", at: anchor, feed: news)
        addArticle("same-day", at: anchor.addingTimeInterval(-hour), feed: news)
        addArticle("older", at: now.addingTimeInterval(-6 * day), feed: news)
        try context.save()

        var state = State(referenceDate: now)
        resolve(&state)
        XCTAssertEqual(try XCTUnwrap(bounds(state)).anchor, anchor)
        XCTAssertEqual(try fetchWindow(state).map(\.guid), ["anchor", "same-day"])

        // A catch-up sync delivers today's article. The list does not move; the probe does.
        _ = state.handle(.syncStarted(now: now))
        addArticle("fresh", at: now.addingTimeInterval(-hour), feed: news)
        try context.save()

        XCTAssertEqual(try fetchWindow(state).map(\.guid), ["anchor", "same-day"])
        let probe = try XCTUnwrap(state.probeDescriptor(selection: .all, altVisible: false))
        XCTAssertEqual(try context.fetch(probe).map(\.guid), ["fresh"])
        XCTAssertEqual(probe.fetchLimit, 1)

        _ = state.handle(.probeChanged(found: true))
        XCTAssertEqual(state.handle(.syncEnded(now: now)), .resolve)
        resolve(&state)

        XCTAssertEqual(state.mode, .today)
        XCTAssertEqual(try fetchWindow(state).map(\.guid), ["fresh"])
    }

    func testLoadPreviousStepsToThePreviousDayThatHasArticles() throws {
        let news = addFeed("News")
        addArticle("anchor", at: anchor, feed: news)
        // Nothing four or five days back: the step skips the empty days.
        addArticle("six-days", at: now.addingTimeInterval(-6 * day), feed: news)
        try context.save()

        var state = State(referenceDate: now)
        resolve(&state)
        let lowerBound = try XCTUnwrap(bounds(state)).lowerBound

        let previous = ArticleQuery.resolveWindow(
            in: context, selection: .all, altVisible: false,
            windowStart: .distantPast, now: state.referenceDate, before: lowerBound, calendar: utc
        )
        _ = state.handle(.loadedPrevious(previous))

        XCTAssertEqual(try fetchWindow(state).map(\.guid), ["anchor", "six-days"])

        let earlier = ArticleQuery.resolveWindow(
            in: context, selection: .all, altVisible: false,
            windowStart: .distantPast, now: state.referenceDate,
            before: try XCTUnwrap(bounds(state)).lowerBound, calendar: utc
        )
        _ = state.handle(.loadedPrevious(earlier))
        XCTAssertFalse(state.canLoadPrevious)
    }

    func testCategoryChangeReResolvesTheFallbackForTheNewFilter() throws {
        let news = addFeed("News")
        let tech = addFeed("Tech")
        addArticle("news-today", at: now.addingTimeInterval(-hour), feed: news)
        let techDate = now.addingTimeInterval(-4 * day)
        addArticle("tech-old", at: techDate, feed: tech)
        try context.save()

        var state = State(referenceDate: now)
        resolve(&state)
        XCTAssertEqual(state.mode, .today)

        XCTAssertEqual(state.handle(.visibilityChanged), .resolve)
        resolve(&state, selection: .category("Tech"))
        XCTAssertEqual(try XCTUnwrap(bounds(state)).anchor, techDate)
    }

    func testAltChangeReResolvesAgainstTheOtherSideOfTheStore() throws {
        addArticle("news-today", at: now.addingTimeInterval(-hour), feed: addFeed("News"))
        let altDate = now.addingTimeInterval(-5 * day)
        addArticle("alt-old", at: altDate, feed: addFeed("Alt"))
        try context.save()

        var state = State(referenceDate: now)
        resolve(&state)
        XCTAssertEqual(state.mode, .today)

        XCTAssertEqual(state.handle(.visibilityChanged), .resolve)
        resolve(&state, altVisible: true)
        XCTAssertEqual(try XCTUnwrap(bounds(state)).anchor, altDate)

        // And the probe for the Alt fallback is not raised by a hidden, non-Alt row.
        let probe = try XCTUnwrap(state.probeDescriptor(selection: .all, altVisible: true))
        XCTAssertTrue(try context.fetch(probe).isEmpty)
    }

    func testDayRolloverMovesTodayToLatestWithTheNewReferenceDate() throws {
        let news = addFeed("News")
        let published = now.addingTimeInterval(-hour)
        addArticle("this-morning", at: published, feed: news)
        try context.save()

        var state = State(referenceDate: now)
        resolve(&state)
        XCTAssertEqual(state.mode, .today)

        // Tomorrow the article is still inside "since 00:00 yesterday".
        let tomorrow = now.addingTimeInterval(day)
        XCTAssertEqual(state.handle(.dayChanged(now: tomorrow)), .resolve)
        resolve(&state, at: tomorrow)
        XCTAssertEqual(state.mode, .today)

        // The day after, it is not, and the list goes straight to Latest.
        let twoDaysOn = now.addingTimeInterval(2 * day)
        XCTAssertEqual(state.handle(.dayChanged(now: twoDaysOn)), .resolve)
        resolve(&state, at: twoDaysOn)
        XCTAssertEqual(try XCTUnwrap(bounds(state)).anchor, published)
        XCTAssertEqual(try fetchWindow(state).map(\.guid), ["this-morning"])
    }

    /// Deleting a feed can take every article in today's window with it. The list must
    /// fall back to what is left, not sit on an empty Today.
    func testTodaysArticlesBeingDeletedFallsBackToTheLatestDayLeft() throws {
        let news = addFeed("News")
        let fresh = addArticle("fresh", at: now.addingTimeInterval(-hour), feed: news)
        addArticle("anchor", at: anchor, feed: news)
        try context.save()

        var state = State(referenceDate: now)
        resolve(&state)
        XCTAssertEqual(state.mode, .today)

        context.delete(fresh)
        try context.save()
        XCTAssertTrue(try fetchWindow(state).isEmpty)

        XCTAssertEqual(state.handle(.windowEmptied), .resolve)
        resolve(&state)
        XCTAssertEqual(try XCTUnwrap(bounds(state)).anchor, anchor)
        XCTAssertEqual(try fetchWindow(state).map(\.guid), ["anchor"])
    }

    func testFutureDatedArticleIsNeitherTheAnchorNorAProbeHit() throws {
        let news = addFeed("News")
        addArticle("anchor", at: anchor, feed: news)
        addArticle("from-2031", at: now.addingTimeInterval(2_000 * day), feed: news)
        try context.save()

        var state = State(referenceDate: now)
        resolve(&state)
        XCTAssertEqual(try XCTUnwrap(bounds(state)).anchor, anchor)

        let probe = try XCTUnwrap(state.probeDescriptor(selection: .all, altVisible: false))
        XCTAssertTrue(try context.fetch(probe).isEmpty)
    }

    func testEmptyModeProbeFindsTheFirstVisibleArticle() throws {
        var state = State(referenceDate: now)
        resolve(&state)
        XCTAssertEqual(state.mode, .empty)

        let probe = try XCTUnwrap(state.probeDescriptor(selection: .all, altVisible: false))
        XCTAssertTrue(try context.fetch(probe).isEmpty)

        addArticle("first", at: now.addingTimeInterval(-9 * day), feed: addFeed("News"))
        try context.save()
        XCTAssertEqual(try context.fetch(probe).map(\.guid), ["first"])
    }

    func testTodayModeHasNoProbe() {
        var state = State(referenceDate: now)
        _ = state.handle(.resolved(.today, selection: .all, now: now))
        XCTAssertNil(state.probeDescriptor(selection: .all, altVisible: false))
    }

    func testHideReadWithEverythingReadStaysInToday() throws {
        let news = addFeed("News")
        addArticle("read-1", at: now.addingTimeInterval(-hour), feed: news).isRead = true
        addArticle("read-2", at: now.addingTimeInterval(-2 * hour), feed: news).isRead = true
        // Older unread content exists, and must not be what the reader is shown.
        addArticle("old-unread", at: now.addingTimeInterval(-5 * day), feed: news)
        try context.save()

        var state = State(referenceDate: now)
        resolve(&state)
        XCTAssertEqual(state.mode, .today)

        // The window is non-empty and hide-read empties the list: "No Unread Articles".
        let derived = ArticleQuery.derive(
            window: try fetchWindow(state), selection: .all, altVisible: false,
            hideRead: true, favoritesOnly: false, searchText: ""
        )
        XCTAssertTrue(derived.visible.isEmpty)
        XCTAssertEqual(state.handle(.displayFilterChanged), .none)
        XCTAssertEqual(state.mode, .today)
    }

    func testPodcastsWithOnlyOldEpisodesStayInTodayAndKeepTheWholeCatalogue() throws {
        let shows = addFeed("Shows")
        addArticle("episode-old", at: now.addingTimeInterval(-40 * day), feed: shows, audio: true)
        addArticle("article-old", at: now.addingTimeInterval(-41 * day), feed: shows)
        try context.save()

        XCTAssertEqual(State.normalWindowStart(selection: .podcasts, now: now, calendar: utc), .distantPast)

        var state = State(referenceDate: now)
        resolve(&state, selection: .podcasts)
        XCTAssertEqual(state.mode, .today)
        XCTAssertEqual(try fetchWindow(state, selection: .podcasts).map(\.guid), ["episode-old"])
    }

    func testCompactListNormalWindowStartsAtMidnightYesterday() {
        XCTAssertEqual(
            State.normalWindowStart(selection: .all, now: now, calendar: utc),
            utc.startOfDay(for: now).addingTimeInterval(-day)
        )
    }

    func testEveryDescriptorIsBounded() throws {
        var today = State(referenceDate: now)
        _ = today.handle(.resolved(.today, selection: .all, now: now))
        let todayList = try XCTUnwrap(today.listDescriptor(selection: .all, daysToLoad: 1, calendar: utc))
        XCTAssertNotNil(todayList.predicate)
        XCTAssertEqual(todayList.fetchLimit, ArticleQuery.defaultFetchLimit)

        let latest = latestState()
        let latestList = try XCTUnwrap(latest.listDescriptor(selection: .all, daysToLoad: 1, calendar: utc))
        XCTAssertNotNil(latestList.predicate)
        XCTAssertEqual(latestList.fetchLimit, ArticleQuery.defaultFetchLimit)

        let probe = try XCTUnwrap(latest.probeDescriptor(selection: .all, altVisible: false))
        XCTAssertNotNil(probe.predicate)
        XCTAssertEqual(probe.fetchLimit, 1)
    }

    /// R7: a change of window never selects an article and never marks one read. The
    /// state holds dates and flags only, so the check is that a full tour of the
    /// transitions leaves the store exactly as it was.
    func testAWindowSwitchNeverMarksReadOrChangesTheStore() throws {
        let news = addFeed("News")
        addArticle("anchor", at: anchor, feed: news)
        addArticle("six-days", at: now.addingTimeInterval(-6 * day), feed: news)
        try context.save()

        var state = State(referenceDate: now)
        resolve(&state)
        _ = state.handle(.syncStarted(now: now))
        addArticle("fresh", at: now.addingTimeInterval(-hour), feed: news)
        try context.save()
        _ = state.handle(.probeChanged(found: true))
        _ = state.handle(.loadedPrevious(fallback(now.addingTimeInterval(-6 * day))))
        _ = state.handle(.firstRowAppeared)
        _ = state.handle(.syncEnded(now: now))
        resolve(&state)
        _ = state.handle(.visibilityChanged)
        resolve(&state, selection: .category("News"))
        _ = state.handle(.dayChanged(now: now.addingTimeInterval(3 * day)))
        resolve(&state, at: now.addingTimeInterval(3 * day))

        XCTAssertFalse(context.hasChanges, "resolving and switching windows must not write")
        let all = try context.fetch(FetchDescriptor<Article>())
        XCTAssertEqual(all.count, 3)
        XCTAssertTrue(all.allSatisfy { !$0.isRead && !$0.isFavorite })
    }

    // MARK: - Sidebar: a rolling 7-day normal window

    private let sidebarDays = 7

    /// What the sidebar's wrapper does for a `.resolve` effect: the same resolver, with
    /// the rolling cutoff as the normal window, selection `.all` and its own Alt setting.
    private func resolveSidebar(_ state: inout State, altVisible: Bool = false, at date: Date? = nil) {
        let date = date ?? now
        let resolution = ArticleQuery.resolveWindow(
            in: context,
            selection: .all,
            altVisible: altVisible,
            windowStart: State.rollingWindowStart(daysBack: sidebarDays, now: date, calendar: utc),
            now: date,
            calendar: utc
        )
        _ = state.handle(.resolved(resolution, selection: .all, now: date))
    }

    /// The rows the sidebar's Today column is handed: the fetch, then the Swift-side cut.
    private func sidebarRows(_ state: State, altVisible: Bool = false) throws -> [String] {
        let descriptor = try XCTUnwrap(state.rollingListDescriptor(daysBack: sidebarDays, calendar: utc))
        return state.rollingWindowArticles(
            try context.fetch(descriptor), daysBack: sidebarDays, altVisible: altVisible, calendar: utc
        ).map(\.guid)
    }

    func testSidebarNormalWindowStartsExactlySevenDaysBeforeNowNotAtMidnight() {
        XCTAssertEqual(
            State.rollingWindowStart(daysBack: 7, now: now, calendar: utc),
            now.addingTimeInterval(-7 * day)
        )
    }

    func testSidebarWithNewestArticleThreeDaysOldStaysInTodayWhereTheCompactListFallsBack() throws {
        let news = addFeed("News")
        addArticle("three-days", at: now.addingTimeInterval(-3 * day), feed: news)
        addArticle("six-days", at: now.addingTimeInterval(-6 * day), feed: news)
        addArticle("nine-days", at: now.addingTimeInterval(-9 * day), feed: news)
        try context.save()

        var sidebar = State(referenceDate: now)
        resolveSidebar(&sidebar)
        XCTAssertEqual(sidebar.mode, .today)
        XCTAssertEqual(try sidebarRows(sidebar), ["three-days", "six-days"])

        var compact = State(referenceDate: now)
        resolve(&compact)
        XCTAssertNotNil(compact.fallbackBounds, "the compact window is 00:00 yesterday, so it falls back")
    }

    func testSidebarWithNewestArticleTenDaysOldEntersLatestForThatDay() throws {
        let news = addFeed("News")
        let tenDays = now.addingTimeInterval(-10 * day)
        addArticle("ten-days", at: tenDays, feed: news)
        addArticle("ten-days-earlier", at: tenDays.addingTimeInterval(-hour), feed: news)
        addArticle("twelve-days", at: now.addingTimeInterval(-12 * day), feed: news)
        try context.save()

        var state = State(referenceDate: now)
        resolveSidebar(&state)

        let bounds = try XCTUnwrap(bounds(state))
        XCTAssertEqual(bounds.anchor, tenDays)
        XCTAssertEqual(bounds.dayStart, utc.startOfDay(for: tenDays))
        XCTAssertEqual(try sidebarRows(state), ["ten-days", "ten-days-earlier"])
    }

    func testSidebarWindowEdgeIsInclusiveAtExactlySevenDays() throws {
        let news = addFeed("News")
        addArticle("edge", at: now.addingTimeInterval(-7 * day), feed: news)
        try context.save()

        var state = State(referenceDate: now)
        resolveSidebar(&state)
        XCTAssertEqual(state.mode, .today)
        XCTAssertEqual(try sidebarRows(state), ["edge"])

        // One second on, the same article is outside the window. The resolver and the
        // list agree, so the column is never Today with no rows.
        resolveSidebar(&state, at: now.addingTimeInterval(1))
        XCTAssertNotNil(state.fallbackBounds)
        XCTAssertEqual(try sidebarRows(state), ["edge"])
    }

    func testSidebarTodayRowsAreCutAtTheReferenceDateNotTheClock() throws {
        let news = addFeed("News")
        // Inside the descriptor's one-day margin, outside the exact window.
        addArticle("margin", at: now.addingTimeInterval(-7.5 * day), feed: news)
        addArticle("inside", at: now.addingTimeInterval(-6.5 * day), feed: news)
        try context.save()

        var state = State(referenceDate: now)
        resolveSidebar(&state)
        XCTAssertEqual(state.mode, .today)
        XCTAssertEqual(try sidebarRows(state), ["inside"])
    }

    func testSidebarHasNoListWhileResolvingOrEmpty() {
        var state = State(referenceDate: now)
        XCTAssertNil(state.rollingListDescriptor(daysBack: sidebarDays, calendar: utc))
        resolveSidebar(&state)
        XCTAssertEqual(state.mode, .empty)
        XCTAssertNil(state.rollingListDescriptor(daysBack: sidebarDays, calendar: utc))
    }

    func testSidebarDescriptorsAreBounded() throws {
        var today = State(referenceDate: now)
        _ = today.handle(.resolved(.today, selection: .all, now: now))
        let todayList = try XCTUnwrap(today.rollingListDescriptor(daysBack: sidebarDays, calendar: utc))
        XCTAssertNotNil(todayList.predicate)
        XCTAssertEqual(todayList.fetchLimit, ArticleQuery.defaultFetchLimit)

        let latestList = try XCTUnwrap(latestState().rollingListDescriptor(daysBack: sidebarDays, calendar: utc))
        XCTAssertNotNil(latestList.predicate)
        XCTAssertEqual(latestList.fetchLimit, ArticleQuery.defaultFetchLimit)
    }

    func testSidebarFallbackJudgesVisibilityByItsAltSetting() throws {
        let news = addFeed("News")
        let alt = addFeed("Alt")
        addArticle("alt-fresh", at: now.addingTimeInterval(-hour), feed: alt)
        addArticle("news-old", at: now.addingTimeInterval(-10 * day), feed: news)
        try context.save()

        var hidden = State(referenceDate: now)
        resolveSidebar(&hidden, altVisible: false)
        XCTAssertNotNil(hidden.fallbackBounds, "a fresh Alt article is not visible, so it cannot hold Today")
        XCTAssertEqual(try sidebarRows(hidden, altVisible: false), ["news-old"])

        var shown = State(referenceDate: now)
        resolveSidebar(&shown, altVisible: true)
        XCTAssertEqual(shown.mode, .today)
        XCTAssertEqual(try sidebarRows(shown, altVisible: true), ["alt-fresh"])
    }

    func testSidebarLatestHoldsStillDuringCatchUpThenMovesToTheRollingWindow() throws {
        let news = addFeed("News")
        let tenDays = now.addingTimeInterval(-10 * day)
        addArticle("ten-days", at: tenDays, feed: news)
        try context.save()

        var state = State(referenceDate: now)
        resolveSidebar(&state)
        _ = state.handle(.syncStarted(now: now))

        addArticle("fresh", at: now.addingTimeInterval(-hour), feed: news)
        try context.save()
        XCTAssertEqual(try sidebarRows(state), ["ten-days"], "the catch-up must not reorder the list")

        let probe = try XCTUnwrap(state.probeDescriptor(selection: .all, altVisible: false))
        XCTAssertEqual(try context.fetch(probe).map(\.guid), ["fresh"])
        XCTAssertEqual(state.handle(.probeChanged(found: true)), .none)
        XCTAssertTrue(state.showsNewArticlesControl)

        XCTAssertEqual(state.handle(.syncEnded(now: now)), .resolve)
        resolveSidebar(&state)
        XCTAssertEqual(state.mode, .today)
        XCTAssertEqual(try sidebarRows(state), ["fresh"])
    }

    func testSidebarDayRolloverMovesTodayToLatestInOneStep() throws {
        let news = addFeed("News")
        addArticle("six-and-a-half", at: now.addingTimeInterval(-6.5 * day), feed: news)
        try context.save()

        var state = State(referenceDate: now)
        resolveSidebar(&state)
        XCTAssertEqual(state.mode, .today)

        let tomorrow = now.addingTimeInterval(day)
        XCTAssertEqual(state.handle(.dayChanged(now: tomorrow)), .resolve)
        XCTAssertEqual(state.mode, .today, "the old window stays up until the resolve lands")
        resolveSidebar(&state, at: tomorrow)
        XCTAssertNotNil(state.fallbackBounds)
        XCTAssertEqual(state.referenceDate, tomorrow)
        XCTAssertEqual(try sidebarRows(state), ["six-and-a-half"])
    }

    func testSidebarWindowSwitchesNeverWriteToTheStore() throws {
        let news = addFeed("News")
        addArticle("ten-days", at: now.addingTimeInterval(-10 * day), feed: news)
        try context.save()

        var state = State(referenceDate: now)
        resolveSidebar(&state)
        addArticle("fresh", at: now.addingTimeInterval(-hour), feed: news)
        try context.save()
        _ = state.handle(.probeChanged(found: true))
        _ = state.handle(.newArticlesTapped)
        resolveSidebar(&state)
        _ = try sidebarRows(state)

        XCTAssertFalse(context.hasChanges)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Article>()).allSatisfy { !$0.isRead })
    }

    // MARK: - Sidebar: empty state and launch auto-select

    func testEmptyCaseNamesNoFeedsFirstSyncAndNothingFetched() {
        typealias Case = ArticleListEmptyCase
        XCTAssertEqual(Case.resolve(hasFeeds: false, isSyncing: false, storeHasArticles: false), .noFeeds)
        XCTAssertEqual(Case.resolve(hasFeeds: false, isSyncing: true, storeHasArticles: false), .noFeeds)
        XCTAssertEqual(Case.resolve(hasFeeds: true, isSyncing: true, storeHasArticles: false), .firstSync)
        XCTAssertEqual(Case.resolve(hasFeeds: true, isSyncing: false, storeHasArticles: false), .nothingFetched)
        // Articles exist but none is visible (all Alt, say): a sync is not a first sync.
        XCTAssertEqual(Case.resolve(hasFeeds: true, isSyncing: true, storeHasArticles: true), .nothingFetched)
    }

    func testLaunchAutoSelectWaitsForTheFirstResolvedWindowAndItsRows() {
        typealias Launch = SidebarLaunchAutoSelect
        XCTAssertEqual(Launch.decide(mode: .resolving, hasRows: false, hasSelection: false), .wait)
        XCTAssertEqual(Launch.decide(mode: .today, hasRows: false, hasSelection: false), .wait)
        XCTAssertEqual(Launch.decide(mode: .today, hasRows: true, hasSelection: false), .selectFirst)
        XCTAssertEqual(Launch.decide(mode: latestState().mode, hasRows: true, hasSelection: false), .selectFirst)
    }

    func testLaunchAutoSelectClosesOnEmptyOrAnExistingSelectionSoALaterWindowCannotSelect() {
        typealias Launch = SidebarLaunchAutoSelect
        // Opening on an empty store: the articles that arrive later are a window change.
        XCTAssertEqual(Launch.decide(mode: .empty, hasRows: false, hasSelection: false), .close)
        // The reader got there first.
        XCTAssertEqual(Launch.decide(mode: .today, hasRows: true, hasSelection: true), .close)
        XCTAssertEqual(Launch.decide(mode: .resolving, hasRows: false, hasSelection: true), .close)
    }
}

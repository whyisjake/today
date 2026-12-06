//
//  ArticleWindowState.swift
//  Today
//
//  Which window one article list is showing, and when it may change.
//
//  A list normally shows its "normal window": since 00:00 yesterday on the compact Today
//  list. After days away that window is empty, and the list used to say "No Articles Yet"
//  over a store full of articles. Instead it now shows the most recent day that has any,
//  titled "Latest from <date>", and holds that list still while the catch-up sync runs:
//
//      Resolving ──▶ Today      newest visible article is inside the normal window
//      Resolving ──▶ Latest     it is older than the normal window
//      Resolving ──▶ Empty      there is none
//      Latest    ──▶ Latest     newer articles arrive: a "New articles" control appears,
//                               the list itself does not change
//      Latest    ──▶ (resolve)  the reader taps the control, or a sync ends / the scene
//                               becomes active while they are at the top and have not
//                               opened an article
//      Empty     ──▶ (resolve)  any visible article arrives
//      any list  ──▶ (resolve)  its window stops holding a visible article (a feed was
//                               deleted, say), so the fallback applies afresh
//
//  This is a value with one transition function and no view, store or clock dependency:
//  every date comes in on an event. The owner sends events to `handle(_:)`, and when it
//  answers `.resolve` runs `ArticleQuery.resolveWindow` and sends the result back as
//  `.resolved`. Nothing else moves the window, so the cutoff cannot drift as a side effect
//  of an unrelated `body` evaluation, and the same value can be hoisted into a shared
//  navigation model or reused by the sidebar unchanged.
//
//  A re-resolve does not pass through `.resolving`. The mode and the reference date stay
//  as they were until `.resolved` replaces both in one step, so a list that goes from
//  Today to Latest at midnight never shows an empty state in between.
//
//  By construction it cannot select an article or mark one read: it holds dates and flags.
//

import Foundation
import SwiftData

struct ArticleWindowState: Equatable {

    /// The date range behind "Latest from <date>".
    struct FallbackBounds: Equatable {
        /// Start of the oldest day loaded. Equal to `dayStart` until Load Previous moves it.
        var lowerBound: Date
        /// Start of the anchor's day: what the title names.
        let dayStart: Date
        /// `publishedDate` of the newest visible article when the fallback was resolved.
        /// The list's inclusive upper bound, which is what keeps a sync from reordering it.
        let anchor: Date

        var isExtended: Bool { lowerBound < dayStart }
    }

    enum Mode: Equatable {
        /// No resolve has landed yet. The owner shows nothing list-shaped.
        case resolving
        case today
        case latest(FallbackBounds)
        case empty
    }

    enum Event {
        /// The resolver's answer. `now` is the date it was run with and becomes the
        /// reference date for every window built afterwards.
        case resolved(ArticleQuery.WindowResolution, selection: ArticleSelection, now: Date)
        /// The newer-articles probe started or stopped returning a row.
        case probeChanged(found: Bool)
        case syncStarted(now: Date)
        case syncEnded(now: Date)
        case sceneBecameActive(now: Date, calendar: Calendar)
        case dayChanged(now: Date)
        case newArticlesTapped
        /// Category selection or Alt visibility changed: what counts as visible is different.
        case visibilityChanged
        /// Search, hide-read or favourites-only changed. They act on the list being shown.
        case displayFilterChanged
        /// The resolver's answer for the day before `lowerBound`.
        case loadedPrevious(ArticleQuery.WindowResolution)
        case firstRowAppeared
        case firstRowDisappeared
        case articleOpened
        /// The window being shown no longer holds a visible article, judged after category
        /// and Alt and before hide-read, favourites-only and search.
        case windowEmptied
    }

    enum Effect: Equatable {
        case none
        /// Run the resolver now and send `.resolved`.
        case resolve
    }

    private(set) var mode: Mode = .resolving

    /// The date the current window was resolved at. Today's cutoff is derived from it.
    private(set) var referenceDate: Date

    /// Upper clamp for the probe, so a future-dated article cannot raise the control.
    /// It moves at sync start and end as well as at a resolve: without that, an article
    /// published while the app was open would sit beyond the clamp and never be found.
    private(set) var probeReferenceDate: Date

    private(set) var hasNewerArticles = false

    /// The reader has opened an article since this fallback began.
    private(set) var isEngaged = false

    private(set) var isAtTop = true
    private(set) var isSyncing = false
    private var hasEarlierArticles = true

    init(referenceDate: Date) {
        self.referenceDate = referenceDate
        self.probeReferenceDate = referenceDate
    }

    // MARK: - Derived

    var fallbackBounds: FallbackBounds? {
        if case .latest(let bounds) = mode { return bounds }
        return nil
    }

    var showsNewArticlesControl: Bool {
        fallbackBounds != nil && hasNewerArticles
    }

    /// Whether Load Previous has anywhere to go. Today widens by a day and always can.
    var canLoadPrevious: Bool {
        switch mode {
        case .today: return true
        case .latest: return hasEarlierArticles
        case .resolving, .empty: return false
        }
    }

    /// Whether `probeDescriptor` returns a fetch in this mode. The clamp is only moved
    /// while it does: elsewhere nothing reads it, and writing it would change the state,
    /// and so re-render its owner, for no effect. Every way into a probing mode goes
    /// through `apply`, which sets the clamp.
    private var hasProbe: Bool {
        switch mode {
        case .latest, .empty: return true
        case .resolving, .today: return false
        }
    }

    /// The list may move by itself only when nothing is arriving and the reader has not
    /// started reading it.
    private var mayMoveToNewerArticles: Bool {
        showsNewArticlesControl && !isSyncing && isAtTop && !isEngaged
    }

    // MARK: - Transitions

    @discardableResult
    mutating func handle(_ event: Event) -> Effect {
        switch event {
        case .resolved(let resolution, let selection, let now):
            apply(resolution, selection: selection, now: now)
            return .none

        case .probeChanged(let found):
            switch mode {
            case .latest:
                hasNewerArticles = found
                // During a sync this only raises the control. A hit that lands once the
                // sync is over (the clamp moves at sync end, so one can) gets the rule
                // sync end itself applies.
                return mayMoveToNewerArticles ? .resolve : .none
            case .empty:
                // Nothing is on screen to hold still.
                return found ? .resolve : .none
            case .resolving, .today:
                return .none
            }

        case .syncStarted(let now):
            isSyncing = true
            if hasProbe { probeReferenceDate = now }
            return .none

        case .syncEnded(let now):
            isSyncing = false
            if hasProbe { probeReferenceDate = now }
            switch mode {
            case .latest: return mayMoveToNewerArticles ? .resolve : .none
            case .empty: return .resolve
            case .resolving, .today: return .none
            }

        case .sceneBecameActive(let now, let calendar):
            let isNewDay = !calendar.isDate(now, inSameDayAs: referenceDate)
            return clockMoved(now: now, isNewDay: isNewDay)

        case .dayChanged(let now):
            return clockMoved(now: now, isNewDay: true)

        case .newArticlesTapped:
            return showsNewArticlesControl ? .resolve : .none

        case .visibilityChanged:
            // A different filter is a different fallback: nothing in it has been opened,
            // and it starts from its own anchor day.
            isEngaged = false
            if case .latest(var bounds) = mode {
                bounds.lowerBound = bounds.dayStart
                mode = .latest(bounds)
                hasEarlierArticles = true
            }
            return .resolve

        case .displayFilterChanged:
            return .none

        case .loadedPrevious(let resolution):
            guard case .latest(var bounds) = mode else { return .none }
            switch resolution {
            case .fallback(_, let dayStart):
                bounds.lowerBound = min(bounds.lowerBound, dayStart)
                mode = .latest(bounds)
            case .empty:
                hasEarlierArticles = false
            case .today:
                break
            }
            return .none

        case .firstRowAppeared:
            isAtTop = true
            // Matches the Today list, where returning to the top drops the extra days.
            if case .latest(var bounds) = mode, bounds.isExtended {
                bounds.lowerBound = bounds.dayStart
                mode = .latest(bounds)
                hasEarlierArticles = true
            }
            return .none

        case .firstRowDisappeared:
            isAtTop = false
            return .none

        case .articleOpened:
            if fallbackBounds != nil { isEngaged = true }
            return .none

        case .windowEmptied:
            // Articles left the window underneath a list that was showing them. There is
            // nothing to hold still, so the fallback is worked out again at once.
            switch mode {
            case .today, .latest: return .resolve
            case .resolving, .empty: return .none
            }
        }
    }

    private mutating func clockMoved(now: Date, isNewDay: Bool) -> Effect {
        switch mode {
        case .resolving, .empty:
            return .resolve
        case .today:
            // Today's cutoff is a function of the day alone, so the same day means the
            // same window.
            return isNewDay ? .resolve : .none
        case .latest:
            if !isSyncing { probeReferenceDate = now }
            if mayMoveToNewerArticles { return .resolve }
            // On a new day the title's wording can be out of date ("Monday" a week on).
            // Re-resolving finds the same anchor and refreshes the reference date, under
            // the same rule for not disturbing a reader.
            return isNewDay && !isSyncing && isAtTop && !isEngaged ? .resolve : .none
        }
    }

    private mutating func apply(
        _ resolution: ArticleQuery.WindowResolution,
        selection: ArticleSelection,
        now: Date
    ) {
        referenceDate = now
        probeReferenceDate = now

        // Podcasts ignore the date window (see `ArticleQuery.windowDescriptor`), so there
        // is no normal window to find empty and nothing to fall back from.
        if selection == .podcasts {
            enter(.today)
            return
        }

        switch resolution {
        case .today:
            enter(.today)
        case .empty:
            enter(.empty)
        case .fallback(let anchor, let dayStart):
            if let current = fallbackBounds, current.anchor == anchor, current.dayStart == dayStart {
                // The same fallback again. Whatever the probe last reported still stands,
                // and it will not report again because its answer has not changed.
                return
            }
            enter(.latest(FallbackBounds(lowerBound: dayStart, dayStart: dayStart, anchor: anchor)))
        }
    }

    private mutating func enter(_ newMode: Mode) {
        mode = newMode
        hasNewerArticles = false
        isEngaged = false
        hasEarlierArticles = true
    }

    // MARK: - Queries

    /// Lower bound of the compact Today list's normal window: 00:00 yesterday. The sidebar
    /// has its own, further down. Podcasts have no date window, so every episode is
    /// inside it.
    static func normalWindowStart(
        selection: ArticleSelection,
        now: Date,
        calendar: Calendar = .current
    ) -> Date {
        selection == .podcasts
            ? .distantPast
            : ArticleQuery.cutoff(daysToLoad: 1, now: now, calendar: calendar)
    }

    /// The fetch behind the list, or `nil` when there is no list to show.
    ///
    /// Built from the stored reference date and bounds, never from the clock.
    /// `daysToLoad` only applies in Today: the fallback is widened by its lower bound.
    func listDescriptor(
        selection: ArticleSelection,
        daysToLoad: Int,
        calendar: Calendar = .current
    ) -> FetchDescriptor<Article>? {
        let fetched = ArticleQuery.descriptorSelection(for: selection)
        switch mode {
        case .resolving, .empty:
            return nil
        case .today:
            return ArticleQuery.windowDescriptor(
                daysToLoad: daysToLoad, selection: fetched, now: referenceDate, calendar: calendar
            )
        case .latest(let bounds):
            return ArticleQuery.boundedWindowDescriptor(
                from: bounds.lowerBound, through: bounds.anchor, selection: fetched
            )
        }
    }

    // MARK: - Paged lists

    /// The compact list's date range, or `nil` when there is no list to show.
    ///
    /// Today runs from `daysToLoad` days before the reference date's start of day, with no
    /// upper bound, as `ArticleQuery.windowDescriptor` always has. The fallback runs from
    /// its lower bound through its anchor. Built from stored dates, never the clock.
    func listRange(daysToLoad: Int, calendar: Calendar = .current) -> ArticleQuery.ListRange? {
        switch mode {
        case .resolving, .empty:
            return nil
        case .today:
            return ArticleQuery.ListRange(
                from: ArticleQuery.cutoff(daysToLoad: daysToLoad, now: referenceDate, calendar: calendar),
                through: .distantFuture
            )
        case .latest(let bounds):
            return ArticleQuery.ListRange(from: bounds.lowerBound, through: bounds.anchor)
        }
    }

    /// The sidebar's date range: Today is exactly `daysBack` days before the reference date.
    ///
    /// No margin is needed, unlike `rollingListDescriptor`: the cutoff comes from the stored
    /// reference date, which is what `rollingWindowArticles` re-applied in Swift anyway.
    func rollingListRange(daysBack: Int, calendar: Calendar = .current) -> ArticleQuery.ListRange? {
        switch mode {
        case .resolving, .empty:
            return nil
        case .today:
            return ArticleQuery.ListRange(
                from: Self.rollingWindowStart(daysBack: daysBack, now: referenceDate, calendar: calendar),
                through: .distantFuture
            )
        case .latest(let bounds):
            return ArticleQuery.ListRange(from: bounds.lowerBound, through: bounds.anchor)
        }
    }

    /// A key that changes when the list becomes a different list, as opposed to the same
    /// list grown by Load Previous. Paging restarts when it changes.
    var listIdentity: String {
        switch mode {
        case .resolving: return "resolving"
        case .empty: return "empty"
        case .today: return "today@\(referenceDate.timeIntervalSinceReferenceDate)"
        case .latest(let bounds): return "latest@\(bounds.anchor.timeIntervalSinceReferenceDate)"
        }
    }

    // MARK: - Rolling window (sidebar)

    /// Lower bound of a rolling normal window: exactly `daysBack` days before `now`, with
    /// no rounding to midnight. The sidebar's Today column uses 7.
    static func rollingWindowStart(
        daysBack: Int,
        now: Date,
        calendar: Calendar = .current
    ) -> Date {
        ArticleQuery.rollingCutoff(daysBack: daysBack, now: now, calendar: calendar)
    }

    /// `listDescriptor` for a surface whose normal window is the rolling `daysBack` days
    /// and which always shows every category, or `nil` when there is no list to show.
    ///
    /// The Today fetch reaches a day further back than the window (see
    /// `ArticleQuery.rollingWindowDescriptor`), so its rows go through
    /// `rollingWindowArticles` before they are shown.
    func rollingListDescriptor(
        daysBack: Int,
        calendar: Calendar = .current
    ) -> FetchDescriptor<Article>? {
        switch mode {
        case .resolving, .empty:
            return nil
        case .today:
            return ArticleQuery.rollingWindowDescriptor(
                daysBack: daysBack, now: referenceDate, calendar: calendar
            )
        case .latest(let bounds):
            return ArticleQuery.boundedWindowDescriptor(
                from: bounds.lowerBound, through: bounds.anchor, selection: .all
            )
        }
    }

    /// The rows of `rollingListDescriptor` that the list shows: Alt visibility, and in
    /// Today the exact rolling cutoff.
    ///
    /// The cutoff is taken from the reference date, never the clock. The resolver decided
    /// "Today" against that same date, so the two cannot disagree and leave a Today list
    /// with no rows in it, and the window moves only when the state does.
    func rollingWindowArticles(
        _ fetched: [Article],
        daysBack: Int,
        altVisible: Bool,
        calendar: Calendar = .current
    ) -> [Article] {
        let cutsAtWindowStart = mode == .today
        return fetched.filter { article in
            ArticleQuery.matchesAltVisibility(article, altVisible: altVisible)
                && (!cutsAtWindowStart || ArticleQuery.isWithinRollingWindow(
                    article, daysBack: daysBack, now: referenceDate, calendar: calendar
                ))
        }
    }

    /// The one-row fetch that drives `.probeChanged`, or `nil` when nothing is waited on.
    ///
    /// In Latest it looks for a visible article newer than the anchor. In Empty it looks
    /// for any visible article at all.
    func probeDescriptor(selection: ArticleSelection, altVisible: Bool) -> FetchDescriptor<Article>? {
        // Keep in step with `hasProbe`.
        let after: Date
        switch mode {
        case .latest(let bounds): after = bounds.anchor
        case .empty: after = .distantPast
        case .resolving, .today: return nil
        }
        return ArticleQuery.newerArticlesProbeDescriptor(
            after: after, selection: selection, altVisible: altVisible, now: probeReferenceDate
        )
    }

    // MARK: - Title

    /// The date in "Latest from <date>": the weekday name for a day in the last six, a
    /// medium date beyond that. Seven days back shares today's weekday name, which is
    /// where a bare weekday would stop being unambiguous.
    static func latestDateText(
        for date: Date,
        now: Date,
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        let daysAgo = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)
        ).day ?? .max

        if (0...6).contains(daysAgo) {
            return date.formatted(
                Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                    .weekday(.wide)
            )
        }
        return date.formatted(Date.FormatStyle(
            date: .abbreviated, time: .omitted,
            locale: locale, calendar: calendar, timeZone: calendar.timeZone
        ))
    }
}

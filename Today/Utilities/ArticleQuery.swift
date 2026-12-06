//
//  ArticleQuery.swift
//  Today
//
//  Builds bounded article fetches, replacing "fetch every Article and filter it in Swift".
//
//  The list surfaces (TodayView, the sidebar's Today column) now use the paged fetch at the
//  bottom of this file, `listDescriptor`, which puts every filter in the predicate and asks
//  for a page at a time; see "Paged lists" there. What follows describes the original
//  window fetch, which the AI features and the reference tests still use.
//
//  Split of responsibility, and why it is where it is:
//
//  - Database predicate: the date window, the category selection, and the podcast flag.
//    These are the filters that decide how much data gets materialised, so they are the
//    ones worth pushing down.
//
//  - Swift (`applyInMemoryFilters`): alt visibility, search, read, favourite. Alt
//    visibility cannot move into a predicate — `lowercased()` is rejected by the
//    #Predicate macro at compile time, and the workarounds either fail SQL generation or
//    silently drop articles with no feed (see PredicateCapabilityProbeTests). Search stays
//    in Swift because `localizedCaseInsensitiveContains` has no predicate equivalent with
//    the same semantics. Read/favourite stay in Swift so a single fetch can serve both the
//    displayed list and the unread/favourite counts, which are computed over the window
//    *before* those filters are applied — matching TodayView today.
//
//  The exception is the window resolver and the newer-articles probe further down. Both
//  are `fetchLimit` 1, so a Swift-side alt filter would be applied to the one row the
//  limit happened to keep. They carry alt visibility in the predicate instead, using the
//  two forms PredicateCapabilityProbeTests proves equal to the Swift filter for the stored
//  spellings "Alt" and "alt".
//
//  Filter order does not matter for correctness: every filter is conjunctive, so the
//  resulting set is the same regardless of which side of the boundary each one lands on.
//  ArticleQueryTests pins that against the pre-change behaviour.
//

import Foundation
import SwiftData

/// Which slice of articles the UI is asking for.
///
/// Modelled as a value rather than a raw string so the query layer does not have to know
/// that "Podcasts" is a localised, virtual category.
nonisolated enum ArticleSelection: Equatable, Sendable {
    case all
    case podcasts
    case category(String)

    /// Maps TodayView's `selectedCategory` string onto a selection.
    static func from(selectedCategory: String, podcastsTitle: String) -> ArticleSelection {
        if selectedCategory == podcastsTitle { return .podcasts }
        if selectedCategory == "All" { return .all }
        return .category(selectedCategory)
    }
}

enum ArticleQuery {

    /// Ceiling on a single windowed fetch.
    ///
    /// Generous on purpose: the Swift-side filters (alt, search) run *after* the limit, so
    /// a tight limit could hide articles the user should see. The limit exists to stop an
    /// unbounded fetch, not to page the UI.
    static let defaultFetchLimit = 3000

    /// Start of today minus `daysToLoad` days — the same cutoff TodayView computes.
    static func cutoff(daysToLoad: Int, now: Date = .now, calendar: Calendar = .current) -> Date {
        let startOfToday = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -daysToLoad, to: startOfToday) ?? startOfToday
    }

    /// A bounded, sorted, feed-prefetching descriptor for the requested window.
    ///
    /// Deliberately does **not** apply read/favourite filters — see the file comment.
    static func windowDescriptor(
        daysToLoad: Int,
        selection: ArticleSelection,
        limit: Int = defaultFetchLimit,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> FetchDescriptor<Article> {
        let sort = [SortDescriptor(\Article.publishedDate, order: .reverse)]
        var descriptor: FetchDescriptor<Article>

        switch selection {
        case .podcasts:
            // Podcasts intentionally ignore the date window — episodes are infrequent and
            // users expect the whole back catalogue. Matches TodayView.
            descriptor = FetchDescriptor(
                predicate: #Predicate { $0.audioUrl != nil },
                sortBy: sort
            )

        case .category(let category):
            let cutoffDate = cutoff(daysToLoad: daysToLoad, now: now, calendar: calendar)
            descriptor = FetchDescriptor(
                predicate: #Predicate {
                    $0.publishedDate >= cutoffDate && $0.feed?.category == category
                },
                sortBy: sort
            )

        case .all:
            let cutoffDate = cutoff(daysToLoad: daysToLoad, now: now, calendar: calendar)
            descriptor = FetchDescriptor(
                predicate: #Predicate { $0.publishedDate >= cutoffDate },
                sortBy: sort
            )
        }

        descriptor.fetchLimit = limit
        // Without this, every filter that touches feed?.category faults the relationship
        // one article at a time — the dominant cost in the pre-change read path.
        descriptor.relationshipKeyPathsForPrefetching = [\.feed]
        return descriptor
    }

    /// Descriptor for a **rolling** N-day window, as the sidebar uses — measured from `now`
    /// rather than from the start of today, which is how `SidebarContentView` has always
    /// computed its 7-day cutoff.
    ///
    /// Over-fetches by `marginDays` on purpose. A view's `@Query` descriptor is built once
    /// in `init`, but the rolling cutoff moves forward as time passes. Since the cutoff only
    /// ever moves *forward*, a slightly older lower bound stays generous indefinitely, and
    /// the exact cutoff is re-applied in Swift by `isWithinRollingWindow`. The alternative —
    /// a frozen exact bound — would slowly diverge from the intended window in a long-lived
    /// window on macOS.
    static func rollingWindowDescriptor(
        daysBack: Int,
        marginDays: Int = 1,
        limit: Int = defaultFetchLimit,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> FetchDescriptor<Article> {
        let lowerBound = rollingCutoff(daysBack: daysBack + marginDays, now: now, calendar: calendar)
        var descriptor = FetchDescriptor<Article>(
            predicate: #Predicate { $0.publishedDate >= lowerBound },
            sortBy: [SortDescriptor(\Article.publishedDate, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        descriptor.relationshipKeyPathsForPrefetching = [\.feed]
        return descriptor
    }

    // MARK: - Window resolution

    /// What a list should show, decided from the newest visible article.
    enum WindowResolution: Equatable {
        /// The newest visible article is inside the surface's normal window.
        case today
        /// The normal window is empty. `anchor` is the newest visible article's
        /// `publishedDate` and `dayStart` is the start of its day: together they are the
        /// bounds `boundedWindowDescriptor` takes for the "Latest from <date>" list.
        case fallback(anchor: Date, dayStart: Date)
        /// No visible article exists at or before the upper bound.
        case empty
    }

    /// How many rows the resolver will step past when the Swift visibility check rejects
    /// what the predicate returned. That only happens for an Alt category stored in a
    /// casing other than "Alt" or "alt", so a small number is enough to get past a stray
    /// row without turning one fetch into an unbounded walk.
    nonisolated static let resolverRetryLimit = 8

    /// Decides which window a surface should show.
    ///
    /// - Parameters:
    ///   - windowStart: lower bound of the surface's normal window (`cutoff(daysToLoad:)`
    ///     for the Today list, the rolling cutoff for the sidebar). The newest visible
    ///     article at or after it means `.today`.
    ///   - now: reference date. Articles dated after it are ignored, so a feed that
    ///     publishes a 2031 date cannot become the anchor.
    ///   - before: exclusive upper bound, for Load Previous. Pass the current fallback's
    ///     `dayStart` to get the previous day that has visible articles. With a bound the
    ///     result is never `.today`.
    ///
    /// "Visible" means selection and alt visibility only. Hide-read, favourites-only and
    /// search are deliberately not consulted: they keep their own empty states.
    ///
    /// Runs on the calling context. One `fetchLimit` 1 fetch, measured at 4 to 5 ms on a
    /// 9,651-article store with no indexes (docs/performance-baseline.md).
    static func resolveWindow(
        in context: ModelContext,
        selection: ArticleSelection,
        altVisible: Bool,
        windowStart: Date,
        now: Date = .now,
        before: Date? = nil,
        calendar: Calendar = .current
    ) -> WindowResolution {
        let through = before.map { min(justBefore($0), now) } ?? now
        guard let anchor = newestVisibleDate(
            in: context, selection: selection, altVisible: altVisible, through: through
        ) else {
            return .empty
        }
        if before == nil && anchor >= windowStart {
            return .today
        }
        return .fallback(anchor: anchor, dayStart: calendar.startOfDay(for: anchor))
    }

    /// `publishedDate` of the newest visible article dated at or before `through`.
    static func newestVisibleDate(
        in context: ModelContext,
        selection: ArticleSelection,
        altVisible: Bool,
        through: Date
    ) -> Date? {
        // Every article in a category shares its alt-ness, so a selection that contradicts
        // the alt setting has nothing visible and needs no fetch.
        if case .category(let category) = selection, isAltCategory(category) != altVisible {
            return nil
        }

        var upperBound = through
        for _ in 0..<resolverRetryLimit {
            let descriptor = newestVisibleDescriptor(
                selection: selection, altVisible: altVisible, through: upperBound
            )
            guard let candidate = try? context.fetch(descriptor).first else { return nil }
            if isVisible(candidate, selection: selection, altVisible: altVisible) {
                return candidate.publishedDate
            }
            upperBound = justBefore(candidate.publishedDate)
        }
        return nil
    }

    /// The resolver's fetch: the single newest visible article dated at or before `through`.
    static func newestVisibleDescriptor(
        selection: ArticleSelection,
        altVisible: Bool,
        through: Date
    ) -> FetchDescriptor<Article> {
        singleVisibleRowDescriptor(
            selection: selection, altVisible: altVisible, after: .distantPast, through: through
        )
    }

    /// Whether a visible article newer than the fallback list exists, for the
    /// "New articles" control. Returns at most one row.
    ///
    /// Carries the same visibility predicate as the resolver, so a hidden row cannot raise
    /// the control, and the same `now` bound, so a future-dated row cannot either: the
    /// resolver would ignore it and the control would come straight back.
    static func newerArticlesProbeDescriptor(
        after anchor: Date,
        selection: ArticleSelection,
        altVisible: Bool,
        now: Date = .now
    ) -> FetchDescriptor<Article> {
        singleVisibleRowDescriptor(
            selection: selection, altVisible: altVisible, after: anchor, through: now
        )
    }

    /// The list behind "Latest from <date>": every article from `lowerBound` through
    /// `upperBound`, both inclusive.
    ///
    /// The upper bound is what holds the list still during a catch-up sync: articles
    /// dated after the anchor fall outside the query. One dated inside the bounds still
    /// inserts live, which is accepted.
    ///
    /// Selection is handled exactly as in `windowDescriptor`, including podcasts ignoring
    /// the date bounds, and alt/read/favourite/search stay in Swift for the same reasons.
    static func boundedWindowDescriptor(
        from lowerBound: Date,
        through upperBound: Date,
        selection: ArticleSelection,
        limit: Int = defaultFetchLimit
    ) -> FetchDescriptor<Article> {
        let sort = [SortDescriptor(\Article.publishedDate, order: .reverse)]
        var descriptor: FetchDescriptor<Article>

        switch selection {
        case .podcasts:
            descriptor = FetchDescriptor(
                predicate: #Predicate { $0.audioUrl != nil },
                sortBy: sort
            )

        case .category(let category):
            descriptor = FetchDescriptor(
                predicate: #Predicate {
                    $0.publishedDate >= lowerBound && $0.publishedDate <= upperBound
                        && $0.feed?.category == category
                },
                sortBy: sort
            )

        case .all:
            descriptor = FetchDescriptor(
                predicate: #Predicate {
                    $0.publishedDate >= lowerBound && $0.publishedDate <= upperBound
                },
                sortBy: sort
            )
        }

        descriptor.fetchLimit = limit
        descriptor.relationshipKeyPathsForPrefetching = [\.feed]
        return descriptor
    }

    /// Newest single article with `after < publishedDate <= through` that is visible for
    /// the selection and alt setting.
    private static func singleVisibleRowDescriptor(
        selection: ArticleSelection,
        altVisible: Bool,
        after: Date,
        through: Date
    ) -> FetchDescriptor<Article> {
        var descriptor = FetchDescriptor<Article>(
            predicate: visiblePredicate(
                selection: selection, altVisible: altVisible, after: after, through: through
            ),
            sortBy: [SortDescriptor(\Article.publishedDate, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        descriptor.relationshipKeyPathsForPrefetching = [\.feed]
        return descriptor
    }

    /// Visibility as a predicate, for the fetches that cannot filter in Swift.
    ///
    /// Alt hidden admits a nil feed explicitly: in SQL `NULL != 'Alt'` is NULL, not true,
    /// so the plain inequality would drop feed-less articles that the Swift filter shows.
    /// Alt shown is a disjunction over the stored spellings and excludes a nil feed, as
    /// the Swift filter does.
    nonisolated private static func visiblePredicate(
        selection: ArticleSelection,
        altVisible: Bool,
        after: Date,
        through: Date
    ) -> Predicate<Article> {
        switch (selection, altVisible) {
        case (.category(let category), _):
            // A category on the wrong side of the alt setting has nothing visible. An
            // empty date range says so without a constant-false predicate.
            let lower = isAltCategory(category) == altVisible ? after : through
            return #Predicate {
                $0.publishedDate > lower && $0.publishedDate <= through
                    && $0.feed?.category == category
            }

        case (.all, false):
            return #Predicate {
                $0.publishedDate > after && $0.publishedDate <= through
                    && ($0.feed == nil || ($0.feed?.category != "Alt" && $0.feed?.category != "alt"))
            }

        case (.all, true):
            return #Predicate {
                $0.publishedDate > after && $0.publishedDate <= through
                    && ($0.feed?.category == "Alt" || $0.feed?.category == "alt")
            }

        case (.podcasts, false):
            return #Predicate {
                $0.publishedDate > after && $0.publishedDate <= through
                    && $0.audioUrl != nil
                    && ($0.feed == nil || ($0.feed?.category != "Alt" && $0.feed?.category != "alt"))
            }

        case (.podcasts, true):
            return #Predicate {
                $0.publishedDate > after && $0.publishedDate <= through
                    && $0.audioUrl != nil
                    && ($0.feed?.category == "Alt" || $0.feed?.category == "alt")
            }
        }
    }

    /// Whether a feed category is the Alt one, in any casing.
    nonisolated static func isAltCategory(_ category: String) -> Bool {
        category.lowercased() == "alt"
    }

    /// The largest date strictly earlier than `date`, turning an exclusive upper bound
    /// into the inclusive one the predicates use.
    nonisolated private static func justBefore(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.nextDown)
    }

    /// The exact rolling-window test, evaluated fresh so it does not drift.
    static func isWithinRollingWindow(
        _ article: Article,
        daysBack: Int,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Bool {
        article.publishedDate >= rollingCutoff(daysBack: daysBack, now: now, calendar: calendar)
    }

    /// Exactly `daysBack` days before `now`, with no rounding to midnight: the lower bound
    /// of a rolling window.
    static func rollingCutoff(daysBack: Int, now: Date, calendar: Calendar = .current) -> Date {
        calendar.date(byAdding: .day, value: -daysBack, to: now) ?? now
    }

    /// Store-wide totals excluding alt-category articles, counted exactly.
    ///
    /// The AI features describe the user's whole library ("you have N articles, M unread"),
    /// so these must not be window-scoped even though the articles handed to the AI are.
    ///
    /// Alt exclusion cannot go into a predicate (`lowercased()` is unavailable, and the
    /// workarounds fail SQL generation — see PredicateCapabilityProbeTests), so the alt
    /// contribution is counted per alt feed and subtracted. There are only ever a handful
    /// of feeds, and these are count queries that materialise nothing.
    static func nonAltCounts(in context: ModelContext) -> (total: Int, unread: Int) {
        let total = (try? context.fetchCount(FetchDescriptor<Article>())) ?? 0
        let unread = (try? context.fetchCount(
            FetchDescriptor<Article>(predicate: #Predicate { !$0.isRead })
        )) ?? 0

        let feeds = (try? context.fetch(FetchDescriptor<Feed>())) ?? []
        let altFeedIDs = feeds.filter { isAltCategory($0.category) }.map(\.id)

        var altTotal = 0
        var altUnread = 0
        for feedID in altFeedIDs {
            altTotal += (try? context.fetchCount(FetchDescriptor<Article>(
                predicate: #Predicate { $0.feed?.id == feedID }
            ))) ?? 0
            altUnread += (try? context.fetchCount(FetchDescriptor<Article>(
                predicate: #Predicate { $0.feed?.id == feedID && !$0.isRead }
            ))) ?? 0
        }

        return (max(total - altTotal, 0), max(unread - altUnread, 0))
    }

    /// Whether the store holds any article at all, visible or not. One `fetchLimit` 1
    /// fetch rather than a count over the whole table.
    static func storeHasArticles(in context: ModelContext) -> Bool {
        var descriptor = FetchDescriptor<Article>()
        descriptor.fetchLimit = 1
        return !((try? context.fetch(descriptor)) ?? []).isEmpty
    }

    /// Count-only descriptor for the store-wide totals.
    ///
    /// These correspond to TodayView's store-wide `storeTotals`, which
    /// apply neither a date window nor alt visibility, so they are expressible as pure
    /// counts and never need to materialise an object.
    static func totalCountDescriptor(unreadOnly: Bool) -> FetchDescriptor<Article> {
        unreadOnly
            ? FetchDescriptor(predicate: #Predicate { !$0.isRead })
            : FetchDescriptor(predicate: #Predicate { $0.isFavorite })
    }

    // MARK: - Swift-side filters

    /// True when an article should be visible for the given alt-visibility setting.
    ///
    /// Mirrors TodayView exactly, including the asymmetry for articles with no feed:
    /// included when alt is hidden (`nil != "alt"`), excluded when alt is shown.
    static func matchesAltVisibility(_ article: Article, altVisible: Bool) -> Bool {
        let isAlt = article.feed.map { isAltCategory($0.category) } ?? false
        return altVisible ? isAlt : !isAlt
    }

    /// True when an article satisfies the current selection.
    ///
    /// `.all` matches everything; `.podcasts` matches articles with audio; `.category`
    /// requires exact category equality, which excludes articles with no feed — matching
    /// TodayView's `feed?.category == selectedCategory`.
    static func matchesSelection(_ article: Article, selection: ArticleSelection) -> Bool {
        switch selection {
        case .all: return true
        case .podcasts: return article.hasPodcastAudio
        case .category(let category): return article.feed?.category == category
        }
    }

    /// Visible for the selection and the alt setting: the scope the window resolver, the
    /// probe and the list all share, before hide-read, favourites-only and search.
    static func isVisible(
        _ article: Article,
        selection: ArticleSelection,
        altVisible: Bool
    ) -> Bool {
        matchesAltVisibility(article, altVisible: altVisible)
            && matchesSelection(article, selection: selection)
    }

    /// The window narrowed to what the list should display.
    static func applyInMemoryFilters(
        _ articles: [Article],
        selection: ArticleSelection = .all,
        altVisible: Bool,
        hideRead: Bool,
        favoritesOnly: Bool,
        searchText: String
    ) -> [Article] {
        let scoped = articles.filter {
            isVisible($0, selection: selection, altVisible: altVisible)
        }
        return applyDisplayFilters(
            scoped,
            hideRead: hideRead,
            favoritesOnly: favoritesOnly,
            searchText: searchText
        )
    }

    /// Search / read / favourite only — the filters that narrow an already alt-filtered set.
    private static func applyDisplayFilters(
        _ articles: [Article],
        hideRead: Bool,
        favoritesOnly: Bool,
        searchText: String
    ) -> [Article] {
        var result = articles

        if !searchText.isEmpty {
            result = result.filter {
                $0.title.localizedCaseInsensitiveContains(searchText) ||
                $0.articleDescription?.localizedCaseInsensitiveContains(searchText) == true
            }
        }
        if hideRead {
            result = result.filter { !$0.isRead }
        }
        if favoritesOnly {
            result = result.filter { $0.isFavorite }
        }
        return result
    }

    /// Everything TodayView derives from the window, computed in one pass instead of six.
    struct Derived {
        /// What the list renders.
        var visible: [Article] = []
        /// Whether the window holds an article visible for the selection and the alt
        /// setting, judged before hide-read, favourites-only and search.
        var hasVisibleArticle = false
        /// Counted over the window scoped by selection only — **not** by alt visibility,
        /// and before hideRead/favoritesOnly/search.
        ///
        /// The missing alt scoping is not an oversight: TodayView's `unreadCount` and
        /// `favoritesCount` apply the date and category filters but never the alt filter,
        /// so with alt hidden the counts already include alt articles the list does not
        /// show. Reproduced verbatim to keep R3 — worth revisiting as its own fix, but
        /// changing it here would be a silent behaviour change hiding inside a perf pass.
        var unreadCount = 0
        var favoritesCount = 0
        /// Categories present in the alt-filtered window, deliberately **ignoring** the
        /// current selection: these feed the category switcher, so narrowing them to the
        /// selected category would leave the user with a single chip and no way back.
        var categories: Set<String> = []
        /// Whether any podcast article exists in the alt-filtered window, used to decide
        /// whether the Podcasts chip appears.
        var hasPodcastArticles = false
    }

    /// - Parameter window: articles from `windowDescriptor` — date-bounded (or
    ///   podcast-bypassed), and **not** category-filtered, since `categories` needs the
    ///   full window to populate the switcher.
    static func derive(
        window: [Article],
        selection: ArticleSelection,
        altVisible: Bool,
        hideRead: Bool,
        favoritesOnly: Bool,
        searchText: String
    ) -> Derived {
        var derived = Derived()
        var scoped: [Article] = []
        scoped.reserveCapacity(window.count)

        // One pass, three different scopings — each matching what TodayView does today.
        for article in window {
            let matchesSelection = matchesSelection(article, selection: selection)

            // Counts: selection only, deliberately not alt-scoped (see Derived).
            if matchesSelection {
                if !article.isRead { derived.unreadCount += 1 }
                if article.isFavorite { derived.favoritesCount += 1 }
            }

            guard matchesAltVisibility(article, altVisible: altVisible) else { continue }

            // Switcher inputs: whole alt-filtered window, ignoring selection.
            if let category = article.feed?.category { derived.categories.insert(category) }
            if article.hasPodcastAudio { derived.hasPodcastArticles = true }

            // List: alt and selection.
            if matchesSelection { scoped.append(article) }
        }

        derived.hasVisibleArticle = !scoped.isEmpty
        derived.visible = applyDisplayFilters(
            scoped,
            hideRead: hideRead,
            favoritesOnly: favoritesOnly,
            searchText: searchText
        )
        return derived
    }

    /// Which descriptor to fetch for a given selection.
    ///
    /// Only the date window (or the podcast bypass) is pushed into the predicate; category
    /// filtering stays in Swift so one fetch can serve both the list and the category
    /// switcher. The date window is where the reduction comes from — one day out of years
    /// of history — so keeping category in Swift costs little.
    static func descriptorSelection(for selection: ArticleSelection) -> ArticleSelection {
        switch selection {
        case .podcasts: return .podcasts
        case .all, .category: return .all
        }
    }

    // MARK: - Paged lists
    //
    // The list surfaces used to fetch their whole window (up to `defaultFetchLimit`, 3,000
    // rows) on the main thread and then filter, count and sort it in Swift inside `body`,
    // again on every render. On a 54-feed library that was a 2.3 s main-thread stall at
    // launch, repeated after every save during a sync, since each save refreshes the query.
    //
    // A paged list instead asks the store for exactly the rows it shows: every filter is in
    // the predicate, so a small `fetchLimit` cannot hide a row the reader should see, and the
    // page grows as the reader scrolls. What the old pass also produced — counts, category
    // chips, whether the window holds anything — comes from `listStats`, on a background
    // context. `derive` and `applyInMemoryFilters` above stay as the reference semantics:
    // ArticleQueryPagingTests checks the paged fetch returns what they return.

    /// Rows a paged list asks for at a time. Two to three screens on an iPad.
    nonisolated static let pageSize = 150

    /// Everything that narrows a list beyond its window and selection.
    nonisolated struct ListFilter: Equatable, Sendable {
        var altVisible: Bool
        var hideRead = false
        var favoritesOnly = false
        /// Matched against title and description. Empty means no search.
        var searchText = ""
    }

    /// The orders a list can be shown in. The sidebar's list column offers all three.
    nonisolated enum ListSort: Equatable, Sendable {
        case newest
        case oldest
        case title
    }

    /// A list's date range, both ends inclusive.
    nonisolated struct ListRange: Equatable, Sendable {
        var from: Date
        var through: Date

        /// No date bounds at all: what podcasts use, since episodes are infrequent and the
        /// whole back catalogue is expected (see `windowDescriptor`).
        static let unbounded = ListRange(from: .distantPast, through: .distantFuture)
    }

    /// The range a selection actually fetches over: podcasts ignore dates.
    nonisolated static func effectiveRange(_ range: ListRange, selection: ArticleSelection) -> ListRange {
        selection == .podcasts ? .unbounded : range
    }

    nonisolated static func sortDescriptors(_ sort: ListSort) -> [SortDescriptor<Article>] {
        switch sort {
        case .newest:
            return [SortDescriptor(\Article.publishedDate, order: .reverse)]
        case .oldest:
            return [SortDescriptor(\Article.publishedDate, order: .forward)]
        case .title:
            return [
                SortDescriptor(\Article.title, order: .forward),
                SortDescriptor(\Article.publishedDate, order: .reverse)
            ]
        }
    }

    /// One page — or several, as `limit` grows — of a list, with every filter in the
    /// predicate.
    ///
    /// Alt visibility uses the predicate forms PredicateCapabilityProbeTests proves equal to
    /// the Swift filter for the stored spellings "Alt" and "alt". A category spelled any
    /// other way would slip through, so callers keep a Swift `isVisible` pass over the page,
    /// which costs at most `limit` checks.
    nonisolated static func listDescriptor(
        selection: ArticleSelection,
        filter: ListFilter,
        range: ListRange,
        sort: ListSort = .newest,
        limit: Int
    ) -> FetchDescriptor<Article> {
        let range = effectiveRange(range, selection: selection)
        let scope = visiblePredicate(
            selection: selection,
            altVisible: filter.altVisible,
            after: justBefore(range.from),
            through: range.through
        )
        let predicate: Predicate<Article>
        if let display = displayPredicate(filter) {
            predicate = #Predicate<Article> { scope.evaluate($0) && display.evaluate($0) }
        } else {
            predicate = scope
        }
        var descriptor = FetchDescriptor(predicate: predicate, sortBy: sortDescriptors(sort))
        descriptor.fetchLimit = limit
        descriptor.relationshipKeyPathsForPrefetching = [\.feed]
        return descriptor
    }

    /// Hide-read, favourites-only and search as a predicate, or nil when none is on.
    ///
    /// Search uses `localizedStandardContains`, which `#Predicate` supports. It is case- and
    /// diacritic-insensitive, so "cafe" now also finds "café"; the Swift filter it replaces
    /// was case-insensitive only.
    nonisolated private static func displayPredicate(_ filter: ListFilter) -> Predicate<Article>? {
        let query = filter.searchText
        switch (filter.hideRead, filter.favoritesOnly, query.isEmpty) {
        case (false, false, true):
            return nil
        case (true, false, true):
            return #Predicate<Article> { !$0.isRead }
        case (false, true, true):
            return #Predicate<Article> { $0.isFavorite }
        case (true, true, true):
            return #Predicate<Article> { !$0.isRead && $0.isFavorite }
        case (false, false, false):
            return #Predicate<Article> {
                $0.title.localizedStandardContains(query)
                    || $0.articleDescription?.localizedStandardContains(query) == true
            }
        case (true, false, false):
            return #Predicate<Article> {
                !$0.isRead && ($0.title.localizedStandardContains(query)
                    || $0.articleDescription?.localizedStandardContains(query) == true)
            }
        case (false, true, false):
            return #Predicate<Article> {
                $0.isFavorite && ($0.title.localizedStandardContains(query)
                    || $0.articleDescription?.localizedStandardContains(query) == true)
            }
        case (true, true, false):
            return #Predicate<Article> {
                !$0.isRead && $0.isFavorite && ($0.title.localizedStandardContains(query)
                    || $0.articleDescription?.localizedStandardContains(query) == true)
            }
        }
    }

    // MARK: - List statistics

    /// What a list shows around its rows: the numbers in the filter menu, the category
    /// chips, and whether its window holds anything at all.
    nonisolated struct WindowStats: Equatable, Sendable {
        /// Over the window scoped by selection, not by Alt, before hide-read, favourites
        /// and search — the same scoping as `Derived.unreadCount`, and for the same reason.
        var unreadCount = 0
        var favoritesCount = 0
        /// Categories with a visible article in the window, ignoring the selection, as
        /// `Derived.categories`.
        var categories: Set<String> = []
        var hasPodcastArticles = false
        /// The window holds an article visible for the selection and Alt, judged before
        /// hide-read, favourites and search. Drives `.windowEmptied`.
        var hasVisibleArticle = false
    }

    /// Store-wide numbers: the totals in the filter menu, and the empty state's wording.
    nonisolated struct StoreTotals: Equatable, Sendable {
        var unread = 0
        var favorites = 0
        var hasArticles = false
        var hasFeeds = false
    }

    nonisolated struct ListStats: Equatable, Sendable {
        var window = WindowStats()
        var totals = StoreTotals()
    }

    /// Everything a list shows besides its rows, computed on a fresh background context.
    ///
    /// Count and one-row queries only: nothing here materialises the window. Run from a
    /// view's `.task`, never from `body`, and the main thread pays nothing.
    ///
    /// - Parameter range: the list's range, or nil when it has none (resolving, empty), in
    ///   which case only the store totals are filled in.
    @concurrent nonisolated static func listStats(
        container: ModelContainer,
        selection: ArticleSelection,
        altVisible: Bool,
        range: ListRange?
    ) async -> ListStats {
        #if DEBUG
        assert(!Thread.isMainThread, "listStats must not run on the main thread")
        #endif
        let interval = Perf.begin(.articleCountAggregate, "list stats")
        defer { Perf.end(interval) }

        let context = ModelContext(container)
        var stats = ListStats()
        stats.totals = storeTotals(in: context)
        if let range {
            stats.window = windowStats(
                in: context, selection: selection, altVisible: altVisible, range: range
            )
        }
        return stats
    }

    nonisolated static func storeTotals(in context: ModelContext) -> StoreTotals {
        var hasArticleDescriptor = FetchDescriptor<Article>()
        hasArticleDescriptor.fetchLimit = 1
        return StoreTotals(
            unread: (try? context.fetchCount(FetchDescriptor<Article>(predicate: #Predicate { !$0.isRead }))) ?? 0,
            favorites: (try? context.fetchCount(FetchDescriptor<Article>(predicate: #Predicate { $0.isFavorite }))) ?? 0,
            hasArticles: !((try? context.fetchIdentifiers(hasArticleDescriptor)) ?? []).isEmpty,
            hasFeeds: ((try? context.fetchCount(FetchDescriptor<Feed>())) ?? 0) > 0
        )
    }

    nonisolated static func windowStats(
        in context: ModelContext,
        selection: ArticleSelection,
        altVisible: Bool,
        range: ListRange
    ) -> WindowStats {
        var stats = WindowStats()

        // Counts: selection only, not Alt (see WindowStats).
        let counted = effectiveRange(range, selection: selection)
        let after = justBefore(counted.from)
        let through = counted.through
        let scope: Predicate<Article>
        switch selection {
        case .all:
            scope = #Predicate<Article> { $0.publishedDate > after && $0.publishedDate <= through }
        case .podcasts:
            scope = #Predicate<Article> {
                $0.publishedDate > after && $0.publishedDate <= through && $0.audioUrl != nil
            }
        case .category(let category):
            scope = #Predicate<Article> {
                $0.publishedDate > after && $0.publishedDate <= through
                    && $0.feed?.category == category
            }
        }
        stats.unreadCount = (try? context.fetchCount(FetchDescriptor<Article>(
            predicate: #Predicate<Article> { scope.evaluate($0) && !$0.isRead }
        ))) ?? 0
        stats.favoritesCount = (try? context.fetchCount(FetchDescriptor<Article>(
            predicate: #Predicate<Article> { scope.evaluate($0) && $0.isFavorite }
        ))) ?? 0

        // Chips: over the fetched window, which is every category's (or, for podcasts,
        // every episode's) — never narrowed to the selection, or the switcher would leave a
        // single chip and no way back.
        let windowSelection: ArticleSelection = selection == .podcasts ? .podcasts : .all
        let windowRange = effectiveRange(range, selection: windowSelection)
        let windowAfter = justBefore(windowRange.from)

        stats.hasPodcastArticles = exists(
            visiblePredicate(
                selection: .podcasts, altVisible: altVisible,
                after: windowAfter, through: windowRange.through
            ),
            in: context
        )

        let feeds = (try? context.fetch(FetchDescriptor<Feed>())) ?? []
        for category in Set(feeds.map(\.category)) where isAltCategory(category) == altVisible {
            let inCategory = visiblePredicate(
                selection: .category(category), altVisible: altVisible,
                after: windowAfter, through: windowRange.through
            )
            let predicate = windowSelection == .podcasts
                ? #Predicate<Article> { inCategory.evaluate($0) && $0.audioUrl != nil }
                : inCategory
            if exists(predicate, in: context) {
                stats.categories.insert(category)
            }
        }

        stats.hasVisibleArticle = hasVisibleArticle(
            in: context, selection: selection, altVisible: altVisible, range: range
        )
        return stats
    }

    /// Whether `range` holds an article visible for the selection and Alt. A few rows
    /// rather than one, rechecked in Swift, for an Alt category in a casing the predicate
    /// does not spell out (see `resolverRetryLimit`).
    nonisolated static func hasVisibleArticle(
        in context: ModelContext,
        selection: ArticleSelection,
        altVisible: Bool,
        range: ListRange
    ) -> Bool {
        let range = effectiveRange(range, selection: selection)
        var descriptor = FetchDescriptor<Article>(
            predicate: visiblePredicate(
                selection: selection, altVisible: altVisible,
                after: justBefore(range.from), through: range.through
            ),
            sortBy: [SortDescriptor(\Article.publishedDate, order: .reverse)]
        )
        descriptor.fetchLimit = resolverRetryLimit
        descriptor.relationshipKeyPathsForPrefetching = [\.feed]
        let candidates = (try? context.fetch(descriptor)) ?? []
        return candidates.contains {
            isVisibleOffMain($0, selection: selection, altVisible: altVisible)
        }
    }

    /// `isVisible` for background contexts. `hasPodcastAudio` is a computed property and so
    /// main-actor under this module's default isolation; this reads the stored field.
    nonisolated static func isVisibleOffMain(
        _ article: Article,
        selection: ArticleSelection,
        altVisible: Bool
    ) -> Bool {
        let isAlt = article.feed.map { isAltCategory($0.category) } ?? false
        guard altVisible ? isAlt : !isAlt else { return false }
        switch selection {
        case .all: return true
        case .podcasts: return article.audioUrl != nil
        case .category(let category): return article.feed?.category == category
        }
    }

    nonisolated private static func exists(_ predicate: Predicate<Article>, in context: ModelContext) -> Bool {
        var descriptor = FetchDescriptor<Article>(predicate: predicate)
        descriptor.fetchLimit = 1
        return !((try? context.fetchIdentifiers(descriptor)) ?? []).isEmpty
    }
}

//
//  TodayView.swift
//  Today
//
//  Main view showing today's articles from RSS feeds
//

import SwiftUI
import SwiftData
import Combine

struct TodayView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openURL) private var openURL

    @ObservedObject private var categoryManager = CategoryManager.shared
    @ObservedObject private var syncManager = BackgroundSyncManager.shared

    @State private var selectedCategory: String = "All"
    @State private var searchText = ""
    @State private var hideReadArticles = false
    @State private var showFavoritesOnly = false
    @State private var navigationState: NavigationState?
    @State private var isRefreshing = false
    @State private var showMarkAllReadConfirmation = false
    @State private var daysToLoad = 1 // Start with 1 day (today)
    /// Which window the list shows: Today, "Latest from <date>" when today is empty, or
    /// the empty state. Changed only through `send(_:)`. See ArticleWindowState.
    @State private var windowState = ArticleWindowState(referenceDate: .now)
    /// The row currently at the head of the list, so a stale row leaving the screen is
    /// not mistaken for the reader scrolling away from the top.
    @State private var firstRowID: PersistentIdentifier?
    /// Pages of `ArticleQuery.pageSize` rows the list has asked for. Grows as the reader
    /// reaches the last row; back to 1 whenever the list becomes a different list.
    @State private var pageCount = 1
    /// Counts, chips and store totals, computed off the main thread. See `refreshStats`.
    @State private var stats = ArticleQuery.ListStats()
    @State private var hasLoadedStats = false
    /// Bumped by every store save, so the stats follow syncs and read/favourite toggles.
    @State private var dataGeneration = 0
    @AppStorage("showAltCategory") private var showAltCategory = false // Global setting for Alt category visibility
    @State private var tapCount = 0
    @AppStorage("fontOption") private var fontOption: FontOption =  .serif
    @AppStorage("shortArticleBehavior") private var shortArticleBehavior: ShortArticleBehavior = .openInAppBrowser

    // Navigation state that bundles article ID with context
    struct NavigationState: Hashable {
        let articleID: PersistentIdentifier
        let context: [PersistentIdentifier]
    }

    /// The selection driving both the fetch and the in-memory filters.
    private var selection: ArticleSelection {
        ArticleSelection.from(
            selectedCategory: selectedCategory,
            podcastsTitle: String(localized: "Podcasts")
        )
    }

    /// Chips: "All", the virtual Podcasts entry when the window has audio, then the
    /// categories present in the window plus any custom ones the user has defined.
    private func categoryChips(_ windowStats: ArticleQuery.WindowStats) -> [String] {
        var feedCategories = windowStats.categories

        // Custom categories appear even before they have articles.
        for customCategory in categoryManager.customCategories {
            feedCategories.insert(customCategory)
        }

        // windowStats.categories is already alt-scoped, but custom categories are not.
        feedCategories = showAltCategory
            ? feedCategories.filter { $0.lowercased() == "alt" }
            : feedCategories.filter { $0.lowercased() != "alt" }

        var result = ["All"]
        let podcastsTitle = String(localized: "Podcasts")
        if windowStats.hasPodcastArticles {
            result.append(podcastsTitle)
        }
        // A feed category literally named "Podcasts" (or "All") would duplicate a chip, and
        // duplicate IDs in the ForEach below are undefined behaviour.
        feedCategories.subtract(result)
        return result + feedCategories.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    private func activeFilterCount(_ windowStats: ArticleQuery.WindowStats) -> Int {
        showFavoritesOnly ? windowStats.favoritesCount : windowStats.unreadCount
    }

    /// What the list is filtered by, all of it applied in the fetch.
    private var listFilter: ArticleQuery.ListFilter {
        ArticleQuery.ListFilter(
            altVisible: showAltCategory,
            hideRead: hideReadArticles,
            favoritesOnly: showFavoritesOnly,
            searchText: searchText
        )
    }

    private var listLimit: Int { ArticleQuery.pageSize * pageCount }

    /// Changes when the list becomes a different list. Paging restarts when it does;
    /// Load Previous (`daysToLoad`) grows the same list and keeps its pages.
    private var pagingIdentity: String {
        "\(selection)|\(listFilter)|\(windowState.listIdentity)"
    }

    /// Changes whenever the stats could have: a different window or selection, or a save.
    private var statsKey: String {
        "\(selection)|\(showAltCategory)|\(String(describing: windowState.listRange(daysToLoad: daysToLoad)))|\(dataGeneration)"
    }

    /// Counts, chips and store totals, from count queries on a background context.
    ///
    /// These used to be derived from the whole window in `body`, which is what made the list
    /// slow, and the totals were fetched on the main context — which is also what froze the
    /// Today tab on a category chip, since a fetch during `body` invalidates the query that
    /// is rendering. Nothing here touches the main context.
    private func refreshStats() async {
        // A sync saves in bursts; let one settle before counting. The first load goes at
        // once so the chips and menu are filled in with the list.
        if hasLoadedStats {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
        }
        let fresh = await ArticleQuery.listStats(
            container: modelContext.container,
            selection: selection,
            altVisible: showAltCategory,
            range: windowState.listRange(daysToLoad: daysToLoad)
        )
        guard !Task.isCancelled else { return }
        hasLoadedStats = true
        if fresh != stats { stats = fresh }
    }

    // Computed property for the dynamic title
    private var viewTitle: String {
        if let bounds = windowState.fallbackBounds {
            let date = ArticleWindowState.latestDateText(
                for: bounds.anchor, now: windowState.referenceDate
            )
            return String(localized: "Latest from \(date)")
        }
        if daysToLoad == 1 {
            return "Today"
        } else if daysToLoad == 2 {
            return "Yesterday"
        } else {
            return "\(daysToLoad - 1) Days Ago"
        }
    }

    // Label for the next day to load. In the fallback the next step is "the previous day
    // that has articles", which is not known until it is asked for, so there is no label.
    private var previousDayLabel: String? {
        if windowState.fallbackBounds != nil {
            return nil
        }
        if daysToLoad == 1 {
            return "Yesterday"
        } else if daysToLoad == 2 {
            return "2 days ago"
        } else {
            return "\(daysToLoad) days ago"
        }
    }

    var body: some View {
        // ArticleWindow owns the bounded @Query so the fetch can follow the window state,
        // daysToLoad and the selected category, which live here as @State.
        ArticleWindow(
            list: windowState.listRange(daysToLoad: daysToLoad).map {
                ArticleQuery.listDescriptor(
                    selection: selection, filter: listFilter, range: $0, limit: listLimit
                )
            },
            state: windowState,
            selection: selection,
            altVisible: showAltCategory,
            onProbeChange: { send(.probeChanged(found: $0)) }
        ) { window in
            content(window: window)
        }
        .onChange(of: pagingIdentity) { _, _ in
            pageCount = 1
        }
        .task(id: statsKey) {
            await refreshStats()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: ModelContext.didSave)
                .receive(on: DispatchQueue.main)
        ) { _ in
            dataGeneration &+= 1
        }
        // The moments the window may move. Each is an event; the state decides whether it
        // means a re-resolve. Nothing here runs from `body`.
        .modifier(ArticleWindowEvents(send: send))
        .onChange(of: showAltCategory) { _, _ in
            // A category from the other side of the Alt setting has nothing visible.
            selectedCategory = "All"
            resetToToday()
            send(.visibilityChanged)
        }
        .onChange(of: navigationState) { _, state in
            if state != nil {
                send(.articleOpened)
            }
        }
    }

    @ViewBuilder
    private func content(window: [Article]) -> some View {
        // The fetch already applied every filter and holds at most one page per page
        // asked for. This pass only catches an Alt category in a casing the predicate does
        // not spell out, over at most `listLimit` rows.
        let filteredArticles = Perf.measure(.articleListDerivation, "today: \(window.count) rows") {
            window.filter {
                ArticleQuery.isVisible($0, selection: selection, altVisible: showAltCategory)
            }
        }
        let windowStats = stats.window
        let categories = categoryChips(windowStats)
        // "No visible article" for the fallback: category and Alt only, so a list emptied
        // by hide-read, favourites-only or search keeps its own empty state.
        let windowHasVisibleArticle = windowStats.hasVisibleArticle
        // A full last page means there may be more behind it.
        let hasMoreRows = window.count >= listLimit

        NavigationStack {
            VStack(spacing: 0) {
                // Category filter
                if categories.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(categories, id: \.self) { category in
                                Button {
                                    selectedCategory = category
                                } label: {
                                    Text(category)
                                        .font(.subheadline)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 8)
                                        .background(
                                            selectedCategory == category ?
                                            Color.accentColor : Color.gray.opacity(0.2)
                                        )
                                        .foregroundStyle(
                                            selectedCategory == category ?
                                            .white : .primary
                                        )
                                        .cornerRadius(20)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                }

                // Articles list
                Group {
                    if windowState.mode == .resolving {
                        // Nothing list-shaped until the first resolve has landed, so an empty
                        // state cannot flash over a store that has articles.
                        Color.clear
                    } else if filteredArticles.isEmpty {
                        // Inside a scroll view so every empty state can be pulled to refresh.
                        ScrollView {
                            emptyState
                                .containerRelativeFrame([.horizontal, .vertical])
                        }
                        .refreshable {
                            await refreshFeeds()
                        }
                    } else {
                        List {
                            ForEach(filteredArticles, id: \.persistentModelID) { article in
                                Button {
                                    // Handle short articles based on user preference
                                    if article.hasMinimalContent && !article.isRedditPost {
                                        switch shortArticleBehavior {
                                        case .openInBrowser:
                                            // Open in default browser (Safari)
                                            if let url = article.articleURL {
                                                openURL(url)
                                                // In-app opens record this via navigationState;
                                                // Safari opens must too, or the list can move
                                                // on sceneBecameActive when the reader returns.
                                                send(.articleOpened)
                                                article.isRead = true
                                                try? modelContext.save()
                                            }
                                        case .openInAppBrowser, .openInArticleView:
                                            // Open in-app (either web view or article detail)
                                            let context = filteredArticles.map { $0.persistentModelID }
                                            navigationState = NavigationState(
                                                articleID: article.persistentModelID,
                                                context: context
                                            )
                                        }
                                    } else {
                                        // Regular articles always open in-app
                                        let context = filteredArticles.map { $0.persistentModelID }
                                        navigationState = NavigationState(
                                            articleID: article.persistentModelID,
                                            context: context
                                        )
                                    }
                                } label: {
                                    HStack {
                                        ArticleRowView(article: article, fontOption: fontOption)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .buttonStyle(.plain)
                                .id(article.persistentModelID)
                                .modifier(FirstRowTracking(
                                    isFirst: article.persistentModelID == filteredArticles.first?.persistentModelID,
                                    rowID: article.persistentModelID,
                                    firstRowID: $firstRowID,
                                    send: firstRowEvent
                                ))
                                .onAppear {
                                    // The last row asks for the next page.
                                    if hasMoreRows,
                                       article.persistentModelID == filteredArticles.last?.persistentModelID {
                                        pageCount += 1
                                    }
                                }
                                .swipeActions(edge: .leading) {
                                    Button {
                                        toggleRead(article)
                                    } label: {
                                        Label(
                                            article.isRead ? "Unread" : "Read",
                                            systemImage: article.isRead ? "envelope.badge" : "envelope.open"
                                        )
                                    }
                                    .tint(.accentColor)
                                }
                                .swipeActions(edge: .trailing) {
                                    Button {
                                        toggleFavorite(article)
                                    } label: {

                                        Label(
                                            article.isFavorite ? "Unfavorite" : "Favorite",
                                            systemImage: article.isFavorite ? "star.slash" : "star.fill"
                                        )
                                    }
                                    .tint(.yellow)
                                }
                            }

                            // Load more days button at the bottom, once every row of the
                            // current range is loaded. Hidden in the fallback once there is no
                            // earlier day with articles.
                            if windowState.canLoadPrevious && !hasMoreRows {
                                Button {
                                    loadMoreDays()
                                } label: {
                                    HStack {
                                        Spacer()
                                        VStack(spacing: 8) {
                                            Text("Load Previous Day")
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                            if let previousDayLabel {
                                                Text(previousDayLabel)
                                                    .font(.caption)
                                                    .foregroundStyle(.tertiary)
                                            }
                                        }
                                        Spacer()
                                    }
                                    .padding()
                                }
                                .listRowBackground(Color.clear)
                            }
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .refreshable {
                            await refreshFeeds()
                        }
                        .onAppear {
                            Perf.markFirstListShown("today")
                            // Screenshot mode's article scene: open the first article once.
                            if let first = filteredArticles.first, ScreenshotMode.shouldOpenFirstArticle() {
                                navigationState = NavigationState(
                                    articleID: first.persistentModelID,
                                    context: filteredArticles.map(\.persistentModelID)
                                )
                            }
                        }
                        // A different window is a different list: start it at the top rather
                        // than at the old list's scroll offset. Load Previous keeps the anchor,
                        // so it keeps the position.
                        .id(windowState.fallbackBounds?.anchor)
                    }
                }
                .overlay(alignment: .top) {
                    if windowState.showsNewArticlesControl {
                        NewArticlesButton { send(.newArticlesTapped) }
                    }
                }
            }
            .navigationTitle(viewTitle)
            // Pinned rather than left at the default `.automatic` placement.
            //
            // `.automatic` keeps the field collapsed until the list is pulled down, but this
            // list is also `.refreshable`, so the same downward drag drives pull-to-refresh —
            // which usually wins. The search field was effectively unreachable.
            //
            // It also fixes a dead spot: when the filtered list is empty this view renders a
            // ContentUnavailableView instead of the List, so there was no scrollable content
            // to pull and therefore no way to search at all.
            //
            // Costs a fixed row of vertical space. `navigationBarDrawer` is iOS-only, and
            // macOS puts search in the toolbar anyway, so the default stands there.
            #if os(iOS)
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search articles"
            )
            #else
            .searchable(text: $searchText, prompt: "Search articles")
            #endif
            .onChange(of: selectedCategory) { _, newCategory in
                // Don't reset time filter when selecting Podcasts - podcasts are infrequent
                // and users expect to see all their podcast episodes
                let podcastsCategory = String(localized: "Podcasts")
                if newCategory != podcastsCategory {
                    resetToToday()
                }
                // What counts as visible changed, so the window is resolved again for the
                // new category: it may have nothing today and need its own fallback.
                send(.visibilityChanged)
            }
            .onChange(of: windowHasVisibleArticle) { _, hasVisibleArticle in
                // The window emptied underneath the list (a feed was deleted, say).
                if !hasVisibleArticle {
                    send(.windowEmptied)
                }
            }
            .onChange(of: searchText) { _, _ in
                displayFilterChanged()
            }
            .onChange(of: hideReadArticles) { _, _ in
                displayFilterChanged()
            }
            .onChange(of: showFavoritesOnly) { _, _ in
                displayFilterChanged()
            }
            .navigationDestination(item: $navigationState) { state in
                if let article = modelContext.model(for: state.articleID) as? Article {
                    // For Reddit posts, show combined post + comments view
                    if article.isRedditPost {
                        if !state.context.isEmpty,
                           let currentIndex = state.context.firstIndex(of: state.articleID) {
                            let previousIndex = currentIndex - 1
                            let nextIndex = currentIndex + 1
                            let previousArticleID = previousIndex >= 0 ? state.context[previousIndex] : nil
                            let nextArticleID = nextIndex < state.context.count ? state.context[nextIndex] : nil

                            RedditPostView(
                                article: article,
                                previousArticleID: previousArticleID,
                                nextArticleID: nextArticleID,
                                onNavigateToPrevious: { prevID in
                                    Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 50_000_000)
                                        navigationState = NavigationState(articleID: prevID, context: state.context)
                                    }
                                },
                                onNavigateToNext: { nextID in
                                    Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 50_000_000)
                                        navigationState = NavigationState(articleID: nextID, context: state.context)
                                    }
                                }
                            )
                            .id(state.articleID)  // Force view refresh when article changes
                        } else {
                            RedditPostView(
                                article: article,
                                previousArticleID: nil,
                                nextArticleID: nil,
                                onNavigateToPrevious: { _ in },
                                onNavigateToNext: { _ in }
                            )
                        }
                    }
                    // For all other articles, show in-app article detail
                    // Use the captured navigation context (stable across view updates)
                    else if !state.context.isEmpty,
                       let currentIndex = state.context.firstIndex(of: state.articleID) {
                        let previousIndex = currentIndex - 1
                        let nextIndex = currentIndex + 1
                        let previousArticleID = previousIndex >= 0 ? state.context[previousIndex] : nil
                        let nextArticleID = nextIndex < state.context.count ? state.context[nextIndex] : nil

                        ArticleDetailSimple(
                            article: article,
                            previousArticleID: previousArticleID,
                            nextArticleID: nextArticleID,
                            onNavigateToPrevious: { prevID in
                                Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 50_000_000)
                                    navigationState = NavigationState(articleID: prevID, context: state.context)
                                }
                            },
                            onNavigateToNext: { nextID in
                                Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 50_000_000)
                                    navigationState = NavigationState(articleID: nextID, context: state.context)
                                }
                            }
                        )
                    } else {
                        ArticleDetailSimple(
                            article: article,
                            previousArticleID: nil,
                            nextArticleID: nil,
                            onNavigateToPrevious: { _ in },
                            onNavigateToNext: { _ in }
                        )
                    }
                }
            }
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .topBarLeading) {
                    if syncManager.isSyncInProgress {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    filterMenu(windowStats)
                }
                #else
                ToolbarItem(placement: .primaryAction) {
                    filterMenu(windowStats)
                }
                ToolbarItem(placement: .navigation) {
                    if syncManager.isSyncInProgress {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                #endif
            }
            .confirmationDialog(
                selectedCategory == "All"
                    ? "Mark all \(windowStats.unreadCount) articles as read?"
                    : "Mark all \(windowStats.unreadCount) articles in \(selectedCategory) as read?",
                isPresented: $showMarkAllReadConfirmation,
                titleVisibility: .visible
            ) {
                Button("Mark All as Read", role: .destructive) {
                    markAllAsRead()
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This cannot be undone.")
            }
        }
        // The derived-field backfill used to run here on every appearance. It now runs once
        // off the main actor from TodayApp — see DatabaseMigration.backfillDerivedArticleFields.
    }

    /// Why the list is empty. Favourites-only, hide-read and search keep their own
    /// messages and are checked first: the window has articles, the filter hid them.
    /// Past those, nothing visible exists, and the copy says which case that is.
    @ViewBuilder
    private var emptyState: some View {
        if showFavoritesOnly && stats.totals.hasArticles {
            ContentUnavailableView(
                "No Favorites Yet",
                systemImage: "star",
                description: Text("Swipe left on articles to add them to favorites.")
            )
        } else if hideReadArticles && stats.totals.hasArticles {
            ContentUnavailableView(
                "No Unread Articles",
                systemImage: "checkmark.circle",
                description: Text("You're all caught up! Tap the filter icon to show read articles.")
            )
        } else if !searchText.isEmpty && stats.totals.hasArticles {
            ContentUnavailableView.search(text: searchText)
        } else {
            ArticleListEmptyContent(
                emptyCase: .resolve(
                    hasFeeds: stats.totals.hasFeeds,
                    isSyncing: syncManager.isSyncInProgress,
                    storeHasArticles: stats.totals.hasArticles
                ),
                nothingFetchedHint: Text("Nothing has been fetched yet. Pull down to refresh.")
            )
        }
    }

    private func filterMenu(_ windowStats: ArticleQuery.WindowStats) -> some View {
        Menu {
            Section("Read Status") {
                Button {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        hideReadArticles = false
                    }
                } label: {
                    Label("Show All", systemImage: hideReadArticles ? "circle" : "checkmark.circle")
                }

                Button {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        hideReadArticles = true
                    }
                } label: {
                    Label("Unread Only", systemImage: hideReadArticles ? "checkmark.circle" : "circle")
                }
            }

            Section("Favorites") {
                Button {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        showFavoritesOnly = false
                    }
                } label: {
                    Label("All Articles", systemImage: showFavoritesOnly ? "circle" : "checkmark.circle")
                }

                Button {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        showFavoritesOnly = true
                    }
                } label: {
                    Label("Favorites Only", systemImage: showFavoritesOnly ? "checkmark.circle" : "circle")
                }
            }

            Divider()

            Button(role: .destructive) {
                showMarkAllReadConfirmation = true
            } label: {
                Label("Mark All as Read", systemImage: "checkmark.circle.fill")
            }

            Divider()

            // Show filtered counts with total in parentheses
            if windowState.fallbackBounds != nil || daysToLoad > 1 || selectedCategory != "All" {
                Text("\(windowStats.unreadCount) unread (\(stats.totals.unread) total) • \(windowStats.favoritesCount) favorites (\(stats.totals.favorites) total)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("\(windowStats.unreadCount) unread • \(windowStats.favoritesCount) favorites")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: (hideReadArticles || showFavoritesOnly) ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                if hideReadArticles || showFavoritesOnly {
                    if activeFilterCount(windowStats) > 0 {
                        Text("\(activeFilterCount(windowStats))")
                            .font(.caption2)
                            .fontWeight(.semibold)
                    }
                }
            }
        }
    }

    private func markAllAsRead() {
        // Deliberately store-wide and unwindowed, matching the previous behaviour: "mark all
        // as read" clears every unread article in the category, not just the visible window.
        // Fetched with a predicate rather than filtered from a full-table query.
        var articlesToMark = (try? modelContext.fetch(FetchDescriptor<Article>(
            predicate: #Predicate { !$0.isRead }
        ))) ?? []

        // Filter by category if not "All"
        if selectedCategory != "All" {
            articlesToMark = articlesToMark.filter { $0.feed?.category == selectedCategory }
        }

        // Mark articles as read
        for article in articlesToMark {
            article.isRead = true
        }

        try? modelContext.save()
    }

    private func toggleRead(_ article: Article) {
        article.isRead.toggle()
        try? modelContext.save()
    }

    private func toggleFavorite(_ article: Article) {
        article.isFavorite.toggle()
        try? modelContext.save()
    }

    private func refreshFeeds() async {
        isRefreshing = true

        // Returns when the sync this started, or the one already running that it joined,
        // has finished — so the indicator stays up until articles have landed. Overlap is
        // handled there too: a pull during a full sync waits on it; a pull during an
        // automatic pass (launch, foreground), which only fetches due feeds, queues a full
        // pass after it and waits for that.
        await syncManager.syncAndWait()

        // Keep refresh indicator visible for a moment so user sees it completed
        try? await Task.sleep(for: .milliseconds(300))
        isRefreshing = false
    }

    private func loadMoreDays() {
        guard let bounds = windowState.fallbackBounds else {
            daysToLoad += 1
            return
        }
        // In the fallback "previous day" is the previous day that has visible articles,
        // which may be a week further back. Stepping daysToLoad would walk empty days.
        let previous = ArticleQuery.resolveWindow(
            in: modelContext,
            selection: selection,
            altVisible: showAltCategory,
            windowStart: .distantPast,
            now: windowState.referenceDate,
            before: bounds.lowerBound
        )
        send(.loadedPrevious(previous))
    }

    /// Search, hide-read and favourites-only. In Today they drop any extra days, as they
    /// always have. In the fallback they act on the list being shown and leave its
    /// range alone, including one extended by Load Previous.
    private func displayFilterChanged() {
        if windowState.fallbackBounds == nil {
            resetToToday()
        }
        send(.displayFilterChanged)
    }

    // MARK: - Window state

    /// The only way the window state changes. Runs the resolver when the state asks.
    private func send(_ event: ArticleWindowState.Event) {
        var next = windowState
        let effect = next.handle(event)
        // Most events change nothing; skip the write so they do not invalidate the view.
        if next != windowState {
            windowState = next
        }
        if effect == .resolve {
            resolveWindow()
        }
    }

    /// One bounded fetch on the main context, measured at 4.4 to 7.1 ms on a 9,651-article
    /// store (docs/performance-baseline.md). The mode, bounds and reference date are
    /// replaced together, so the list goes from one window to the next with no empty
    /// state between.
    private func resolveWindow() {
        let now = Date.now
        let selection = self.selection
        let resolution = ArticleQuery.resolveWindow(
            in: modelContext,
            selection: selection,
            altVisible: showAltCategory,
            windowStart: ArticleWindowState.normalWindowStart(selection: selection, now: now),
            now: now
        )
        var next = windowState
        next.handle(.resolved(resolution, selection: selection, now: now))
        if next.fallbackBounds != nil {
            // The fallback widens by its own lower bound, never by daysToLoad.
            daysToLoad = 1
        }
        windowState = next
        Perf.launchMilestone("today window resolved: \(String(describing: next.mode))")
    }

    private func resetToToday() {
        daysToLoad = 1
    }

    /// `send` for the head row. Reaching the top while viewing several days drops back to
    /// today before the state hears about it.
    private func firstRowEvent(_ event: ArticleWindowState.Event) {
        if case .firstRowAppeared = event, daysToLoad > 1 {
            resetToToday()
        }
        send(event)
    }

    private func toggleAltCategory() {
        showAltCategory.toggle()
        // Reset filters when toggling Alt category
        selectedCategory = "All"
        resetToToday()
    }
}

struct ArticleRowView: View {
    let article: Article
    let fontOption: FontOption
    var isInFeedView: Bool = false // When true, show author for Reddit posts; when false, show subreddit

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(article.title.decodeHTMLEntities())
                    .font(fontOption == .serif ?
                        .system(.headline, design: .serif) :
                        .system(.headline, design: .default))
                    .fontWeight(article.isRead ? .regular : .semibold)

                // Prefer the value computed at insert. The fallback only fires for articles
                // that predate the cache and have not been backfilled yet — stripping HTML
                // here costs five regular expressions per row while scrolling.
                if let plainText = article.plainTextDescription ?? article.articleDescription?.htmlToPlainText {
                    Text(plainText)
                        .font(fontOption == .serif ?
                            .system(.subheadline, design: .serif) :
                            .system(.subheadline, design: .default))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                HStack {
                    Text(article.publishedDate, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    // For Reddit posts, show subreddit in Today view, author in feed view
                    if article.isRedditPost {
                        if isInFeedView {
                            // In feed view, show author since subreddit is already known
                            if let author = article.author {
                                Text("•")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)

                                Text(author)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            // In Today view, show subreddit for context
                            if let subreddit = article.redditSubreddit {
                                Text("•")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)

                                Text("r/\(subreddit)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        // For non-Reddit posts, show feed title as before
                        if let feedTitle = article.feed?.title {
                            Text("•")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)

                            Text(feedTitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()
                    if article.hasPodcastAudio {
                        Image(systemName: "waveform")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                    } else if article.hasMinimalContent && !article.isRedditPost {
                        Image(systemName: "arrow.up.forward.square")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if article.isRead {
                        Image(systemName: "envelope.open.fill")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                    }
                    if article.isFavorite {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundStyle(.yellow)
                    }
                }
            }

            // Display article image if available
            if let imageUrl = article.imageUrl {
                // Convert HTTP to HTTPS for ATS compliance
                let secureUrl = imageUrl.hasPrefix("http://")
                    ? imageUrl.replacingOccurrences(of: "http://", with: "https://")
                    : imageUrl
                AsyncImage(url: URL(string: secureUrl)) { phase in
                    switch phase {
                    case .empty:
                        ProgressView()
                            .frame(width: 80, height: 80)
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 80, height: 80)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    case .failure:
                        Image(systemName: "photo")
                            .foregroundStyle(.gray)
                            .frame(width: 80, height: 80)
                            .background(Color.gray.opacity(0.1))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    @unknown default:
                        EmptyView()
                    }
                }
            }
        }
    }
}

struct ArticleDetailView: View {
    let article: Article
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(article.title)
                    .font(.title2)
                    .fontWeight(.bold)

                HStack {
                    if let author = article.author {
                        Text("By \(author)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(article.publishedDate, style: .date)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Divider()

                // Plain text only. The WebKit HTML importer this used to call parses feed
                // markup on the main actor and synchronously fetches externally referenced
                // subresources, so a feed could turn a render into an outbound request.
                // Prefer the value computed at insert; the fallback covers rows that predate
                // the cache and have not been backfilled yet.
                if let description = article.plainTextDescription
                    ?? article.articleDescription?.htmlToPlainText {
                    Text(description)
                        .font(.body)
                }

                Button {
                    if let url = article.articleURL {
                        openURL(url)
                    }
                } label: {
                    Label("Read Full Article", systemImage: "safari")
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.accentColor)
                        .foregroundStyle(.white)
                        .cornerRadius(10)
                }
                .padding(.top)
            }
            .padding()
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

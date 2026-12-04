//
//  ContentView.swift
//  Today
//
//  Main view with adaptive layout for iPhone (TabView) and iPad (NavigationSplitView)
//

import SwiftUI
import SwiftData
import OSLog
import Combine

private let logger = Logger(subsystem: "com.today.app", category: "ContentView")

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage("appearanceMode") private var appearanceMode: AppearanceMode = .system
    @AppStorage("accentColor") private var accentColor: AccentColorOption = .orange
    @StateObject private var audioPlayer = ArticleAudioPlayer.shared
    @StateObject private var podcastPlayer = PodcastAudioPlayer.shared

    // Mini player height including padding (per player)
    private static let miniPlayerHeight: CGFloat = 120

    private var isTTSActive: Bool {
        audioPlayer.isPlaying || audioPlayer.isPaused
    }

    private var isPodcastActive: Bool {
        podcastPlayer.isPlaying || podcastPlayer.isPaused
    }

    private var totalMiniPlayerHeight: CGFloat {
        var height: CGFloat = 0
        if isTTSActive { height += Self.miniPlayerHeight }
        if isPodcastActive { height += Self.miniPlayerHeight }
        return height
    }

    var body: some View {
        Group {
            #if os(macOS)
            // Mac always uses sidebar layout
            SidebarContentView(modelContext: modelContext)
            #else
            if horizontalSizeClass == .regular {
                // iPad layout with sidebar
                SidebarContentView(modelContext: modelContext)
            } else {
                // iPhone layout with tab bar
                CompactContentView(modelContext: modelContext)
            }
            #endif
        }
        .preferredColorScheme(appearanceMode.colorScheme)
        .tint(accentColor.color)
        .onAppear {
            // Pre-warm WebView pool for faster article loading
            _ = WebViewPool.shared
        }
    }
}

// MARK: - Compact Layout (iPhone)
#if os(iOS)
struct CompactContentView: View {
    let modelContext: ModelContext
    @StateObject private var audioPlayer = ArticleAudioPlayer.shared
    @StateObject private var podcastPlayer = PodcastAudioPlayer.shared
    
    private static let miniPlayerHeight: CGFloat = 120
    
    private var isTTSActive: Bool {
        audioPlayer.isPlaying || audioPlayer.isPaused
    }
    
    private var isPodcastActive: Bool {
        podcastPlayer.isPlaying || podcastPlayer.isPaused
    }
    
    private var totalMiniPlayerHeight: CGFloat {
        var height: CGFloat = 0
        if isTTSActive { height += Self.miniPlayerHeight }
        if isPodcastActive { height += Self.miniPlayerHeight }
        return height
    }
    
    var body: some View {
        ZStack(alignment: .bottom) {
            TabView {
                TodayView()
                    .tabItem {
                        Label("Today", systemImage: "newspaper")
                    }

                FeedListView(modelContext: modelContext)
                    .tabItem {
                        Label("Feeds", systemImage: "list.bullet")
                    }

                AIChatView()
                    .tabItem {
                        Label("AI Summary", systemImage: "sparkles")
                    }

                SettingsView()
                    .tabItem {
                        Label("Settings", systemImage: "gear")
                    }
            }
            .padding(.bottom, totalMiniPlayerHeight)

            // Global mini audio player (sits above tab bar)
            MiniAudioPlayer()
        }
    }
}
#endif

// MARK: - Sidebar Layout (iPad/Mac) - Three Column

/// Owns the sidebar's article window: which days the Today column shows and when that may
/// change. See ArticleWindowState.
///
/// The normal window is the rolling 7 days. After a longer gap it is empty, and the column
/// shows "Latest from <date>" instead of a blank list, exactly as the compact Today list
/// does against its own window.
///
/// The state lives here, one level above the split view, because the window's rows are
/// read by all three columns' worth of code: the list, the detail column's previous and
/// next, and the launch auto-select. `ArticleWindow` re-runs the fetch whenever the state
/// changes and hands the rows down, which a `@Query` declared in the split view itself
/// could not do: its descriptor is built in `init`, out of reach of view state.
struct SidebarContentView: View {
    let modelContext: ModelContext
    @AppStorage("showAltCategory") private var showAltFeeds = false

    /// Changed only through `send(_:)`.
    @State private var windowState = ArticleWindowState(referenceDate: .now)

    enum SidebarItem: Hashable {
        case today
        case feeds
        case feed(PersistentIdentifier)
        case aiChat
        case settings
    }

    /// The rolling window the sidebar's Today list shows.
    static let recentWindowDays = 7

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    var body: some View {
        ArticleWindow(
            list: windowState.rollingListDescriptor(daysBack: Self.recentWindowDays),
            state: windowState,
            selection: .all,
            altVisible: showAltFeeds,
            onProbeChange: { send(.probeChanged(found: $0)) }
        ) { window in
            SidebarSplitView(
                modelContext: modelContext,
                windowArticles: window,
                windowState: windowState,
                send: send,
                loadPrevious: loadPrevious
            )
        }
        // The moments the window may move, as in TodayView.
        .modifier(ArticleWindowEvents(send: send))
        .onChange(of: showAltFeeds) { _, _ in
            send(.visibilityChanged)
        }
    }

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

    /// One bounded fetch on the main context. The mode, bounds and reference date are
    /// replaced together, so the column goes from one window to the next with no empty
    /// state between.
    private func resolveWindow() {
        let now = Date.now
        let resolution = ArticleQuery.resolveWindow(
            in: modelContext,
            selection: .all,
            altVisible: showAltFeeds,
            windowStart: ArticleWindowState.rollingWindowStart(
                daysBack: Self.recentWindowDays, now: now
            ),
            now: now
        )
        var next = windowState
        next.handle(.resolved(resolution, selection: .all, now: now))
        if next != windowState {
            windowState = next
        }
    }

    /// In "Latest from <date>", the previous day that has visible articles.
    private func loadPrevious() {
        guard let bounds = windowState.fallbackBounds else { return }
        let previous = ArticleQuery.resolveWindow(
            in: modelContext,
            selection: .all,
            altVisible: showAltFeeds,
            windowStart: .distantPast,
            now: windowState.referenceDate,
            before: bounds.lowerBound
        )
        send(.loadedPrevious(previous))
    }
}

/// What the launch auto-select should do now.
///
/// The sidebar selects the first article once, for the first window it shows. Every later
/// change of window must leave the selection alone: selecting an article opens it, and
/// opening it marks it read.
enum SidebarLaunchAutoSelect: Equatable {
    /// The first window, or its rows, has not landed yet.
    case wait
    case selectFirst
    /// Launch is over. Nothing is selected automatically from here on.
    case close

    static func decide(
        mode: ArticleWindowState.Mode,
        hasRows: Bool,
        hasSelection: Bool
    ) -> SidebarLaunchAutoSelect {
        if hasSelection { return .close }
        switch mode {
        case .resolving:
            return .wait
        case .empty:
            // Articles that arrive later arrive as a change of window.
            return .close
        case .today, .latest:
            return hasRows ? .selectFirst : .wait
        }
    }
}

/// Where previous and next go from the open article.
///
/// The open article can be missing from the list: the launch auto-select picks from
/// "Latest from <date>", and a catch-up sync can then move the list to newer articles
/// without touching the selection. Previous and next then go to the first article of the
/// list, rather than doing nothing.
enum ArticleNavigation {
    enum Direction {
        case previous
        case next
    }

    /// The index to select, or nil when there is nowhere to go.
    nonisolated static func targetIndex<ID: Equatable>(
        _ direction: Direction,
        ids: [ID],
        currentID: ID
    ) -> Int? {
        guard !ids.isEmpty else { return nil }
        guard let index = ids.firstIndex(of: currentID) else { return 0 }
        switch direction {
        case .previous:
            return index > 0 ? index - 1 : nil
        case .next:
            return index < ids.count - 1 ? index + 1 : nil
        }
    }
}

/// The three columns. Reads the Today rows it is handed and reports events upwards; it
/// holds no window state of its own.
struct SidebarSplitView: View {
    typealias SidebarItem = SidebarContentView.SidebarItem

    let modelContext: ModelContext
    /// Rows fetched for the current window by `SidebarContentView`.
    let windowArticles: [Article]
    let windowState: ArticleWindowState
    let send: (ArticleWindowState.Event) -> Void
    let loadPrevious: () -> Void

    @Query(sort: \Feed.title) private var feeds: [Feed]
    @ObservedObject private var syncManager = BackgroundSyncManager.shared

    /// Open from launch until the first window has been shown. See SidebarLaunchAutoSelect.
    @State private var launchAutoSelectPending = true

    @AppStorage("showAltCategory") private var showAltFeeds = false
    @AppStorage("accentColor") private var accentColor: AccentColorOption = .orange
    @State private var selectedSidebarItem: SidebarItem? = .today
    @State private var selectedArticle: Article?
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @StateObject private var audioPlayer = ArticleAudioPlayer.shared
    @StateObject private var podcastPlayer = PodcastAudioPlayer.shared
    @FocusState private var detailColumnFocused: Bool

    init(
        modelContext: ModelContext,
        windowArticles: [Article],
        windowState: ArticleWindowState,
        send: @escaping (ArticleWindowState.Event) -> Void,
        loadPrevious: @escaping () -> Void
    ) {
        self.modelContext = modelContext
        self.windowArticles = windowArticles
        self.windowState = windowState
        self.send = send
        self.loadPrevious = loadPrevious
    }

    private static let miniPlayerHeight: CGFloat = 120

    private var isTTSActive: Bool {
        audioPlayer.isPlaying || audioPlayer.isPaused
    }

    private var isPodcastActive: Bool {
        podcastPlayer.isPlaying || podcastPlayer.isPaused
    }

    private var totalMiniPlayerHeight: CGFloat {
        var height: CGFloat = 0
        if isTTSActive { height += Self.miniPlayerHeight }
        if isPodcastActive { height += Self.miniPlayerHeight }
        return height
    }

    // Filter feeds based on Alt category visibility
    private var visibleFeeds: [Feed] {
        if showAltFeeds {
            return feeds.filter { $0.category.lowercased() == "alt" }
        } else {
            return feeds.filter { $0.category.lowercased() != "alt" }
        }
    }

    // Group feeds by category (normalized to lowercase for consistent grouping)
    private var feedsByCategory: [(category: String, feeds: [Feed])] {
        let grouped = Dictionary(grouping: visibleFeeds) { $0.category.lowercased() }
        return grouped.sorted { $0.key < $1.key }
            .map { (category: $0.key, feeds: $0.value.sorted { $0.title < $1.title }) }
    }

    var body: some View {
        // Derived once per pass: the Today column, the detail column's previous and next,
        // and the emptied-window check below all read the same rows.
        let rows = recentArticles
        ZStack(alignment: .bottom) {
            mainSplitView(todayRows: rows)
            MiniAudioPlayer()
        }
        .onChange(of: selectedSidebarItem) { oldValue, newValue in
            logger.info("📍 Sidebar selection changed: \(String(describing: oldValue)) → \(String(describing: newValue))")
        }
        .onChange(of: selectedArticle) { oldValue, newValue in
            logger.info("📄 Article selection changed: \(oldValue?.title ?? "nil") → \(newValue?.title ?? "nil")")
        }
        .onAppear {
            logger.info("🚀 SidebarContentView appeared with \(self.feeds.count) feeds, \(self.windowArticles.count) articles in window")
        }
        // The launch auto-select has three chances to run: now, when the first resolve
        // lands, and when that window's rows arrive.
        .task {
            autoSelectForLaunch()
        }
        .onChange(of: windowState.mode) { _, _ in
            autoSelectForLaunch()
        }
        .onChange(of: rows.isEmpty) { _, isEmpty in
            if isEmpty {
                // The window emptied underneath the list (a feed was deleted, say, or Alt
                // was switched), judged before the column's own filter and search.
                send(.windowEmptied)
            } else {
                autoSelectForLaunch()
            }
        }
    }

    /// Selects the first article of the first window shown, once. Keying it on the row
    /// count going from zero to something would not do: a change of window does that too.
    ///
    /// It writes `selectedArticle` directly rather than through `readerSelection`, so it
    /// does not count as the reader opening an article.
    private func autoSelectForLaunch() {
        guard launchAutoSelectPending else { return }
        let rows = recentArticles
        switch SidebarLaunchAutoSelect.decide(
            mode: windowState.mode, hasRows: !rows.isEmpty, hasSelection: selectedArticle != nil
        ) {
        case .wait:
            break
        case .close:
            launchAutoSelectPending = false
        case .selectFirst:
            launchAutoSelectPending = false
            if let firstArticle = rows.first {
                selectedArticle = firstArticle
                logger.info("📄 Auto-selected first article: \(firstArticle.title)")
            }
        }
    }

    /// `selectedArticle` for the reader's own choices: a row, previous or next. Opening an
    /// article this way is what stops "Latest from <date>" moving to newer articles by
    /// itself.
    private var readerSelection: Binding<Article?> {
        Binding(
            get: { selectedArticle },
            set: { newValue in
                if let newValue, newValue.id != selectedArticle?.id {
                    send(.articleOpened)
                }
                selectedArticle = newValue
            }
        )
    }

    // MARK: - Navigation Helpers

    private func navigateToNextArticle() {
        guard let current = selectedArticle else { return }
        let list = currentArticlesList(todayRows: recentArticles)
        guard let target = ArticleNavigation.targetIndex(
            .next, ids: list.map(\.id), currentID: current.id
        ) else {
            return
        }
        send(.articleOpened)
        selectedArticle = list[target]
        logger.info("⌨️ Navigated to next article via keyboard: \(list[target].title)")
    }

    private func navigateToPreviousArticle() {
        guard let current = selectedArticle else { return }
        let list = currentArticlesList(todayRows: recentArticles)
        guard let target = ArticleNavigation.targetIndex(
            .previous, ids: list.map(\.id), currentID: current.id
        ) else {
            return
        }
        send(.articleOpened)
        selectedArticle = list[target]
        logger.info("⌨️ Navigated to previous article via keyboard: \(list[target].title)")
    }

    /// Articles for the sidebar's Today list: whatever window `SidebarContentView`
    /// resolved, the rolling 7 days or the days behind "Latest from <date>".
    ///
    /// Derived rather than cached. The query is bounded to the window, so there is nothing
    /// expensive to keep, and a cache keyed on the article count would serve stale rows
    /// after a sync that replaced articles without changing the total. `body` derives it
    /// once and hands the rows down.
    private var recentArticles: [Article] {
        Perf.measure(.articleListDerivation, "sidebar: \(windowArticles.count) in window") {
            windowState.rollingWindowArticles(
                windowArticles,
                daysBack: SidebarContentView.recentWindowDays,
                altVisible: showAltFeeds
            )
        }
    }

    /// "Today", or "Latest from <date>" while the fallback is showing.
    private var todayTitle: String {
        if let bounds = windowState.fallbackBounds {
            let date = ArticleWindowState.latestDateText(
                for: bounds.anchor, now: windowState.referenceDate
            )
            return String(localized: "Latest from \(date)")
        }
        return String(localized: "Today")
    }

    /// The Today column, in whichever window is showing.
    private func todayColumn(_ rows: [Article]) -> some View {
        ArticleListColumn(
            articles: rows,
            title: todayTitle,
            selectedArticle: readerSelection,
            emptyCase: rows.isEmpty
                ? .resolve(
                    hasFeeds: !feeds.isEmpty,
                    isSyncing: syncManager.isSyncInProgress,
                    storeHasArticles: storeHasArticles
                )
                : .plain,
            window: ArticleListWindow(state: windowState, send: send, loadPrevious: loadPrevious)
        )
    }

    /// Whether the store holds any article at all, visible or not. Only read while the
    /// Today column's empty state is on screen.
    private var storeHasArticles: Bool {
        ArticleQuery.storeHasArticles(in: modelContext)
    }

    // MARK: - Main Split View
    private func mainSplitView(todayRows: [Article]) -> some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebarList
                .navigationTitle("Today")
                .listStyle(.sidebar)
        } content: {
            contentColumnView(todayRows: todayRows)
        } detail: {
            detailColumnView(todayRows: todayRows)
        }
        .navigationSplitViewStyle(.balanced)
        .padding(.bottom, totalMiniPlayerHeight)
        #if os(macOS)
        .focusedSceneValue(\.selectedArticle, $selectedArticle)
        .modifier(KeyboardShortcutsModifier(
            selectedSidebarItem: $selectedSidebarItem,
            onNextArticle: navigateToNextArticle,
            onPreviousArticle: navigateToPreviousArticle
        ))
        #endif
    }

    // MARK: - Detail Column View
    @ViewBuilder
    private func detailColumnView(todayRows: [Article]) -> some View {
        if let article = selectedArticle {
            ArticleDetailColumn(
                article: article,
                articles: currentArticlesList(todayRows: todayRows),
                selectedArticle: readerSelection
            )
            .id(article.id)
        } else {
            ContentUnavailableView(
                "Select an Article",
                systemImage: "doc.text",
                description: Text("Choose an article from the list to read it here.")
            )
        }
    }

    // MARK: - Content Column View
    @ViewBuilder
    private func contentColumnView(todayRows: [Article]) -> some View {
        if let selected = selectedSidebarItem {
            switch selected {
            case .today:
                todayColumn(todayRows)
            case .feeds:
                #if os(macOS)
                FeedListView(modelContext: modelContext, selectedArticle: $selectedArticle)
                #else
                FeedListView(modelContext: modelContext)
                #endif
            case .feed(let feedId):
                if let feed = feeds.first(where: { $0.id == feedId }) {
                    ArticleListColumn(
                        articles: feed.articles?.sorted { $0.publishedDate > $1.publishedDate } ?? [],
                        title: feed.title,
                        selectedArticle: $selectedArticle
                    )
                } else {
                    ContentUnavailableView(
                        "Feed Not Found",
                        systemImage: "doc.text.fill.badge.questionmark",
                        description: Text("This feed is no longer available.")
                    )
                }
            case .aiChat:
                AIChatView()
            case .settings:
                SettingsView()
            }
        } else {
            todayColumn(todayRows)
        }
    }

    // Current articles list based on sidebar selection (for prev/next navigation)
    private func currentArticlesList(todayRows: @autoclosure () -> [Article]) -> [Article] {
        guard let selected = selectedSidebarItem else {
            return todayRows()
        }
        switch selected {
        case .today:
            return todayRows()
        case .feed(let feedId):
            if let feed = feeds.first(where: { $0.id == feedId }) {
                return feed.articles?.sorted { $0.publishedDate > $1.publishedDate } ?? []
            }
            return []
        case .feeds, .aiChat, .settings:
            return todayRows()
        }
    }

    // MARK: - Sidebar List

    @ViewBuilder
    private var sidebarList: some View {
        #if os(macOS)
        // On macOS, use manual selection to avoid system highlight overlay
        List {
            // Main sections
            Section {
                sidebarButton(item: .today, label: "Today", icon: "newspaper")
                sidebarButton(item: .feeds, label: "Manage Feeds", icon: "list.bullet")
            }

            // Feeds grouped by category
            ForEach(feedsByCategory, id: \.category) { categoryGroup in
                Section(header: Text(categoryGroup.category.capitalized)) {
                    ForEach(categoryGroup.feeds, id: \.id) { feed in
                        sidebarButton(item: .feed(feed.id), label: feed.title, icon: "doc.text")
                    }
                }
            }

            // AI and Settings
            Section {
                sidebarButton(item: .aiChat, label: "AI Summary", icon: "sparkles")
                sidebarButton(item: .settings, label: "Settings", icon: "gear")
            }
        }
        #else
        List(selection: $selectedSidebarItem) {
            // Main sections
            Section {
                NavigationLink(value: SidebarItem.today) {
                    Label("Today", systemImage: "newspaper")
                }
                NavigationLink(value: SidebarItem.feeds) {
                    Label("Manage Feeds", systemImage: "list.bullet")
                }
            }

            // Feeds grouped by category
            ForEach(feedsByCategory, id: \.category) { categoryGroup in
                Section(header: Text(categoryGroup.category.capitalized)) {
                    ForEach(categoryGroup.feeds, id: \.id) { feed in
                        NavigationLink(value: SidebarItem.feed(feed.id)) {
                            Label(feed.title, systemImage: "doc.text")
                        }
                    }
                }
            }

            // AI and Settings
            Section {
                NavigationLink(value: SidebarItem.aiChat) {
                    Label("AI Summary", systemImage: "sparkles")
                }
                NavigationLink(value: SidebarItem.settings) {
                    Label("Settings", systemImage: "gear")
                }
            }
        }
        #endif
    }

    #if os(macOS)
    // Helper to create sidebar button with custom selection background
    @ViewBuilder
    private func sidebarButton(item: SidebarItem, label: String, icon: String) -> some View {
        Button {
            selectedSidebarItem = item
        } label: {
            Label(label, systemImage: icon)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(sidebarRowBackground(for: item))
    }

    // Custom sidebar row background that respects the app's accent color
    @ViewBuilder
    private func sidebarRowBackground(for item: SidebarItem) -> some View {
        if selectedSidebarItem == item {
            RoundedRectangle(cornerRadius: 4)
                .fill(accentColor.color.opacity(0.15))
        } else {
            Color.clear
        }
    }
    #endif
}

// MARK: - Article Filter Options
enum ArticleFilter: String, CaseIterable {
    case all = "All"
    case unread = "Unread"
    case favorites = "Favorites"

    var systemImage: String {
        switch self {
        case .all: return "tray.full"
        case .unread: return "envelope.badge"
        case .favorites: return "star"
        }
    }
}

// MARK: - Article Sort Options
enum ArticleSort: String, CaseIterable {
    case newest = "Newest First"
    case oldest = "Oldest First"
    case title = "By Title"

    var systemImage: String {
        switch self {
        case .newest: return "arrow.down"
        case .oldest: return "arrow.up"
        case .title: return "textformat"
        }
    }
}

// MARK: - Article List Column (Middle Column)

/// Why a list column has no articles to show, which decides what it says.
enum ArticleListEmptyCase: Equatable {
    /// Nothing is subscribed.
    case noFeeds
    /// Feeds exist, the store is empty and a sync is running.
    case firstSync
    /// Feeds exist and no visible article does.
    case nothingFetched
    /// A list that simply has nothing in it, such as one feed's.
    case plain

    /// The case for a Today list with no visible article anywhere in the store.
    /// `storeHasArticles` is only evaluated when it decides the answer.
    static func resolve(
        hasFeeds: Bool,
        isSyncing: Bool,
        storeHasArticles: @autoclosure () -> Bool
    ) -> ArticleListEmptyCase {
        if !hasFeeds { return .noFeeds }
        if isSyncing && !storeHasArticles() { return .firstSync }
        return .nothingFetched
    }
}

/// What an empty article list says for each `ArticleListEmptyCase`.
///
/// `nothingFetchedHint` is the surface's own wording for how to refresh: pull down on
/// the compact list, a key command in the Mac sidebar.
struct ArticleListEmptyContent: View {
    let emptyCase: ArticleListEmptyCase
    let nothingFetchedHint: Text

    var body: some View {
        switch emptyCase {
        case .noFeeds:
            ContentUnavailableView(
                "No Articles Yet",
                systemImage: "doc.text",
                description: Text("Add some RSS feeds to get started")
            )
        case .firstSync:
            ContentUnavailableView(
                "Fetching Articles",
                systemImage: "arrow.triangle.2.circlepath",
                description: Text("Your feeds are syncing for the first time.")
            )
        case .nothingFetched:
            ContentUnavailableView(
                "No Articles Yet",
                systemImage: "doc.text",
                description: nothingFetchedHint
            )
        case .plain:
            ContentUnavailableView("No Articles Yet", systemImage: "doc.text")
        }
    }
}

/// Lets a list column show an article window and report the events its rows produce.
/// Only the Today column has one. A feed's own list has no window and no fallback.
struct ArticleListWindow {
    let state: ArticleWindowState
    let send: (ArticleWindowState.Event) -> Void
    let loadPrevious: () -> Void
}

struct ArticleListColumn: View {
    let articles: [Article]
    let title: String
    @Binding var selectedArticle: Article?
    var emptyCase: ArticleListEmptyCase = .plain
    var window: ArticleListWindow?
    @State private var searchText = ""
    /// The row that last reported itself as the top of the list. See TodayView.
    @State private var firstRowID: PersistentIdentifier?
    @State private var filter: ArticleFilter = .all
    @State private var sort: ArticleSort = .newest

    private var processedArticles: [Article] {
        Perf.measure(.articleListDerivation, "list column: \(articles.count) articles") {
            var result = articles
            result = applyFilter(to: result)
            result = applySearch(to: result)
            result = applySort(to: result)
            return result
        }
    }
    
    private func applyFilter(to articles: [Article]) -> [Article] {
        switch filter {
        case .all:
            return articles
        case .unread:
            return articles.filter { !$0.isRead }
        case .favorites:
            return articles.filter { $0.isFavorite }
        }
    }
    
    private func applySearch(to articles: [Article]) -> [Article] {
        guard !searchText.isEmpty else { return articles }
        
        return articles.filter { article in
            let titleMatches = article.title.localizedCaseInsensitiveContains(searchText)
            let descriptionMatches = article.articleDescription?.localizedCaseInsensitiveContains(searchText) ?? false
            let contentMatches = article.content?.localizedCaseInsensitiveContains(searchText) ?? false
            return titleMatches || descriptionMatches || contentMatches
        }
    }
    
    private func applySort(to articles: [Article]) -> [Article] {
        switch sort {
        case .newest:
            return articles.sorted { $0.publishedDate > $1.publishedDate }
        case .oldest:
            return articles.sorted { $0.publishedDate < $1.publishedDate }
        case .title:
            return articles.sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
        }
    }

    var body: some View {
        articleList
            .navigationTitle(title)
            .searchable(text: $searchText, prompt: "Search articles")
            .onAppear {
                logger.info("📋 ArticleListColumn appeared: \(title) with \(articles.count) articles")
            }
            .onChange(of: selectedArticle) { oldValue, newValue in
                logger.info("📋 ArticleListColumn selection changed: \(oldValue?.title ?? "nil") → \(newValue?.title ?? "nil")")
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    // Filter menu
                    Menu {
                        Picker("Filter", selection: $filter) {
                            ForEach(ArticleFilter.allCases, id: \.self) { filterOption in
                                Label(filterOption.rawValue, systemImage: filterOption.systemImage)
                                    .tag(filterOption)
                            }
                        }
                    } label: {
                        Label("Filter", systemImage: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }

                    // Sort menu
                    Menu {
                        Picker("Sort", selection: $sort) {
                            ForEach(ArticleSort.allCases, id: \.self) { sortOption in
                                Label(sortOption.rawValue, systemImage: sortOption.systemImage)
                                    .tag(sortOption)
                            }
                        }
                    } label: {
                        Label("Sort", systemImage: "arrow.up.arrow.down")
                    }
                }
            }
    }

    @ViewBuilder
    private var articleList: some View {
        if window?.state.mode == .resolving {
            // Nothing list-shaped until the first resolve has landed, so an empty state
            // cannot flash over a store that has articles.
            Color.clear
        } else if articles.isEmpty {
            // Judged on the articles handed in, before this column's filter and search:
            // those narrow a list that exists and are not a reason to explain an empty one.
            emptyState
        } else {
            populatedList(processedArticles)
                // A different window is a different list: start it at the top. Load
                // Previous keeps the anchor, so it keeps the position.
                .id(window?.state.fallbackBounds?.anchor)
                .overlay(alignment: .top) {
                    if let window, window.state.showsNewArticlesControl {
                        NewArticlesButton { window.send(.newArticlesTapped) }
                    }
                }
        }
    }

    @ViewBuilder
    private func populatedList(_ rows: [Article]) -> some View {
        #if os(macOS)
        // On macOS, don't use List selection binding to avoid system highlight overlay
        ScrollViewReader { proxy in
            List {
                ForEach(rows) { article in
                    SidebarArticleRow(article: article, isSelected: selectedArticle?.id == article.id)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            selectedArticle = article
                        }
                        .id(article.id)
                        .modifier(firstRowTracking(article, first: rows.first))
                }
                loadPreviousRow
            }
            .onChange(of: selectedArticle) { _, newValue in
                if let article = newValue {
                    withAnimation {
                        proxy.scrollTo(article.id, anchor: UnitPoint(x: 0, y: 0.15))
                    }
                }
            }
        }
        #else
        List(selection: $selectedArticle) {
            ForEach(rows) { article in
                SidebarArticleRow(article: article, isSelected: selectedArticle?.id == article.id)
                    .tag(article)
                    .modifier(firstRowTracking(article, first: rows.first))
            }
            loadPreviousRow
        }
        .refreshable {
            await BackgroundSyncManager.shared.syncAndWait()
        }
        #endif
    }

    private func firstRowTracking(_ article: Article, first: Article?) -> FirstRowTracking {
        FirstRowTracking(
            isFirst: article.persistentModelID == first?.persistentModelID,
            rowID: article.persistentModelID,
            firstRowID: $firstRowID,
            send: window?.send
        )
    }

    /// In "Latest from <date>", steps to the previous day that has visible articles.
    /// Hidden once there is none. The rolling Today window has no such step.
    @ViewBuilder
    private var loadPreviousRow: some View {
        if let window, window.state.fallbackBounds != nil, window.state.canLoadPrevious {
            Button {
                window.loadPrevious()
            } label: {
                Text("Load Previous Day")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Empty state

    @ViewBuilder
    private var emptyState: some View {
        #if os(macOS)
        emptyStateContent
        #else
        // Inside a scroll view so the empty state can be pulled to refresh.
        ScrollView {
            emptyStateContent
                .containerRelativeFrame([.horizontal, .vertical])
        }
        .refreshable {
            await BackgroundSyncManager.shared.syncAndWait()
        }
        #endif
    }

    private var emptyStateContent: some View {
        ArticleListEmptyContent(
            emptyCase: emptyCase, nothingFetchedHint: Text(Self.nothingFetchedHint)
        )
    }

    private static var nothingFetchedHint: String {
        #if os(macOS)
        String(localized: "Nothing has been fetched yet. Press ⌘R to refresh.")
        #else
        String(localized: "Nothing has been fetched yet. Pull down to refresh.")
        #endif
    }
}

// MARK: - Sidebar Article Row View
struct SidebarArticleRow: View {
    let article: Article
    var isSelected: Bool = false
    @Environment(\.modelContext) private var modelContext
    @AppStorage("accentColor") private var accentColor: AccentColorOption = .orange

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(article.title.decodeHTMLEntities())
                    .font(.headline)
                    .fontWeight(article.isRead ? .regular : .semibold)
                    .foregroundStyle(isSelected ? Color.white : (article.isRead ? .secondary : .primary))

                if let plainText = article.plainTextDescription ?? article.articleDescription?.htmlToPlainText {
                    Text(plainText)
                        .font(.subheadline)
                        .foregroundStyle(isSelected ? Color.white.opacity(0.9) : .secondary)
                        .lineLimit(2)
                }

                HStack {
                    Text(article.publishedDate, style: .relative)
                        .font(.caption)
                        .foregroundStyle(isSelected ? Color.white.opacity(0.8) : Color.primary.opacity(0.6))

                    if article.isRedditPost {
                        if let author = article.author {
                            Text("•")
                                .font(.caption)
                                .foregroundStyle(isSelected ? Color.white.opacity(0.8) : Color.primary.opacity(0.6))
                            Text(author)
                                .font(.caption)
                                .foregroundStyle(isSelected ? Color.white.opacity(0.8) : Color.primary.opacity(0.6))
                        }
                    } else if let feedTitle = article.feed?.title {
                        Text("•")
                            .font(.caption)
                            .foregroundStyle(isSelected ? Color.white.opacity(0.8) : Color.primary.opacity(0.6))
                        Text(feedTitle)
                            .font(.caption)
                            .foregroundStyle(isSelected ? Color.white.opacity(0.8) : Color.primary.opacity(0.6))
                    }

                    Spacer()

                    // Status indicators
                    if article.hasPodcastAudio {
                        Image(systemName: "waveform")
                            .font(.caption)
                            .foregroundStyle(isSelected ? Color.white : accentColor.color)
                    } else if article.hasMinimalContent && !article.isRedditPost {
                        Image(systemName: "arrow.up.forward.square")
                            .font(.caption)
                            .foregroundStyle(isSelected ? Color.white.opacity(0.8) : Color.primary.opacity(0.6))
                    }
                    if article.isFavorite {
                        Image(systemName: "star.fill")
                            .font(.caption)
                            .foregroundStyle(isSelected ? Color.white : .yellow)
                    }
                }
            }

            // Thumbnail image
            if let imageUrl = article.imageUrl {
                let secureUrl = imageUrl.hasPrefix("http://")
                    ? imageUrl.replacingOccurrences(of: "http://", with: "https://")
                    : imageUrl
                AsyncImage(url: URL(string: secureUrl)) { phase in
                    switch phase {
                    case .empty:
                        ProgressView()
                            .frame(width: 60, height: 60)
                    case .success(let image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 60, height: 60)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    case .failure:
                        Image(systemName: "photo")
                            .foregroundStyle(.gray)
                            .frame(width: 60, height: 60)
                            .background(Color.gray.opacity(0.1))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    @unknown default:
                        EmptyView()
                    }
                }
            }
        }
        .padding(.vertical, 4)
        #if os(macOS)
        .padding(.horizontal, 8)
        .background(
            isSelected
                ? RoundedRectangle(cornerRadius: 8)
                    .fill(accentColor.color)
                : nil
        )
        #endif
        .contextMenu {
            // Mark Read/Unread
            Button {
                article.isRead.toggle()
                try? modelContext.save()
            } label: {
                Label(
                    article.isRead ? "Mark as Unread" : "Mark as Read",
                    systemImage: article.isRead ? "envelope.badge" : "envelope.open"
                )
            }

            // Favorite/Unfavorite
            Button {
                article.isFavorite.toggle()
                try? modelContext.save()
            } label: {
                Label(
                    article.isFavorite ? "Remove from Favorites" : "Add to Favorites",
                    systemImage: article.isFavorite ? "star.slash" : "star"
                )
            }

            Divider()

            // Share
            if let url = article.articleURL {
                ShareLink(item: url) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }

            // Open in Safari
            if let url = article.articleURL {
                Link(destination: url) {
                    Label("Open in Safari", systemImage: "safari")
                }
            }
        }
    }
}

// MARK: - Article Detail Column (Right Column)
struct ArticleDetailColumn: View {
    let article: Article
    let articles: [Article]
    @Binding var selectedArticle: Article?
    @Environment(\.modelContext) private var modelContext
    @State private var isAtBottom = false

    // Previous and next. When the article is not in the list, both go to its first article
    // (see ArticleNavigation).
    private var previousArticle: Article? {
        ArticleNavigation.targetIndex(.previous, ids: articles.map(\.id), currentID: article.id)
            .map { articles[$0] }
    }

    private var nextArticle: Article? {
        ArticleNavigation.targetIndex(.next, ids: articles.map(\.id), currentID: article.id)
            .map { articles[$0] }
    }
    
    private func handleSpaceBarPress() {
        // For Reddit posts: space bar advances to next article
        // (Users can scroll comments with trackpad/mouse; space provides quick navigation)
        if article.isRedditPost {
            if let next = nextArticle {
                selectedArticle = next
                logger.info("⌨️ Space on Reddit: advanced to next article: \(next.title)")
            }
            return
        }
        
        // For regular articles with WebView scrolling
        if isAtBottom {
            // At bottom, advance to next article
            if let next = nextArticle {
                selectedArticle = next
                logger.info("⌨️ Space at bottom: advanced to next article: \(next.title)")
            }
        } else {
            // Not at bottom, scroll page down
            #if os(macOS)
            NotificationCenter.default.post(name: .scrollPageDown, object: nil)
            logger.info("⌨️ Space: scrolling page down")
            #endif
        }
    }

    var body: some View {
        Group {
            // Show RedditPostView directly for Reddit posts (full width for visual content)
            // Regular articles get constrained width for comfortable reading
            if article.isRedditPost {
                RedditPostView(
                    article: article,
                    previousArticleID: previousArticle?.persistentModelID,
                    nextArticleID: nextArticle?.persistentModelID,
                    onNavigateToPrevious: { _ in
                        if let prev = previousArticle {
                            selectedArticle = prev
                        }
                    },
                    onNavigateToNext: { _ in
                        if let next = nextArticle {
                            selectedArticle = next
                        }
                    }
                )
            } else {
                ArticleDetailSimple(
                    article: article,
                    previousArticleID: previousArticle?.persistentModelID,
                    nextArticleID: nextArticle?.persistentModelID,
                    onNavigateToPrevious: { _ in
                        if let prev = previousArticle {
                            selectedArticle = prev
                        }
                    },
                    onNavigateToNext: { _ in
                        if let next = nextArticle {
                            selectedArticle = next
                        }
                    }
                )
            }
        }
        .modifier(ArticleActionShortcutsModifier(article: article))
        #if os(macOS)
        // Space bar handler works for all article types
        .background {
            Button("") { handleSpaceBarPress() }
                .keyboardShortcut(.space, modifiers: [])
                .opacity(0)
        }
        // Scroll position tracking (only fires for WebView-based articles)
        .onReceive(NotificationCenter.default.publisher(for: .articleScrolledToBottom)) { notification in
            if let scrolledArticleID = notification.object as? PersistentIdentifier,
               scrolledArticleID == article.persistentModelID {
                isAtBottom = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .articleScrolledFromBottom)) { notification in
            if let scrolledArticleID = notification.object as? PersistentIdentifier,
               scrolledArticleID == article.persistentModelID {
                isAtBottom = false
            }
        }
        #endif
        .onAppear {
            logger.info("📖 ArticleDetailColumn appeared: \(article.title) (Reddit: \(article.isRedditPost))")
            // Mark as read when displayed
            if !article.isRead {
                article.isRead = true
                try? modelContext.save()
            }
        }
        .onChange(of: article.id) { _, _ in
            // Reset bottom state when article changes
            isAtBottom = false
        }
    }
}

// MARK: - Feed Detail View
struct FeedDetailView: View {
    let feed: Feed
    @State private var searchText = ""
    
    // Query articles filtered by feed at the database level for better performance
    @Query private var articles: [Article]
    
    init(feed: Feed) {
        self.feed = feed
        // Filter at the database level, and cap it: the feed predicate alone still
        // materialises a feed's entire history, which grows without bound.
        let feedId = feed.id
        var descriptor = FetchDescriptor<Article>(
            predicate: #Predicate<Article> { article in
                article.feed?.id == feedId
            },
            sortBy: [SortDescriptor(\Article.publishedDate, order: .reverse)]
        )
        descriptor.fetchLimit = ArticleQuery.defaultFetchLimit
        _articles = Query(descriptor)
    }
    
    private var filteredArticles: [Article] {
        guard !searchText.isEmpty else { return articles }
        return articles.filter { article in
            article.title.localizedCaseInsensitiveContains(searchText) ||
            (article.articleDescription?.localizedCaseInsensitiveContains(searchText) ?? false)
        }
    }
    
    var body: some View {
        List {
            ForEach(Array(filteredArticles.enumerated()), id: \.element.id) { index, article in
                NavigationLink {
                    // Provide navigation context for previous/next article navigation
                    let previousArticleID = index > 0 ? filteredArticles[index - 1].id : nil
                    let nextArticleID = index < filteredArticles.count - 1 ? filteredArticles[index + 1].id : nil
                    
                    ArticleDetailSimple(
                        article: article,
                        previousArticleID: previousArticleID,
                        nextArticleID: nextArticleID,
                        onNavigateToPrevious: { _ in
                            // Navigation handled by SwiftUI
                        },
                        onNavigateToNext: { _ in
                            // Navigation handled by SwiftUI
                        }
                    )
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(article.title)
                            .font(.headline)
                        if let description = article.articleDescription {
                            Text(description)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Text(article.publishedDate, style: .relative)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .navigationTitle(feed.title)
        .searchable(text: $searchText, prompt: "Search articles")
    }
}

// MARK: - Keyboard Shortcuts Modifier
#if os(macOS)
struct KeyboardShortcutsModifier: ViewModifier {
    @Binding var selectedSidebarItem: SidebarContentView.SidebarItem?
    let onNextArticle: () -> Void
    let onPreviousArticle: () -> Void
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openURL) private var openURL
    
    func body(content: Content) -> some View {
        content
            .background {
                // All keyboard shortcuts (hidden buttons that respond to key presses)
                Group {
                    // Sidebar navigation shortcuts
                    Button("") { selectedSidebarItem = .today }
                        .keyboardShortcut("1", modifiers: .command)
                    Button("") { selectedSidebarItem = .feeds }
                        .keyboardShortcut("2", modifiers: .command)
                    Button("") { selectedSidebarItem = .aiChat }
                        .keyboardShortcut("3", modifiers: .command)
                    Button("") { selectedSidebarItem = .settings }
                        .keyboardShortcut("4", modifiers: .command)
                    
                    // Article navigation shortcuts (J/K keys)
                    Button("") { onNextArticle() }
                        .keyboardShortcut("j", modifiers: [])
                    Button("") { onPreviousArticle() }
                        .keyboardShortcut("k", modifiers: [])
                }
                .opacity(0)
            }
            .onReceive(NotificationCenter.default.publisher(for: .navigateToNextArticle)) { _ in
                onNextArticle()
            }
            .onReceive(NotificationCenter.default.publisher(for: .navigateToPreviousArticle)) { _ in
                onPreviousArticle()
            }
    }
}

// MARK: - Article Action Shortcuts Modifier
struct ArticleActionShortcutsModifier: ViewModifier {
    let article: Article
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openURL) private var openURL
    
    func body(content: Content) -> some View {
        content
            .background {
                // Direct keyboard shortcuts for article actions
                Group {
                    Button("") { toggleFavorite() }
                        .keyboardShortcut("f", modifiers: .command)
                    Button("") { toggleRead() }
                        .keyboardShortcut("u", modifiers: .command)
                    Button("") { openInBrowser() }
                        .keyboardShortcut("o", modifiers: .command)
                    Button("") { shareArticle() }
                        .keyboardShortcut("s", modifiers: [.command, .shift])
                }
                .opacity(0)
            }
            .onReceive(NotificationCenter.default.publisher(for: .toggleArticleFavorite)) { _ in
                toggleFavorite()
            }
            .onReceive(NotificationCenter.default.publisher(for: .toggleArticleRead)) { _ in
                toggleRead()
            }
            .onReceive(NotificationCenter.default.publisher(for: .openArticleInBrowser)) { _ in
                openInBrowser()
            }
            .onReceive(NotificationCenter.default.publisher(for: .shareArticle)) { _ in
                shareArticle()
            }
    }
    
    private func toggleFavorite() {
        article.isFavorite.toggle()
        try? modelContext.save()
        logger.info("⌨️ Toggled favorite via keyboard: \(article.title) → \(article.isFavorite)")
    }
    
    private func toggleRead() {
        article.isRead.toggle()
        try? modelContext.save()
        logger.info("⌨️ Toggled read via keyboard: \(article.title) → \(article.isRead)")
    }
    
    private func openInBrowser() {
        guard let url = article.articleURL else { return }
        openURL(url)
        logger.info("⌨️ Opened in browser via keyboard: \(article.title)")
    }
    
    private func shareArticle() {
        guard let url = article.articleURL else { return }
        // Create a sharing service picker
        let sharingPicker = NSSharingServicePicker(items: [url])
        
        // Get the key window and present from its content view
        if let window = NSApp.keyWindow,
           let contentView = window.contentView {
            sharingPicker.show(relativeTo: .zero, of: contentView, preferredEdge: .minY)
            logger.info("⌨️ Shared article via keyboard: \(article.title)")
        }
    }
}
#else
struct KeyboardShortcutsModifier: ViewModifier {
    @Binding var selectedSidebarItem: SidebarContentView.SidebarItem?
    let onNextArticle: () -> Void
    let onPreviousArticle: () -> Void
    
    func body(content: Content) -> some View {
        content // No keyboard shortcuts on iOS
    }
}

struct ArticleActionShortcutsModifier: ViewModifier {
    let article: Article
    
    func body(content: Content) -> some View {
        content // No keyboard shortcuts on iOS
    }
}
#endif

#Preview {
    ContentView()
        .modelContainer(for: Feed.self, inMemory: true)
}

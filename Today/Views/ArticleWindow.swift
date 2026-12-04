//
//  ArticleWindow.swift
//  Today
//
//  Owns a bounded @Query so the fetched window can follow view state.
//
//  Why this exists: @Query builds its descriptor in `init`, so it cannot read @State from
//  the view that declares it. TodayView's window depends on `daysToLoad` and the selected
//  category, both of which are @State. Wrapping the query in a child view whose init takes
//  those values means SwiftUI re-initialises it — and therefore re-runs the fetch with a new
//  descriptor — whenever they change, while the parent keeps ownership of the state.
//
//  The alternative (fetching manually in a computed property) would lose @Query
//  reactivity, so newly synced articles would not appear until something else forced a
//  redraw.
//
//
//  The descriptors come from `ArticleWindowState`, which builds them from a stored
//  reference date and resolved bounds. Nothing here reads the clock, so the window moves
//  only when the state does and not because the parent's `body` happened to run again.
//
//  It also hosts the probe: a second, one-row query for "is there a visible article newer
//  than this list" (or, in the empty state, "is there a visible article at all"). It has to
//  be a live @Query for the same reason the list is, and it lives beside the list so both
//  are re-initialised together when the state changes.
//

import SwiftUI
import SwiftData
import Combine

struct ArticleWindow<Content: View>: View {
    @Query private var articles: [Article]
    @Query private var probe: [Article]
    private let selection: ArticleSelection
    private let altVisible: Bool
    private let onProbeChange: (Bool) -> Void
    private let content: ([Article]) -> Content

    /// - Parameters:
    ///   - state: decides the list's window and what, if anything, the probe looks for.
    ///   - daysToLoad: how far a Today window reaches back. Ignored in the fallback,
    ///     which widens by its own lower bound.
    ///   - onProbeChange: called with the probe's first result and again whenever it
    ///     starts or stops finding a row. Forward it to the state as `.probeChanged`.
    init(
        state: ArticleWindowState,
        daysToLoad: Int,
        selection: ArticleSelection,
        altVisible: Bool,
        onProbeChange: @escaping (Bool) -> Void,
        @ViewBuilder content: @escaping ([Article]) -> Content
    ) {
        self.init(
            list: state.listDescriptor(selection: selection, daysToLoad: daysToLoad),
            state: state,
            selection: selection,
            altVisible: altVisible,
            onProbeChange: onProbeChange,
            content: content
        )
    }

    /// For a surface that builds its own list fetch, as the sidebar does for its rolling
    /// window. `list` is `nil` when the state has no list to show. The probe still comes
    /// from the state.
    init(
        list: FetchDescriptor<Article>?,
        state: ArticleWindowState,
        selection: ArticleSelection,
        altVisible: Bool,
        onProbeChange: @escaping (Bool) -> Void,
        @ViewBuilder content: @escaping ([Article]) -> Content
    ) {
        _articles = Query(list ?? Self.emptyListDescriptor(at: state.referenceDate))
        _probe = Query(
            state.probeDescriptor(selection: selection, altVisible: altVisible)
                ?? Self.emptyProbeDescriptor(at: state.referenceDate)
        )
        self.selection = selection
        self.altVisible = altVisible
        self.onProbeChange = onProbeChange
        self.content = content
    }

    /// The probe carries visibility in its predicate. This repeats the check in Swift on
    /// the row it returned, for an Alt category stored in a casing the predicate does not
    /// spell out.
    private var probeFound: Bool {
        probe.contains {
            ArticleQuery.isVisible($0, selection: selection, altVisible: altVisible)
        }
    }

    var body: some View {
        content(articles)
            .onChange(of: probeFound, initial: true) { _, found in
                onProbeChange(found)
            }
    }

    // A @Query cannot be optional, so "no list" and "no probe" are queries over a date
    // range that cannot hold a row. Both stay bounded like every other Article fetch.

    private static func emptyListDescriptor(at date: Date) -> FetchDescriptor<Article> {
        ArticleQuery.boundedWindowDescriptor(
            from: date, through: date.addingTimeInterval(-1), selection: .all, limit: 1
        )
    }

    private static func emptyProbeDescriptor(at date: Date) -> FetchDescriptor<Article> {
        ArticleQuery.newerArticlesProbeDescriptor(
            after: date, selection: .all, altVisible: false, now: date
        )
    }
}

/// Reports the moments a window may move to its owner's `send`: first appearance, the
/// scene becoming active, the day changing, and a sync starting or ending. Each is an
/// event; the state decides whether it means a re-resolve.
struct ArticleWindowEvents: ViewModifier {
    let send: (ArticleWindowState.Event) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var syncManager = BackgroundSyncManager.shared

    func body(content: Content) -> some View {
        content
            .task {
                if syncManager.isSyncInProgress {
                    send(.syncStarted(now: .now))
                }
                // The first run resolves. Later runs (returning to the surface) are
                // treated like the scene becoming active.
                send(.sceneBecameActive(now: .now, calendar: .current))
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    send(.sceneBecameActive(now: .now, calendar: .current))
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
                    .receive(on: DispatchQueue.main)
            ) { _ in
                send(.dayChanged(now: .now))
            }
            .onChange(of: syncManager.isSyncInProgress) { _, isSyncing in
                send(isSyncing ? .syncStarted(now: .now) : .syncEnded(now: .now))
            }
    }
}

/// Shown over "Latest from <date>" once newer articles exist. The list is held still
/// while a sync runs, so this is how the reader moves to them.
struct NewArticlesButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("New articles", systemImage: "arrow.up")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .foregroundStyle(.white)
                .background(Color.accentColor, in: Capsule())
        }
        .buttonStyle(.plain)
        .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
        .padding(.top, 8)
    }
}

/// Reports whether the reader is at the top of a windowed list, which is one of the
/// conditions for "Latest from <date>" moving to newer articles by itself.
///
/// `firstRowID` is the row that last reported itself as the top, so a stale row leaving
/// the screen is not mistaken for the reader scrolling away from it. With no `send` the
/// list has no window and the row is left as it is.
struct FirstRowTracking: ViewModifier {
    let isFirst: Bool
    let rowID: PersistentIdentifier
    @Binding var firstRowID: PersistentIdentifier?
    let send: ((ArticleWindowState.Event) -> Void)?

    func body(content: Content) -> some View {
        if let send {
            content
                .onAppear {
                    guard isFirst else { return }
                    firstRowID = rowID
                    // Also collapses a fallback range extended by Load Previous.
                    send(.firstRowAppeared)
                }
                .onDisappear {
                    // Guarded by the ID: when one list replaces another, the old
                    // first row can go after the new one has arrived.
                    if rowID == firstRowID {
                        send(.firstRowDisappeared)
                    }
                }
        } else {
            content
        }
    }
}

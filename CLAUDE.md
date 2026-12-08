# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

"Today" is a SwiftUI iOS application that serves as an RSS reader with AI-powered content summarization. It uses SwiftData for persistent storage, Apple's NaturalLanguage framework for text analysis, and supports background fetch for automatic feed syncing.

## Build and Development Commands

### Building and Running
```bash
# Build the project
xcodebuild -project Today.xcodeproj -scheme Today -configuration Debug build

# Build for release
xcodebuild -project Today.xcodeproj -scheme Today -configuration Release build

# Clean build artifacts
xcodebuild -project Today.xcodeproj -scheme Today clean

# Run tests (pick a simulator that exists: xcrun simctl list devices available)
xcodebuild test -project Today.xcodeproj -scheme Today -destination 'platform=iOS Simulator,name=iPhone 17'

# macOS target — build this too, it shares most of the source
xcodebuild build -project Today.xcodeproj -scheme "Today MacOS" -destination 'platform=macOS'
```

### Opening in Xcode
```bash
open Today.xcodeproj
```

## Architecture

### Data Layer - SwiftData
Models are located in `Today/Models/`:
- **Feed.swift**: RSS feed subscriptions with title, URL, category, and relationship to articles. Uses `@Relationship(deleteRule: .cascade)` to auto-delete articles when feed is deleted.
- **Article.swift**: Individual RSS articles with metadata (title, link, description, published date, author, guid). Includes `isRead`, `isFavorite`, and `aiSummary` properties.
- **ModelContainer**: Initialized in `TodayApp.swift` with schema containing `Feed`, `Article` and `OPMLSubscription`. Configured for persistent storage.

### Service Layer
Services are located in `Today/Services/`:
- **RSSParser.swift**: XMLParser-based RSS feed parser. Handles RSS and Atom formats with multiple date format support. Returns parsed article data without direct database access.
- **FeedManager.swift**: `@MainActor` class managing feed subscriptions and syncing. Handles duplicate detection using article GUIDs. Owns ModelContext for database operations.
- **AIService.swift**: Uses Apple's NaturalLanguage framework for content analysis. Provides article summarization, keyword extraction, trend analysis, and conversational responses.
- **BackgroundSyncManager.swift**: Manages `BGAppRefreshTask` for background feed syncing. Registers background tasks on app launch and schedules periodic syncs (minimum 15 min intervals).

### View Layer
Views are located in `Today/Views/`:
- **TodayView.swift**: Main article list with category filtering and search. The list itself is `ArticleWindow` (`Views/ArticleWindow.swift`), which runs the bounded `@Query` built by `ArticleQuery`.
- **ArticleWindowState.swift**: Decides which window a list shows. A value type with one transition function (`handle(_:)`) and no view, store or clock dependency, pinned by `TodayTests/ArticleWindowStateTests.swift`. When the normal window has no visible article the list shows the most recent day that has one, titled "Latest from <date>", instead of an empty screen. That list holds still while a sync runs and offers a "New articles" control; it moves to the newer content on a tap, or by itself when a sync ends with the reader at the top and nothing opened. Used by the compact Today list and by the sidebar's Today column (`SidebarContentView` in `ContentView.swift`). The window itself is resolved by `ArticleQuery.resolveWindow`.
- **FeedListView.swift**: Feed management interface with add/remove/sync capabilities. Uses `@StateObject` for FeedManager lifecycle.
- **AIChatView.swift**: Chat-style interface for AI interactions. Maintains conversation history with `ChatMessage` structs.

### App Structure
- **TodayApp.swift**: Entry point that initializes BackgroundSyncManager and ModelContainer. Schedules background fetch on app launch.
- **ContentView.swift**: TabView-based navigation between Today, Feeds, and AI Summary tabs.

### Key Patterns
- **SwiftData Queries**: Views use `@Query` with predicates and sort descriptors for reactive data fetching
- **Async/Await**: All network operations use Swift concurrency
- **Concurrency**: see the Concurrency section below — the build settings here make this counter-intuitive
- **Relationships**: Feed-Article is one-to-many with cascade delete
- **Background Tasks**: Uses BGTaskScheduler with task identifier `com.today.feedsync`

## Concurrency — read this before touching background work

Two build settings make isolation behave in ways that have already caused one silent
regression:

```
SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor
SWIFT_APPROACHABLE_CONCURRENCY = YES
```

**Every unannotated declaration is main-actor isolated.** A plain `func`, a `static func` on
an enum, a `String` extension — all main actor unless marked otherwise. Removing `@MainActor`
from a class does *not* move its methods off the main thread; the setting puts it straight
back. This silently undid an earlier fix, and article insertion plus SwiftData saves ran on
the main thread for months afterwards.

**`nonisolated` is not enough for async work.** Under approachable concurrency a
`nonisolated async` function runs on the *caller's* executor. If the caller is main-actor, so
is the callee. Use **`@concurrent`** to force the global executor:

```swift
@concurrent nonisolated static func syncAllFeeds(container: ModelContainer) async { ... }
```

Pure helpers called from background code need plain `nonisolated` (see
`String.strippingHTML`, `Article.computeIsMinimalContent`).

**Verify, don't assume.** `BackgroundFeedSync.syncAllFeeds`, `insertArticlesInChunks` and
`OPMLSubscriptionManager.fetchAndParse` open with `assert(!Thread.isMainThread)` in DEBUG for
exactly this reason — annotations that look right and do nothing are the failure mode here.

**An entry-point assert does not cover what the entry point calls.** Those asserts passed for
months while every feed parse ran on the main thread: the `@concurrent` entry really was
off-main, and the hop happened a few lines later, at the call into an unannotated (so
main-actor) parser. Put the guard *inside the work*:

- The four parsers (`RSSParser`, `JSONFeedParser`, `RedditJSONParser`, `OPMLParser`),
  `Texturizer`, `ConditionalHTTPClient`, `FeedURLNormalizer` and `BackgroundFeedSync` are
  `nonisolated`, as are the value types they pass around.
- `SyncIsolation` (in `Today/Services/BackgroundSyncActor.swift`) is a task-local marker,
  `isSyncPipeline`, set for the duration of `syncAllFeeds` and `fetchAndParse`. Each parse
  entry and `Texturizer.texturize` starts with `SyncIsolation.assertOffMainDuringSync(_:)`,
  which traps in DEBUG only when the marker is set *and* the thread is main. The same code
  called from a view outside a sync is unaffected.
- If you add work that a sync calls, mark it `nonisolated` and give it the same guard, in
  the callee. `TodayTests/SyncIsolationTests.swift` blocks the main thread and requires each
  stage to finish regardless; add a case there.
- The `sync-feed-parse` signpost ends with `main=true|false`, read inside the parser.
- The compiler names every such hop. A **clean** build must print nothing for:

```bash
xcodebuild clean build -project Today.xcodeproj -scheme Today \
  -destination 'platform=iOS Simulator,name=iPhone 17' 2>&1 \
  | grep -E '(BackgroundSyncActor|OPMLSubscriptionManager|RSSParser|JSONFeedParser|RedditJSONParser|OPMLParser|Texturizer|ConditionalHTTPClient|PerformanceSignposts|DatabaseMigration|FeedURLNormalizer)\.swift.*actor-isolated'
```

  Incremental builds do not repeat warnings, so the `clean` is required.

`Perf` and `PerfPhase` are `nonisolated` too, so wrapping background work in a signpost does
not itself pull that work onto the main actor.

**Saves are batched during insertion.** Every save refreshes each `@Query` on the main
context. `insertArticlesInChunks` flushes every `articleFeedsPerSave` (5) article-bearing
feeds; feeds with nothing new and feed health go out with the final flush, which also runs
on cancellation. It returns an `InsertionSummary` whose `saveCount` is pinned in
`TodayTests/SyncOutcomeTests.swift`.

---

## SwiftData constraints worth knowing

**`#Predicate` is more limited than it looks.** Pinned in
`TodayTests/PredicateCapabilityProbeTests.swift`:

- `lowercased()` is a **compile error** inside `#Predicate`
- `contains()` over a captured array combined with `flatMap`/`??` compiles but fails at fetch
  time with "unimplemented SQL generation ... (bad LHS)", and raises an ObjC exception that
  `XCTAssertThrowsError` cannot catch
- **SQL NULL semantics differ from Swift optionals.** `feed?.category != "Alt"` drops rows
  where `feed` is nil, because `NULL != 'Alt'` is NULL, not true. Swift's optional chaining
  returns true. Admit nil explicitly:
  `feed == nil || (feed?.category != "Alt" && ...)`

**Every `Article` query must be bounded** — predicate *and* `fetchLimit`. Build descriptors
with `ArticleQuery` rather than by hand, so filter semantics stay identical across the iOS
list, the sidebar and the feed views. Add `relationshipKeyPathsForPrefetching: [\.feed]`
whenever the results touch `article.feed`.

**Lists fetch a page, not a window.** `TodayView` and the sidebar's Today column use
`ArticleQuery.listDescriptor`: selection, Alt, hide-read, favourites, search and sort are
all in the predicate, and `fetchLimit` is `ArticleQuery.pageSize` × pages, growing when the
last row appears. Counts, category chips and "does the window hold anything" come from
`ArticleQuery.listStats`, which runs count queries on a background context from a `.task`
keyed on `ModelContext.didSave`. Do not reintroduce work over the whole window in `body`:
each save during a sync refreshes the query and re-runs `body`, and that pattern was a 2.3 s
main-thread stall at launch. `derive` / `applyInMemoryFilters` remain as the reference
semantics; `TodayTests/ArticleQueryPagingTests.swift` holds the paged fetch to them.

Two known exceptions remain: `TodayView.markAllAsRead()` and
`TodayApp.markAllArticlesAsRead()` fetch every unread article with no limit, on the main
context (about 700 ms for 7,291 unread on a simulator; see `docs/performance-baseline.md`).
Do not copy them.

**`#Index` only applies to newly created stores.** SwiftData's lightweight migration does not
add indexes to an existing store, so upgrading users run unindexed until a `VersionedSchema`
migration exists. Verify schema changes against a *pre-existing* store, not just a fresh one.

**Prefer fetch-by-identifier to `context.model(for:)`** when the object may have been deleted
— the latter can return an unrealised stub that an `as?` cast silently skips.

---

## Feed URLs

`addFeed` stores a canonical form: `http://` upgraded to `https://` (except the domains in
`FeedURLNormalizer.httpOnlyDomains`), and Reddit URLs rewritten to `.rss` (Reddit refuses
unauthenticated `.json`).

**Anything comparing a feed URL against a stored feed must canonicalise both sides through
`FeedURLNormalizer`.** This logic previously lived only inside `addFeed`, so OPML sync
compared URLs as listed and never matched — feeds were deactivated on every sync and stopped
updating with no visible symptom.

---

## Measuring performance

`Perf` / `PerfPhase` wrap `OSSignposter` for launch, sync and list-derivation phases. Left in
release builds on purpose — intervals cost nothing when nothing is recording. Prefer them to
`print`.

DEBUG launch arguments (see `TodayApp.init`):

| Flag | Effect |
|---|---|
| `-SeedLargeStore` | Generate a large store; `-SeedFeedCount`, `-SeedArticlesPerFeed` |
| `-ForceSyncOnLaunch` | Launch pass fetches every feed (`SyncPolicy.userInitiated`) instead of only due ones |
| `-SyncMode <name>` | Run the launch pass as `automatic`, `background-refresh` or `user-initiated` |
| `-SyncDeadline <s>` | Override the launch pass's deadline, e.g. to watch budgeted passes walk a large store |
| `-ResetArticlesOnLaunch` | Delete all articles and reset sync state |
| `-SimulateStaleDays N` | Reproduce "N days away": delete articles published in the last N days and clear every feed's cache headers and the sync date, off-main, before the launch sync. **Destructive — iOS Simulator only; never pass it to the macOS app, which would run it against the real store.** |

```bash
xcrun simctl spawn <device> log stream --style compact --level debug \
  --predicate 'subsystem BEGINSWITH "com.today"'
```

`--level debug` is required — `Perf` logs at info level, which the default stream drops.

**UserDefaults cannot be changed from outside the app.** The live CFPreferences value shadows
the on-disk plist, so `defaults write` from the host is silently ignored. That is why
`-ForceSyncOnLaunch` exists rather than backdating the key externally.

**Sync is per feed, not global.** `SyncPlanner` picks feeds whose `lastSyncAttempt` is older
than the policy's freshness interval (30 min for automatic passes), oldest first.
`lastGlobalSyncDate` / `FeedManager.needsSync()` no longer gate launch.

Failing feeds back off (`SyncPlanner.backoff`: 15 min, doubling, capped at a day). Automatic
and background passes apply it from the first failure; pull to refresh only from
`SyncPolicy.userBackoffThreshold` (3) failures, so a blip is retried on the next pull but a
dead feed is not fetched on every one. "Retry Now" (`SyncPolicy.retry`) always fetches. At
`Feed.notRespondingThreshold` (5) the feed moves to the Feeds list's Not Responding group.

Reddit's `.json` endpoints refuse unauthenticated requests; feeds are stored and fetched as
`.rss`. `syncAllFeeds` repoints any stored `.json` Reddit feed before planning, and
`HostThrottle` spaces Reddit requests two seconds apart with one in flight at a time.

Baselines and method: `docs/performance-baseline.md`.

---

## Key Dependencies
- SwiftUI: UI framework
- SwiftData: Persistence and data modeling (successor to Core Data)

## Development Notes

### Adding New Models
When adding new SwiftData models:
1. Create the model class with `@Model` macro
2. Add it to the `Schema([...])` array in `TodayApp.swift` (`sharedModelContainer`)
3. The ModelContainer will handle migrations automatically for simple schema changes

### Working with RSS Feeds
- RSS parsing is handled by `RSSParser` using XMLParser delegate pattern
- Duplicate articles are prevented using GUID matching in `FeedManager`
- Feed sync is idempotent - safe to call multiple times

### AI Summarization
- Uses Apple's NaturalLanguage framework (NLTagger) for keyword extraction
- Analyzes trends by grouping articles by feed and category
- Pattern matching for conversational queries in `generateResponse()`
- To integrate more advanced AI: Consider Core ML models or MLX Swift

### Background Fetch
- Requires "Background Modes" capability with "Background fetch" enabled
- Must add `com.today.feedsync` to "Permitted background task scheduler identifiers" in Info.plist
- iOS controls when background tasks actually run (for battery optimization)
- Test with Debug > Simulate Background Fetch in Xcode
- Background refresh is not the only trigger. `BackgroundSyncManager.syncIfStale()` is the
  one entry for launch and for every later scene activation (`TodayApp` observes
  `scenePhase`): it runs an `.automatic` pass (the launch uses `launchSyncPolicy()`, which
  honours the DEBUG flags), joins a sync already pending rather than starting a second, and
  delays the first activation by 1.5 s so the first frame is not competing with it. An
  automatic pass with nothing due issues no requests. macOS keeps its hourly timer alongside.
- `BGAppRefreshTask` passes use `SyncPolicy.backgroundRefresh`: a 20 s deadline, short
  timeouts, and a 15-minute reschedule when due feeds were left over.
- Pull-to-refresh awaits `BackgroundSyncManager.syncAndWait()`, which returns when the sync
  it started or joined has finished. Do not poll `isSyncInProgress`: the spawned task may not
  have claimed the flag yet, which is how the refresh indicator used to vanish early. A pull
  during a pass that does not cover it (an automatic one) queues a full pass after it and
  waits for that too.

### Working with SwiftData
- Access model context via `@Environment(\.modelContext)`
- Query data using `@Query` with predicates: `@Query(sort: \Article.publishedDate, order: .reverse)`
- Insert: `modelContext.insert(newObject)`
- Delete: `modelContext.delete(object)` - cascade rules handle related objects
- No explicit save needed for @Query views - SwiftData autosaves
- For background work: Create separate ModelContext from shared ModelContainer

### Tests

`TodayTests` is a **synchronized folder group**, so a new `.swift` file in `TodayTests/` joins
the target automatically — no project edit. It was not always so: two test files sat on disk
for months without ever being target members, and one of them had never passed.

`MockURLProtocol` (in `ConditionalHTTPClientTests.swift`) is shared by several suites and
supports per-URL delays. Two traps recorded there: `Thread.sleep` inside
`URLProtocol.startLoading` serialises every request, and an unsynchronised read of its
in-flight counter reports 0 while requests plainly overlap.

`ConditionalHTTPClient.conditionalFetch`, `BackgroundFeedSync.syncAllFeeds` and
`parseAllFeedsInBackground` all take an injectable `URLSession`, so the whole sync pipeline is
testable without network.

### Common Tasks
- **Test RSS parsing**: Use `RSSFeedService.shared.fetchFeed(url:)` in a test
- **Manually trigger sync**: `BackgroundSyncManager.shared.triggerManualSync()`, or `await BackgroundSyncManager.shared.syncAndWait()` when the caller needs to know it finished (the `FeedManager.syncAllFeeds()` path still exists but is legacy)
- **Simulate background fetch**: Debug menu > Simulate Background Fetch (app must be running)
- **Reset all data**: Delete app and reinstall, or clear in Settings > General > iPhone Storage

## Emergency Commands

### Fix Oversized Image Bug
When I say "fix image bug" or "fix session images", run this repair:

1. **Session selection** (first matching option):
   - Explicit path provided → use that file
   - Session ID provided → find matching .jsonl in ~/.claude/projects/*/
   - "list sessions" → show all sessions (ID, size, date, first prompt) and wait for selection
   - Custom directory provided → search there instead
   - Default → auto-detect by scanning recent .jsonl files for lines >5,242,880 bytes

2. Backup: copy to `.backup` extension

3. Identify oversized image lines (>5,242,880 bytes per line) using:
   - `grep -n '"type":"image"' <file>` for line numbers
   - Check line sizes with `sed -n '<N>p' <file> | wc -c`

4. Replace oversized lines with: `{"type":"summary","summary":"[Image removed - exceeded 5MB limit]","uuid":"REMOVED-<line-number>"}`

5. Report: file path, images removed, size reduction

6. Provide resume instructions:
   - Terminal: `claude --resume <session-id>`
   - VSCode: Reload window, then use session picker

Be idempotent. Skip lines with "REMOVED-" in uuid. Report if no oversized images found.

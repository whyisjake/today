# Performance baseline

Reference measurements for `docs/plans/2026-08-11-003-fix-startup-and-sync-performance-plan.md`.
Captured after U1 (signpost instrumentation), before any read-path or sync-path change.

Every later performance claim in that plan is measured against these numbers. Re-run the
harness below after each unit and compare.

## Environment

| | |
|---|---|
| Device | iPhone 17 simulator, iOS 18 |
| Build | Debug (`xcodebuild -scheme Today -configuration Debug`) |
| Store | 10,358 articles / 31 feeds, `default.store` 6.0 MB |
| Commit | `2fa036c` (U1 instrumentation) |

Simulator Debug numbers are not device numbers — they are useful as a *relative* reference,
which is what regression detection needs. Absolute targets should be re-measured on device.

## Launch

| Phase | Measured | Notes |
|---|---|---|
| `app-init` | 265–311 ms (4 runs: 266.9, 265.5, 311.3, 273.4) | Audio session setup + background task registration + `ModelContainer` creation |
| `default-feed-setup` | 92–266 ms | Early-return path — feeds already exist, so this is the cost of the main-actor feed-count fetch alone |
| `article-list-derivation` | 11.0 ms @ 10,358 articles | `TodayView.filteredArticles`, one render |

`article-list-derivation` is the number U3 and U4 must flatten. It should stay roughly
constant as the store grows; today it scales with total article count because the query is
unbounded and each article's `feed` relationship is faulted during filtering.

Only one derivation exceeded the 10 ms log threshold per launch, so the per-render figure is
a floor, not a total — `categories`, `unreadCount`, `favoritesCount`, `hasPodcastArticles`,
and `hasAltArticles` each make their own full pass and are not individually instrumented.

## Sync

Forced by backdating `com.today.lastGlobalSyncDate` (see harness below).

| Phase | Measured |
|---|---|
| `sync-total` | **4841 ms** |
| `sync-fetch-parse` | **4385 ms** |
| `sync-insert` | 438 ms |
| `sync-feed-fetch` (per feed) | 268 ms – **1650 ms** |
| Outcome | 9 fetched, 1 not modified (304), 21 failed |

**The head-of-line blocking U8 targets is visible here.** The slowest single feed took
1650 ms, but the whole fetch-parse phase took 4385 ms — 2.7× the slowest feed. With 31 feeds
processed in sequential `chunked(into: 5)` batches, the phase cost is the *sum of each
chunk's slowest feed* rather than the slowest feed overall. True bounded concurrency should
bring `sync-fetch-parse` close to the slowest-feed figure plus queueing.

Caveat that makes this an understatement: 21 of the 31 feeds are seeded
`https://example.invalid/...` URLs that fail fast. Real feeds are slower and more variable,
so the gap between the barrier design and bounded concurrency is wider in production than
2.7×.

`sync-insert` at 438 ms is a single terminal `save()`, which invalidates every unbounded
`@Query` at once — the mid-sync stall U9 spreads out.

## U3 result: article-list derivation

A/B on the **same** 40,000-article store (20 feeds × 2,000, dates spread over 90 days),
pre-U3 build vs post-U3 build installed over the same container so neither the data nor the
schema differs.

| | per render | renders logged during launch | main-thread total |
|---|---|---|---|
| Pre-U3 (`905246e`) | 28.6 – 33.9 ms | 11 | ≈ 330 ms |
| Post-U3 (`605413a`) | 11.4 ms | 1 | < 100 ms |

Only durations above the 10 ms threshold are logged, so the post-U3 figure is an upper
bound: one render logged at 11.4 ms (which includes cold materialisation of the window and
its prefetched feeds) and every later render fell below 10 ms.

The scaling claim (R8) holds against the original baseline too: derivation was 11.0 ms at
10,358 articles before U3 and is 11.4 ms at 40,000 articles after it. Roughly 4× the store
for no change in cost, because the cost now tracks the size of the *window* — one day of
articles — rather than the size of the store. Pre-U3 over the same range went 11.0 ms →
~30 ms, which is the linear growth the plan set out to remove.

The repeat-render count matters as much as the per-render figure: the pre-U3 view derived
six independent full-array passes and did so on every render, 11 times during launch alone.

## U4 result: sidebar (iPad / macOS)

iPad Pro 13-inch simulator, 10,000-article store (20 feeds × 500, dates spread over 90 days):

```
SidebarContentView appeared with 20 feeds, 900 articles in window
```

900 instead of 10,000 — the rolling 7-day window plus a 1-day descriptor margin over a
90-day spread, which is the expected ≈8/90 of the store. `article-list-derivation` no longer
logs for the sidebar at all, so it is under the 10 ms threshold.

The `@State` cache is gone along with its 10 ms `Task.sleep` layout-escape. That cache was
also a correctness bug: keyed on `allArticles.count`, so a sync that replaced articles
without changing the total served stale data indefinitely.

Runtime-verified on iPad (which is the same `SidebarContentView` code path as macOS). The
macOS app compiles but was not launched, to avoid touching a local development store.

## U5 result: no unbounded article query remains

All seven `@Query` declarations over `Article` now build from an explicit descriptor with
both a predicate and a `fetchLimit`:

| View | Bound |
|---|---|
| `TodayView` (via `ArticleWindow`) | date window + selection |
| `SidebarContentView` | rolling 7-day window + margin |
| `FeedDetailView` | feed predicate + limit |
| `FeedArticlesView` | feed predicate + limit |
| `FeedNewsletterView` (×2) | feed + read-state, limit 15 each |
| `AIChatView` | rolling 8-day window |

`AIChatView` needed care: two of its three consumers already applied a 7-day window, but
`generateResponse` passed every non-alt article to `AIService`, which uses only
`prefix(15)` for context yet injects `Total articles: N` / `Unread: N` into the prompt — and
the pattern-based fallback answered "how many articles do you have" from `articles.count`.
Those are library-wide facts, so bounding the fetch alone would have changed the
assistant's answers. They are now counted separately by `ArticleQuery.nonAltCounts` and
passed to `AIService` explicitly, which is both exact and free of a full fetch.

### Regression found and fixed during U5

Bounding `TodayView` in U3 turned the plain-text backfill from a filter over an
already-materialised array into its own predicate fetch — an unindexed table scan on the
main actor **on every appearance of the view**, measured at **512.7 ms** on the
40,000-article store even with nothing to backfill.

Now guarded by a `UserDefaults` completion flag and batched at 500 rows, so it works through
a large store across launches and then stops scanning entirely. Two consecutive launches on
the 40,000-article store show no backfill interval at all, with derivation steady at
10.4–11.3 ms.

## U6 result: derived fields computed once, not per row

`hasMinimalContent` cost up to three `htmlToPlainText` passes — five regular expressions and
a dozen string replacements each — and was read per visible row while scrolling. It is now
computed at insert and stored in `isMinimalContentCached`, with the computation kept as a
fallback for articles that predate the field.

The backfill for those older articles moved out of `TodayView.task` (main actor, re-running
on every appearance) into `DatabaseMigration.backfillDerivedArticleFields`, which runs once
off the main actor from `TodayApp`.

### The backfill was O(n²) on the first attempt

The obvious implementation — batch on "field IS NULL" — re-scans the already-filled rows
every batch, on an unindexed column. Measured on the 40,000-article store at roughly
**240 rows/second**, i.e. minutes of background work, with a `@Query` invalidation after each
batch that showed up as repeated `article-list-derivation` at 10–36 ms while the user reads.

Replaced with keyset pagination over the indexed `publishedDate`, so each batch is an index
seek and the whole backfill is one ordered pass. The test suite went from **19.7s to 3.0s**
purely from this change, since the 1,100-row backfill test was doing the same quadratic work.

Not re-measured on device: the completion flag cannot be reliably cleared from outside the
app, because the live CFPreferences value shadows the on-disk plist — the same gotcha
documented above for `lastGlobalSyncDate`. Correctness and termination are covered by tests
(1,100 rows across batch boundaries, values checked against the computation).

One accepted imprecision: the cursor advances by `publishedDate`, so articles sharing a
batch boundary timestamp can be skipped. Harmless — a skipped article keeps computing on
demand via the accessor's fallback.

## Confirmed: sync was running on the main thread

> **Correction (2026-12-04).** Every probe in this section sat at a function's *entry*. They
> show where `syncAllFeeds`, `parseAllFeedsInBackground` and `insertArticlesInChunks` begin,
> and nothing about what those functions call. After the `@concurrent` change below the
> entries were off-main, but each parser call inside them still hopped to the main actor,
> because `RSSParser`, `JSONFeedParser`, `RedditJSONParser` and `ConditionalHTTPClient` were
> unannotated. Feed parsing therefore stayed on the main thread until `9de6c7e`, and request
> building until `f1c33a6`. "Individual feed fetch tasks: no" below was true of the task
> closure only. See "Catch-up sync on a stale store" for the measurement that found this and
> the one that confirms the fix.

Measured with `Thread.isMainThread` probes during a forced sync, before any change:

| Phase | On main thread? |
|---|---|
| `syncAllFeeds` | **yes** |
| `parseAllFeedsInBackground` | **yes** |
| `insertArticlesInChunks` | **yes** |
| `context.save()` | **yes** |
| individual feed fetch tasks | no |

Only the `withTaskGroup` fetch closures escaped, because `@Sendable` task-group closures do
not inherit actor isolation. Everything else — including article insertion and the SwiftData
save, measured at **438 ms** in the baseline — was main-thread work.

The 2026-05-31 plan removed `@MainActor` from `BackgroundSyncManager` specifically to prevent
this. That change was silently undone by `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, which
re-imposes main-actor isolation on every unannotated declaration, including
`enum BackgroundFeedSync`.

### `nonisolated` alone was not the fix

Marking the pipeline `nonisolated` changed nothing — still `main=true`. The project also sets
`SWIFT_APPROACHABLE_CONCURRENCY = YES`, under which a `nonisolated async` function runs on
**the caller's** executor (`nonisolated(nonsending)` semantics). Since the caller was
main-actor, so was the callee.

`@concurrent` is the annotation that forces the global executor. With it, all three phases
report `main=false` at their entry points (and only there; see the correction above).

Both settings are now recorded in `assert(!Thread.isMainThread, …)` guards at the top of
`syncAllFeeds` and `insertArticlesInChunks`, so dropping `@concurrent` trips a debug
assertion instead of quietly restoring a main-thread stall. An entry assert cannot see a
main-actor callee, so since `9de6c7e` the parsers and `Texturizer.texturize` carry their own
guard, `SyncIsolation.assertOffMainDuringSync`, keyed on a task-local marker that
`syncAllFeeds` and `OPMLSubscriptionManager.fetchAndParse` set.

### Side effect: the head-of-line problem became visible

With the pipeline off-main, a forced sync where five dead feeds hung showed:

```
sync-feed-fetch  14634 ms  ×5   (the 15s request timeout)
sync-feed-fetch    392–630 ms  ×3
sync-fetch-parse 16299 ms
```

Five feeds timing out inside one `chunked(into: 5)` wave stall the entire phase. This is
exactly what U8 removes, and it also confirms the U5 timeout works — 14.6 s against the
configured 15 s cap, rather than `URLSession`'s 60 s default.

## U7 result: OPML sync stages moved off the main actor

`syncSubscription` previously did everything on the main actor: HTTP fetch, XML parse, the
managed-feed query, the diff, and every mutation. It now splits into stages:

| Stage | Where it runs |
|---|---|
| HTTP fetch + XML parse | `@concurrent` entry, off main. The work inside it was not: `ConditionalHTTPClient.conditionalFetch` and `OPMLParser` were main-actor, so the request was built and the XML parsed on the main thread until `f1c33a6` and `9de6c7e` made them `nonisolated`. |
| Managed-feed snapshot | `@concurrent`, background `ModelContext` |
| Diff computation | pure function, no model access |
| Deactivations | `@concurrent`, background `ModelContext` |
| Cache headers, title | main actor (`mainContext`, trivial) |
| Adding a newly-discovered feed | **still main actor** |

The manager itself stays `@MainActor` because it owns `@Published` state and `mainContext`.

**What is deliberately not moved:** adding a new feed still goes through
`FeedManager.addFeed`, which owns URL normalisation, Reddit URL conversion, redirect handling
and the initial article fetch. Reproducing that off-main would mean restructuring
`FeedManager`, which the plan puts out of scope. The tradeoff is acceptable because that path
only runs when the remote OPML actually gained a feed, whereas the fetch and parse happen on
**every** sync cycle. (This sentence used to end "and are now fully off-main". That was
true of the function's entry only; it became true of the fetch and parse themselves with
`f1c33a6` and `9de6c7e`.)

`fetchAndParse` opens with `assert(!Thread.isMainThread)`, and
`testFetchAndParseRunsOffTheMainThread` calls it from XCTest's main thread — so if
`@concurrent` is ever weakened to plain `nonisolated`, the test traps. That assert guards
the entry. The parse inside is guarded separately: `OPMLParser.parse` calls
`SyncIsolation.assertOffMainDuringSync(.opmlParser)`, and
`testOPMLFetchAndParseDoesNotStallMain` in `TodayTests/SyncIsolationTests.swift` blocks the
main thread and requires the fetch and parse to finish anyway.

The diff is now a pure function with 15 characterization tests covering the behaviours that
had produced duplicate feeds: matching on `sourceURL` so a redirected feed is not re-added
every sync, `general` resolving to the subscription default, user-added feeds never being
claimed or deactivated, and the diff being empty once a subscription has settled.

## U8 result: head-of-line blocking removed

`parseAllFeedsInBackground` processed feeds in sequential `chunked(into: 5)` waves, so the
phase cost the *sum of each wave's slowest feed*. The two measurements that show it:

| Scenario | Phase | Slowest single feed |
|---|---|---|
| 31 feeds, mixed latency | 4385 ms | 1650 ms (2.7×) |
| 5 dead feeds in one wave | 16299 ms | 14634 ms |

Replaced with a task group that keeps a fixed number of requests in flight and starts a
replacement as each finishes. A hung feed now occupies one slot instead of blocking a wave.

Cancellation is honoured in three places: before issuing each request, between the HTTP
response and parsing (`Task.checkCancellation()` — parsing is the expensive half), and between
feeds during insertion. Cancelling stops *scheduling* but keeps draining what is already in
flight, so completed feeds are not discarded. `Array.chunked(into:)` had no other callers and
is gone.

### Two testing traps worth recording

The concurrency tests initially measured the mock, not the code:

1. **`Thread.sleep` inside `URLProtocol.startLoading` serialises every request** — that method
   is serviced on a shared queue. Five 0.6 s feeds took 3.8 s, which looks exactly like the
   bug being tested for. Fixed by delivering responses via `DispatchQueue.asyncAfter`, after
   which the same test drops to well under one wave and the suite went 9.4 s → 2.6 s.
2. **An unsynchronised read of the in-flight counter returned 0** while requests were plainly
   overlapping. The writes happen on URL-loading threads, so the read needs the same lock.

Both mattered: without fixing them, one test would have passed for the wrong reason and
another would have failed against working code.

## U9 result: honest sync outcomes, and insertion that scales

Measured on a real inserting sync — 14 default feeds, 191 articles, 9 fetched / 5 failed:

| Phase | Baseline (U1) | After U9 |
|---|---|---|
| `sync-insert` | 438 ms, **on main**, one save | **336 ms, off main, 14 per-feed saves** |
| `sync-fetch-parse` | 4385 ms (31 feeds) | 2052 ms (14 feeds) |
| `article-list-derivation` events during insert | — | **0 above the 10 ms threshold** |

Per-feed saves did not make insertion slower and produced no measurable `@Query` churn, which
settles the plan's open question about whether they would need batching. They would not.

> **Superseded (2026-12-04, `9d94e2c`).** Insertion no longer saves per feed. Article-bearing
> feeds are flushed every `articleFeedsPerSave` (5), and feeds with nothing new plus feed
> health go out with the final flush. The catch-up harness below went from 11 saves per sync
> to 2. The "no churn" reading above counted only derivations over the 10 ms log threshold;
> with `--signpost` the catch-up baseline saw 4 to 7 refreshes per sync.

### The outcome bug

The global sync timestamp was written whenever the sync function reached its end, including
when every feed failed. `needsSync()` gates on that timestamp with a two-hour window, so a
total failure — offline at launch, a DNS blip — made the app refuse to retry for two hours,
exactly when it most needed to. It now only records a successful sync when at least one feed
responded; a 304 counts, since the server confirmed freshness.

The fetch phase carries failures rather than dropping them, which is what makes "nothing
changed" distinguishable from "nothing worked". Failures are recorded per feed as
`lastSyncError` and `consecutiveSyncFailureCount`, cleared on the feed's next success. No UI
reads them yet; they exist so a persistently broken feed is diagnosable instead of merely
absent from every result set.

### Insertion no longer scales with feed history

Dedup previously faulted in the feed's entire `articles` relationship, and the audio backfill
then walked it again with a linear `first(where:)` inside the loop — O(existing × parsed),
growing with everything the feed had ever published. Both now use a single targeted query for
just the GUIDs the response could collide with, backed by the `guid` index from U2, and the
audio backfill is one pass over a dictionary.

`context.model(for:)` was also replaced with a fetch by identifier: the former can return an
unrealised stub for a deleted identifier, and the `as? Feed` cast would then skip the feed
silently. A miss is now logged as a mid-sync deletion.

## Note: this module is main-actor by default

`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` is set, so **every unannotated declaration is
main-actor isolated**. This is easy to miss and has two consequences:

- Pure helpers usable from background work need explicit `nonisolated`. `String.strippingHTML`
  and `htmlToPlainText` are now marked so, as is `Article.computeIsMinimalContent`.
- More importantly, `BackgroundFeedSync.syncAllFeeds` and `insertArticlesInChunks` carry no
  isolation annotations, so they are likely running **on the main actor** despite the earlier
  plan having removed `@MainActor` from `BackgroundSyncManager`. The `withTaskGroup` fetch
  closures do escape (U1 traces show `sync-feed-fetch` across several threads), but the
  insert phase would not. `sync-insert` measured 438 ms at baseline; if that is main-actor
  work it is a 438 ms main-thread block and probably the largest remaining sync win.
  **Unverified — check before U9.** (Since verified and fixed: see "Confirmed: sync was
  running on the main thread" above, and its correction for what that fix missed.)

## Known gap: indexes do not reach existing stores

`#Index` declarations (U2) are applied when a store is **created**, not when one is
migrated. Confirmed by inspecting `sqlite_master` on both:

| Store | Indexes on `ZARTICLE` / `ZFEED` |
|---|---|
| Fresh install | `ZARTICLE_ZFEED_INDEX`, `Z_Article_SwiftDataIndexOnBinarypublishedDate`, `…guid`, `…isReadpublishedDate`, `…isFavoritepublishedDate`, `Z_Feed_SwiftDataIndexOnBinaryisActive` |
| Migrated from pre-U2 schema | `ZARTICLE_ZFEED_INDEX` only |

The migrated store opens cleanly with no data loss (10,358 articles / 31 feeds before and
after), so this is not a correctness problem — upgrading users simply run the new bounded
predicates against an unindexed table.

That is still much cheaper than what they do today: the current code materialises every
`Article` and faults each one's `feed` relationship in Swift, whereas a bounded predicate
without an index is a SQLite table scan that materialises only the window. Indexes make it
better, not viable.

Closing the gap requires a `VersionedSchema` plus `SchemaMigrationPlan`. That is a real
migration on a shipping app, so it is a deliberate decision rather than a side effect of
this performance work.

## Catch-up sync on a stale store

Baseline for `docs/plans/2026-12-04-0813-fix-cold-boot-catchup-sync-plan.md`, captured in
U1 before any fix. Every number here is from the running app, not from a test.
The same capture repeated after the fixes is in "After the fixes (U10 re-measure)" at the
end of this section, with the final gate outcomes.

| | |
|---|---|
| Device | iPhone 17 simulator, iOS 27.2, on a Mac Studio (macOS 27.2.1, Xcode 27.2) |
| Build | Debug |
| Store | 9,651 articles / 34 feeds after the harness: the 14 default feeds, synced from the network, plus 20 seeded `example.invalid` feeds (`-SeedLargeStore`) for volume. Fresh store, so indexed. |
| Commit | `2353981` plus the U1 working tree |
| Runs | Three launches with `-SimulateStaleDays 5`. Run 2 was recorded with the Time Profiler template (`xctrace`), which carries the Hangs table. |

**What this is not.** No device was reachable and no copy of a real store exists on this
machine, so this is a simulator on desktop hardware against 14 real feeds. Treat every
duration as a floor: the same work is several times slower on a phone. The simulator also
cannot be jetsammed and does not issue memory warnings, so "no termination" below means
"none could have been observed", not "none would happen". Scrolling was not driven: there
is no UI automation in this project. U10 should repeat this on a device.

### Sync parsing runs on the main thread

Confirmed in the app. Every `sync-feed-parse` interval, in all three runs and for all 14
feeds that returned a body (42 intervals), reported `main=true`. The reading is taken inside the parser's
own entry point, not at the `@concurrent` call site.

The Time Profiler agrees and shows why: 1,057 of the 1,071 main-thread samples between the
first and last parse sit under

```
BackgroundFeedSync.fetchOne → fetchAndParseFeed → fetchWithFallback
  → RSSParser.parse(data:) → -[NSXMLParser parseData:] → RSSParser.parser(_:didEndElement:…)
```

The pipeline is `@concurrent`, but `RSSParser`, `JSONFeedParser` and `RedditJSONParser` are
unannotated and therefore main-actor isolated, so each parser call hops to the main actor.
The existing `assert(!Thread.isMainThread)` at the top of `syncAllFeeds` could not see
this: the entry point really is off-main. The compiler does name every one of these hops.
A clean build lists them as `main actor-isolated … cannot be called from outside of the
actor` warnings in `BackgroundSyncActor.swift`.

Because the parses queue for one actor, they also run one at a time. Five requests are in
flight, but only one body is ever being parsed.

| Per feed, run 1 | `sync-feed-parse` |
|---|---|
| daringfireball.net | 403 ms |
| feeds.arstechnica.com | 388 ms (includes queueing behind three other parses) |
| reddit r/astrophotography | 255 ms (queueing; the body was not valid JSON) |
| rss.nytimes.com | 255 ms (queueing) |
| ma.tt | 216 ms |
| jakespurlock.com | 170 ms |
| theverge.com | 60 ms |
| news.ycombinator.com | 29 ms |
| techcrunch.com | 24 ms |
| feeds.npr.org | 18 ms |
| xkcd.com | 4 ms |
| reddit r/politics, r/TodayRSS, r/itookapicture | under 1 ms (rejected at once) |

An interval begins off-main and ends after the hop back, so it includes time spent waiting
for the main actor. Intervals that began together and ended in sequence are marked. The
longest parse that waited for nothing was daringfireball.net: 403 ms in run 1, 418 ms in
run 2.

| Phase | Run 1 | Run 2 | Run 3 |
|---|---|---|---|
| `stale-store-harness` (off-main, finished before `sync-total` began) | 1642 ms, 703 deleted | 881 ms, 143 deleted | 785 ms, 143 deleted |
| `sync-total` | 2092 ms | 2664 ms | 2037 ms |
| `sync-fetch-parse` | 1894 ms | 1886 ms | 1839 ms |
| `sync-insert` | 109 ms | 203 ms | 80 ms |
| Main-thread time inside the parsers | about 1100 ms (union of intervals) | 1057 ms (sampled) | not measured |
| Outcome | 10 fetched, 0 not modified, 24 failed | same | same |

Parse work is 56 to 58 % of `sync-fetch-parse`, all of it on the main thread. The 24
failures are the 20 seeded feeds plus the four Reddit feeds, which answered with a body the
JSON parser rejected. Zero 304s confirms the harness cleared the cache headers.

Where the parse time goes (run 2, of 1,057 samples): `Texturizer.texturize` 874 (83 %), of
which `-[NSRegularExpression initWithPattern:options:error:]` 650. The patterns are compiled
again for every string. `RSSParser.parseDate` is 125, including 46 creating an
`ISO8601DateFormatter`.

### Main-thread hangs

From the Hangs table of run 2. Trace time, process start at 0.79 s.

| Start | Duration | Type | Main-thread stack |
|---|---|---|---|
| 4.56 s | 749 ms | Hang | `CA::Transaction::commit → CA::Layer::prepare_commit → CA::Render::prepare_image → copy_image → create_image_by_rendering → CGContextDrawImage → vImageConvert_AnyToAny`. Launch render of the list. **Excluded** from the figures below: it overlaps the `stale-store-harness` interval, and the rows it draws are the ones the harness is deleting. |
| 6.96 s | 423 ms | Microhang | `RSSParser.parse(data:)` for daringfireball.net, as above. |
| 8.20 s | 637 ms | Hang | The same `CA::Render::prepare_image` stack as the first. First render of the caught-up list, starting as `sync-insert` ends. |

- **Longest hang during catch-up: 637 ms**, in Core Animation preparing row images on the
  main thread at commit. It is not parsing and not SwiftData, and moving the parsers will
  not remove it. 313 of 359 main-thread samples in that window are under `prepare_image`.
- **Longest hang attributable to sync: 423 ms**, one feed's parse. Parsing held the main
  thread for 1,057 ms out of a 1.7 s span, in separate jobs, so input was serviced between
  feeds but not during one.

### List refreshes against saves

A sync of 10 article-bearing feeds makes 11 saves: one per feed and one for feed health.
`ATRANSACTION` in the store grew by 14 in run 1, the other 3 being the harness.

| | Run 1 | Run 2 | Run 3 |
|---|---|---|---|
| `article-list-derivation` from `sync-insert` begin to 1 s after `sync-total` end | 5 | 7 | 4 |
| Saves | 11 | 11 | 11 |

Saves already coalesce: the insert phase lasts 80 to 200 ms, so several land inside one
refresh. The list went 20 → 92 → 110 rows in run 1 and 0 → 20 → 71 → 92 → 110 in run 2. No
derivation reached the 10 ms log threshold. Between the harness finishing and the first
insert the list read `today: 0 in window`: the empty screen the plan's cold-boot phase is
about.

### Memory

`phys_footprint`, sampled with `footprint -p` every 0.15 to 0.5 s.

| | Run 1 | Run 3 |
|---|---|---|
| Fetch phase (`sync-fetch-parse`) | 43 to 52 MB | 37 to 51 MB |
| Peak, first render of the caught-up list (110 rows, no scrolling) | **751 MB** | **732 MB** |
| Settled afterwards | 297 MB | 295 MB |
| Peak at launch, rendering the list before the harness emptied it | 70 MB | 668 MB |

The fetch phase is flat. The spike arrives 1 to 1.5 s after the sync finishes, lasts under
a second, and coincides with the `CA::Render::prepare_image` hang above. A sample taken at
401 MB on the way up was 176 MB Image IO and 172 MB Malloc Large. The settled 297 MB was
177 MB CoreAnimation and 67 MB Image IO. The list is holding full-size decoded images for
about 110 rows, and Core Animation makes a converted copy of each on the main thread.

Footprint while scrolling the caught-up list: **not observed.** Scrolling was not driven.

### Mark All as Read

Not driven through the UI. Timed instead as the same statements `TodayView.markAllAsRead`
runs (unbounded fetch of `!isRead`, set each, save) on the `mainContext` of a copy of the
caught-up store, from a throwaway test since removed.

| | |
|---|---|
| Unread articles | 7,291 of 9,651 |
| Fetch | 109 ms |
| Mutate | 10 ms |
| Save | 667 ms |
| **Total, on the main thread** | **786 ms** |

A floor: no `@Query` was observing that context, so the list refresh a real tap triggers is
not in the figure. Footprint during the operation was not measured.

### Resolver query shape on a pre-index store

The query the window resolver will run: `publishedDate <= now`, the Alt-hidden predicate in
its explicit-nil form, newest first, `fetchLimit` 1, `[\.feed]` prefetched. Timed through
SwiftData on two copies of the caught-up store, one with the five `SwiftDataIndexOn…`
indexes dropped to stand in for a store created before the `#Index` work. Opening that copy
did not recreate them.

| Store | First fetch | Next six |
|---|---|---|
| Indexed | 6.6 ms | 0.23 to 0.42 ms |
| Pre-index (9,651 articles) | 7.1 ms | 4.4 to 5.2 ms |

Under the 50 ms bar by a factor of ten, so the resolver may run on the main context. The
scan is linear in store size, so re-check if a store several times larger turns up.

### Termination

**Not observed.** The app was still running after each of the three runs and no crash
report was written. See the caveat at the top: the simulator enforces no memory limit.

### Gate outcomes

| Unit | Gate | Outcome |
|---|---|---|
| U4, per-item parse overhead | One feed's parse at 500 ms or more on device, or parse time a quarter or more of `sync-fetch-parse` | **Met**, on the second arm: 56 to 58 %. The first arm is unmeasured (no device); the worst feed is 403 to 418 ms on a simulator. |
| U11, residual main-thread hangs | U10 records a hang of 500 ms or more during sync, or a watchdog termination | **Decided at U10.** Recorded for it: the 637 ms `CA::Render::prepare_image` hang is outside the parsers and will still be there after U2 unless U12 removes it. |
| U12, thumbnail and fetch-phase memory | A jetsam termination or memory warning, or footprint rising with rows scrolled and never levelling off | **Not met in U1, and not testable here.** None of the three triggers can fire on a simulator with no scrolling driven. The evidence short of the gate is strong: a 732 to 751 MB transient and a 637 ms hang, both from row images, with no scrolling at all. Re-evaluate at U10 on a device. |
| U13, bounded Mark All as Read | Blocks the main thread for 500 ms or more on the caught-up store, or a termination tied to it | **Met.** 786 ms on the main thread for 7,291 unread, as a floor. |

### After the fixes (U10 re-measure)

Same protocol, repeated at `c799aa6` with U2, U3, U5, U6, U7, U8 and U9 landed. U4 had not
run.

| | |
|---|---|
| Device | A clone of the same iPhone 17 simulator, iOS 27.2, same Mac |
| Build | Debug, clean build. The isolation warning gate from the plan's Verification Contract printed nothing. |
| Store | The same store carried forward: 9,651 articles / 34 feeds after the harness (14 real, 20 seeded), indexed |
| Runs | Three launches with `-SimulateStaleDays 5`. Run 2 under `xctrace` Time Profiler. |

The limits stated at the top of this section all still apply: simulator on desktop
hardware, Debug, 14 real feeds, no jetsam and no memory warnings possible, no scrolling
driven. No device was available for this pass either. The feeds are live, so the bodies
parsed are not byte-identical to the baseline's.

#### Where parsing runs

All 42 `sync-feed-parse` intervals (14 per run) ended `main=false`. In the run 2 trace,
between `sync-total` begin and end, the main thread has 64 samples (about 64 ms) and
**none** is under a parser or `Texturizer`; 1,335 parser samples are on background threads.

| | Before (U1) | After (U10) |
|---|---|---|
| `sync-feed-parse` reporting `main=true` | 42 of 42 | **0 of 42** |
| Main-thread time inside the parsers, run 2 (sampled) | 1,057 ms | **0 ms** |
| Parses in flight at once | 1 (queued on the main actor) | up to 5 |
| `sync-fetch-parse` | 1894 / 1886 / 1839 ms | 1159 / 1280 / 1188 ms |
| `sync-insert` | 109 / 203 / 80 ms | 72 / 80 / 88 ms |
| `sync-total` | 2092 / 2664 / 2037 ms | 1238 / 1366 / 1281 ms |
| `stale-store-harness` | 1642 / 881 / 785 ms | 591 / 628 / 641 ms (147 / 142 / 142 deleted) |
| Outcome | 10 fetched, 0 not modified, 24 failed | same |

Per-feed parse wall time went **up**, because parses now overlap and share cores instead
of running one at a time: daringfireball.net 593 / 706 / 629 ms (was 403 to 418 ms), ma.tt
324 / 355 / 326 ms (was 216), jakespurlock.com 231 / 371 / 283 ms (was 170). These are
wall-clock figures for a Debug build under five-way contention, not CPU cost.

Parse is now what bounds the phase. In all three runs `sync-fetch-parse` ended on the same
millisecond as daringfireball.net's parse. The union of the parse intervals covers 874 of
1159 ms, 1110 of 1281 ms and 989 of 1188 ms: **75 to 87 %** of the phase, against 56 to
58 % before.

Where the parse time goes (run 2, 1,335 background samples): `Texturizer.texturize` 1,019
(76 %), of which `uregex_open` (compiling a pattern) 624. `RSSParser.parseDate` 217 (16 %).
The same shape as the baseline: the patterns are still compiled per string.

#### Main-thread hangs

The Hangs table of run 2 is **empty**: no hang and no microhang (250 ms or more) anywhere
in the 25 s capture. The same tool and export recorded three rows in the baseline.

As a cross-check from the Time Profiler samples, the longest unbroken stretches of
main-thread activity were:

| Trace time | Length | What |
|---|---|---|
| 4.02 to 4.24 s | 222 ms | `CA::Transaction::commit`, first render at launch, before the sync |
| 4.27 to 4.46 s | 193 ms | the same commit, with `NSManagedObjectContext` work as the harness's deletion merges in |
| 7.30 to 7.46 s | 163 ms | list refresh as the sync ends: SwiftData merge, `ArticleWindow`, commit |

| | Before (U1) | After (U10) |
|---|---|---|
| Longest hang during catch-up | 637 ms, `CA::Render::prepare_image` at commit | **none recorded**; longest busy stretch 163 ms |
| Longest hang attributable to sync | 423 ms, `RSSParser.parse(data:)` | **none recorded** |

The 637 ms `prepare_image` hang did not recur, and neither did the launch one. **This is
not claimed as a fix.** Nothing in this work touched image loading or row rendering, and
the cause of the difference was not established (see Memory). Treat it as "not reproduced
on this run", not "gone".

#### List refreshes against saves

| | Before (U1) | After (U10), all three runs |
|---|---|---|
| Saves per sync (`ATRANSACTION` rows written during `sync-insert`) | 11 | **2** |
| `article-list-derivation` from `sync-insert` begin to 1 s after `sync-total` end | 5 / 7 / 4 | **10 / 10 / 10** |
| Times the row set changed in that span | 2 to 4 (20 → 92 → 110; 0 → 20 → 71 → 92 → 110) | **1** (41 → 112) |

The harness itself writes 2 transactions per launch, not counted above.

Saves fell as intended. The derivation **count did not fall, it rose**, so the Verification
Contract's "fewer `article-list-derivation` intervals after U5" does not hold as written.
Six of the ten ran with the list held at the fallback's 41 rows, then the list moved once
to 112 and four more followed. None reached the 10 ms log threshold, and all ten together
fall within about 140 ms around the end of the sync. They are re-evaluations of the list body rather than
new row sets; which state changes drive them (sync flag, the newer-articles probe, the
window resolving) was not traced. Worth a look if list work is ever found to matter here.

#### The first list shown

With the newest article five days old, the list is titled **"Latest from Sunday"** with
rows beneath it, in the first screenshot that shows any content (run 3, about 0.5 s after
the harness finished) and in the next two, taken while the sync ran. The log agrees: 41
rows held through the fetch and insert phases, then one move to 112 rows on `sync-total`
end, with the reader at the top and nothing opened.

Two limits. Screenshots were about 0.6 s apart, so a "No Articles Yet" frame shorter than
that would not have been caught. And the harness deletes *after* launch, so the very first
frames show the pre-deletion Today list and the log has one `0 in window` derivation 18 ms
before the fallback's `41 in window`. A real stale launch has no such step.

The `article-list-derivation` message reads `today: N in window` whichever window is
showing. In the fallback, "today" is a label, not the mode.

#### Memory

`phys_footprint`, sampled with `footprint -p` roughly every 70 ms for 24 to 35 s.

| | Before (U1) | After (U10) |
|---|---|---|
| Fetch phase (`sync-fetch-parse`) | 37 to 52 MB | 40 to 80 MB (peaks 80 / 74 / 70 MB) |
| Peak after the sync, first render of the caught-up list | 751 / 732 MB | **74 / 73 / 67 MB** |
| Settled afterwards | 297 / 295 MB | 64 to 74 MB |

The fetch phase peaks higher because up to five bodies are parsed at once. It falls back to
46 MB when the phase ends.

The 730 to 750 MB transient and the 297 MB plateau **did not recur**. As with the hang, this
is not claimed as a fix: `AsyncImage` usage in the rows is unchanged across this work. The
list's content differs (live feeds, and 112 rows whose first screen was mostly
image-less Hacker News items), and the row set now changes once rather than three or four
times, but neither was shown to be the cause. The baseline's finding that rows hold
full-size decoded images stands until someone looks at it on a device with image-heavy
rows on screen.

Footprint while scrolling: **not observed**, again. Scrolling was not driven.

#### Mark All as Read

Unchanged code, re-timed the same way (the statements `TodayView.markAllAsRead` runs, on
the `mainContext` of a copy of the caught-up store, from a throwaway test since removed).
Eight measurements across four processes.

| | Before (U1) | After (U10) |
|---|---|---|
| Unread articles | 7,291 of 9,651 | 7,291 of 9,651 |
| Fetch | 109 ms | 122 to 138 ms |
| Mutate | 10 ms | 9 to 14 ms |
| Save | 667 ms | 545 to 639 ms |
| **Total, on the main thread** | **786 ms** | **676 to 771 ms** |

Still a floor, for the same reason: no `@Query` was observing that context.

#### Resolver on a pre-index store

`ArticleQuery.resolveWindow` as shipped (its predicate has a `publishedDate > .distantPast`
conjunct the U1-timed shape lacked), `.all`, Alt hidden, on the `mainContext` of two copies
of the caught-up store, one with the five `SwiftDataIndexOn…` indexes dropped. Seven calls
per container, four processes. The U1 shape was timed alongside.

| Store | `resolveWindow`, first call | Next six | U1 shape, warm |
|---|---|---|---|
| Indexed | 2.5 to 2.8 ms | 0.24 to 0.56 ms | 0.22 to 0.49 ms |
| Pre-index (9,651 articles) | **42 to 47 ms** | 4.4 to 6.8 ms | 4.3 to 6.2 ms |

The extra conjunct costs nothing measurable. The first call on the pre-index store is
another matter: 42 to 47 ms, close to the 50 ms bar, in every one of four runs. It is not
the resolver's shape. With the order swapped, the U1 shape took 45 to 49 ms as the
container's first sorted `Article` fetch and `resolveWindow` after it took 5 to 7.5 ms. So
it is a one-time cost of the first such fetch on an unindexed store, paid by whichever
query runs first, and the baseline's 7.1 ms "first fetch" was evidently not the container's
first. Under the bar, on a simulator, at 9,651 articles; the scan is linear in store size,
so a larger pre-index store on a phone should be expected to cross it.

#### Termination

**Not observed.** The app was alive at the end of runs 1 and 3 and exited with status 0
when the run 2 recording ended. No crash report was written during the runs. The
simulator caveat stands.

#### Success criteria

| Criterion | Result on this capture |
|---|---|
| No main-thread hang of 500 ms or more that Instruments attributes to sync | **Holds.** Hangs table empty; no parser sample on the main thread. |
| Not terminated, or the termination recorded with its cause | **Holds**, as far as a simulator can show. |
| Newest article five days old renders rows under `Latest from <date>` on the first list shown, with no "No Articles Yet" frame | **Holds** in the screenshots and the log, within the 0.6 s screenshot spacing noted above. |

#### Final gate outcomes

| Unit | Gate | Outcome |
|---|---|---|
| U4, per-item parse overhead | One feed's parse at 500 ms or more on device, or parse time a quarter or more of `sync-fetch-parse` | **Still met, and more clearly.** Parse intervals cover 75 to 87 % of the phase (was 56 to 58 %), and one feed's parse runs 593 to 706 ms on a simulator. What it buys has changed: parsing no longer blocks the main thread, so U4 is now about sync duration and CPU. The slowest parse sets the length of the fetch phase, and 624 of 1,019 `Texturizer` samples are regex compilation. Did not run. Handed to the user. |
| U11, residual main-thread hangs | U10 records a hang of 500 ms or more during sync, or a watchdog termination | **Not met.** No hang or microhang recorded; longest main-thread stretch during the sync 163 ms. The baseline's 637 ms image-preparation hang was not reproduced and not explained, so this is "not met on this capture", on a simulator. |
| U12, thumbnail and fetch-phase memory | A jetsam termination or memory warning, or footprint rising with rows scrolled and never levelling off | **Not met, and still not testable here.** Peak 67 to 80 MB against 732 to 751 MB before, with no change to image handling to account for it. None of the gate's three triggers can fire on a simulator with no scrolling. Needs a device run with image-heavy rows before it can be called either way. |
| U13, bounded Mark All as Read | Blocks the main thread for 500 ms or more on the caught-up store, or a termination tied to it | **Still met.** 676 to 771 ms on the main thread for 7,291 unread, as a floor. Did not run. Handed to the user. |

## Harness

Seed a store (idempotent — safe to leave the flag on for later runs):

```
xcrun simctl launch <device> jakespurlock.Today \
  -SeedLargeStore -SeedFeedCount 20 -SeedArticlesPerFeed 500
```

Capture signposts. `Perf` logs at `info` level, so `--level debug` is required — the default
`log stream` level silently drops them:

```
xcrun simctl spawn <device> log stream --style compact --level debug \
  --predicate 'subsystem BEGINSWITH "com.today"'
```

Force a sync. Prefer the `-ForceSyncOnLaunch` launch argument: `CLAUDE.md` records that a
host-side `defaults write` can be shadowed by the app's live CFPreferences value and
silently ignored. The older method, kept for reference: `needsSync()` gates on a 2-hour
window, so backdate the key. Note it must be
written through `defaults`, not PlistBuddy: the live value is cached in CFPreferences and may
not be flushed to `Library/Preferences/jakespurlock.Today.plist`, so the on-disk plist can
look empty while the app still reads a recent date.

```
xcrun simctl spawn <device> defaults write jakespurlock.Today \
  com.today.lastGlobalSyncDate -date "2020-01-01 00:00:00 +0000"
```

Reproduce "days away, then a full catch-up" (DEBUG builds). Deletes every article
published in the last N days, clears every feed's `httpEtag` and `httpLastModified`, and
removes the sync date, off the main thread and before the launch sync starts. Idempotent,
and it needs no host-side defaults edit. **It deletes articles. Use it on a simulator, or a
clone of one (`xcrun simctl clone`), and never on the macOS app, where it would run against
the real store:**

```
xcrun simctl launch <device> jakespurlock.Today -SimulateStaleDays 5
```

Add `--signpost` to the `log stream` command above to see every interval's begin and end,
not only those over their log threshold. `sync-feed-parse` ends with `main=true|false` and
the feed URL: where the parse body ran, read inside the parser.

Inspect the store directly:

```
sqlite3 "$(xcrun simctl get_app_container <device> jakespurlock.Today data)/Library/Application Support/default.store" \
  "SELECT COUNT(*) FROM ZARTICLE; SELECT COUNT(*) FROM ZFEED;"
```

For Instruments rather than Console, the signpost intervals appear under the
`com.today` / `performance` subsystem on the timeline alongside the main-thread trace.

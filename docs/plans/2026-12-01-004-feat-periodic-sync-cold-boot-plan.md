---
title: "feat: Periodic, budgeted feed sync so cold boot opens on fresh content"
type: feat
status: active
date: 2026-12-01
---

# feat: Periodic, budgeted feed sync so cold boot opens on fresh content

## Summary

Sync today is all-or-nothing: one pass fetches every active feed, holds every parsed result in memory, and only then inserts. That shape is what makes launch feel like it "chugs for minutes" with a large library, and it is also why the existing background refresh almost certainly contributes nothing for those users — a ~30-second `BGAppRefreshTask` cannot finish hundreds of feeds, and when it expires the current code throws away everything it fetched *and still records the sync as done*. This plan fixes the background-launch bugs first, then makes sync streaming (each feed is committed as it completes), then makes it staleness-driven and budgeted (oldest-first slices, with backoff for dead feeds), then changes launch and foreground policy so opening the app never starts an all-feeds sweep, and finally adds a `BGProcessingTask` and macOS parity.

Nothing here was built or measured — there is no Swift toolchain in the planning environment. Every claim about current behavior is from reading the code and is cited; every number that is not from `docs/performance-baseline.md` is labeled as an estimate.

---

## Problem Frame

The two completed plans (`2026-05-31-001`, `2026-08-11-003`) moved sync off the main actor, bounded every `Article` query, removed head-of-line blocking in the fetch phase and made sync outcomes honest. Their measurements used 14–31 feeds. The user's complaint is about dozens to hundreds of feeds, where a different set of problems dominates.

### 1. A sync pass shows nothing until every feed has been fetched

`BackgroundFeedSync.syncAllFeeds` runs the whole fetch phase to completion (`Today/Services/BackgroundSyncActor.swift:98-100`) before insertion starts (`:107-109`). Fetch concurrency is fixed at 5 (`:135`) and a dead feed holds a slot for the full 15 s request timeout (`Today/Services/ConditionalHTTPClient.swift:67`).

Estimate from the baseline's per-feed figures (268–1650 ms, `docs/performance-baseline.md`): 300 feeds at ~0.6 s average over 5 slots is ~36 s with no dead feeds, and each dead feed adds 15 s of slot time (~3 s of wall clock). Twenty dead feeds puts the fetch phase past 90 s. For that whole time the toolbar spinner is up (`Today/Views/TodayView.swift:419`) and not one new article is visible. Every parsed article for every feed is also held in memory until the phase ends (`BackgroundSyncActor.swift:155-186`).

### 2. An expired background refresh keeps nothing, and then suppresses the launch sync

When iOS expires the task, `handleBackgroundSync` cancels the sync task (`Today/Services/BackgroundSyncManager.swift:78-81`). The fetch phase correctly stops scheduling and keeps what it has — but the insert loop's first statement is `if Task.isCancelled { break }` (`BackgroundSyncActor.swift:405-408`), so **none** of the already-fetched feeds are inserted. Execution then continues to `:120-121`, where `hadAnySuccess` is true (feeds did respond), so `com.today.lastGlobalSyncDate` is written. `FeedManager.needsSync()` (`Today/Services/FeedManager.swift:66-73`) then reports "fresh" for two hours.

Net effect for a large library: the background refresh burns its budget, persists nothing (not even ETags), and tells the next launch not to sync. The handler also reports `setTaskCompleted(success: true)` unconditionally (`BackgroundSyncManager.swift:85`), and still runs the OPML subscription sync after the feed sync was cancelled (`:133-135`), i.e. network work after expiry.

### 3. A background launch probably cannot sync at all, and can wedge the sync flag

`BackgroundSyncManager.shared.modelContainer` is assigned only in the root view's `.onAppear` (`Today/TodayApp.swift:114-116`). When iOS launches a terminated app in the background to run a `BGAppRefreshTask`, `TodayApp.init` runs (the task is registered at `:80`) but there is no guarantee a scene connects or that `.onAppear` fires. In that case `performBackgroundSync` sets `isSyncInProgress = true` (`BackgroundSyncManager.swift:117-121`) and then returns at `guard let container = modelContainer else { return }` (`:124`) **without clearing the flag**.

If the user opens the app while that process is still alive, every sync entry point is now locked out: the launch sync (`TodayApp.swift:291`), pull-to-refresh (`TodayView.swift:572-574` returns early), the Feeds menu item (`Today/Views/FeedListView.swift:438` is disabled), and the spinner never stops. The flag leak is certain from the code; whether `.onAppear` fires on a background launch must be confirmed on a device (U2). Either way the container should not depend on a view appearing.

### 4. Freshness is a single global timestamp

`needsSync()` is one date with a two-hour threshold. There is no per-feed notion of "due": a sync either touches all feeds or none. `Feed.lastFetched` exists and is maintained per feed (`BackgroundSyncActor.swift:438`, `:496`) but nothing reads it to decide what to fetch. `consecutiveSyncFailureCount` and `lastSyncError` are recorded (`:529-530`) and, per the model's own comment, read by nothing (`Today/Models/Feed.swift:27-31`) — so a permanently dead feed is retried at full timeout cost on every pass, forever.

### 5. Nothing refreshes on foreground, and scheduling only happens at launch

There is no `scenePhase` observer anywhere in the app (no matches in `Today/`). The launch check runs once, from the root `.onAppear` (`TodayApp.swift:148`). An app resumed from the background after two days shows two-day-old content until the user pulls to refresh. The background request is submitted only from that same `.onAppear` (`:119`) and from inside the task handler (`BackgroundSyncManager.swift:70`), not when the app enters the background.

### 6. Main-actor work at launch that scales with the library

By code reading, first frame does not wait on sync. But these run on the main actor in the launch window and should be measured at 300 feeds before anyone asserts launch is fine:

- `addDefaultFeedsIfNeeded` fetches **every `Feed` object** on `mainContext` just to test for emptiness (`TodayApp.swift:459-463`). Baseline: 92–266 ms with 31 feeds. A `fetchCount` or `fetchLimit = 1` answers the same question.
- `AVAudioSession.setCategory` + `setActive(true)` run synchronously in `App.init` (`TodayApp.swift:72-74`), inside the 265–311 ms `app-init` interval. The split between audio setup and `ModelContainer` creation is not instrumented.
- Each per-feed save invalidates the windowed `@Query`, and `TodayView` re-runs its count aggregates whenever the window count changes (`TodayView.swift:441`). The baseline found no measurable churn with 14 feeds; 300 feeds saving in a burst is 20× that and unmeasured.
- Upgraded stores have no `#Index` on `Article` (known gap in `docs/performance-baseline.md`), so every one of those re-fetches is a table scan for exactly the long-time users who have the most feeds.

### 7. macOS has only an in-process timer

`Timer.scheduledTimer` every hour (`BackgroundSyncManager.swift:98-100`) — it runs only while the app is open, does not fire during sleep, and does not catch up on wake.

---

## Requirements

- R1. Cold launch reaches an interactive article list in a time that does not depend on feed count or on whether a sync is due.
- R2. Launch never starts an all-feeds sweep. It syncs only feeds that are due, and none when everything is fresh.
- R3. A sync pass commits each feed as it completes. Time to first new article is bounded by the fastest feed, not the slowest.
- R4. A pass that is cancelled or expires keeps every feed whose fetch had completed, and never records work it did not persist.
- R5. Automatic sync is staleness-driven: least-recently-attempted feeds first, within an explicit time budget per run, so repeated short runs cover the whole library.
- R6. Persistently failing feeds back off and cannot starve healthy feeds of budget. User-initiated sync still tries everything.
- R7. A background launch can sync without any view having appeared, and no code path can leave the sync-in-progress flag set.
- R8. The app refreshes due feeds when it returns to the foreground and submits its background requests when it leaves.
- R9. iOS gets a long-running `BGProcessingTask` in addition to the short refresh task; macOS gets system-scheduled periodic sync and catch-up on wake.
- R10. Every claim above is checkable: by a deterministic test with the injected `URLSession`, or by a `Perf` signpost on a seeded 100–300 feed store.

---

## Scope Boundaries

- No server component: no push-triggered sync, no server-side aggregation, no rssCloud subscription (the `cloud*` fields on `Feed` stay unused).
- No background `URLSession` — see Alternative Approaches.
- No article retention or pruning. Still declined, still deferred.
- No `VersionedSchema` migration to deliver indexes to existing stores, unless the user opts in (Open Questions). This plan adds one optional `Feed` property, which is a lightweight migration.
- Parsers, add-feed flow and `FeedURLNormalizer` are untouched. Feed URL comparison rules in `CLAUDE.md` are unaffected because nothing here compares URLs.
- No new sync-progress UI beyond what exists, except where an open question explicitly asks.
- Read-path filter semantics (`ArticleQuery`) do not change.

### Deferred to Follow-Up Work

- **Deleting `FeedManager.syncAllFeeds()`** (`FeedManager.swift:553`). No call sites were found; `FeedListView.swift:474` renders an overlay from `feedManager.isSyncing`, which the live sync path never sets. Carried as deferred by both prior plans; still deferred, but it should not gain callers.
- **Per-feed cadence learned from publishing history** (a weekly blog does not need hourly polling). Sketched as U8, optional.
- **UI for broken feeds.** The health fields gain a reader in U4 (backoff) but still no surface.

---

## Context & Research

### Relevant Code and Patterns

- `Today/Services/BackgroundSyncManager.swift` — single sync entry point `performBackgroundSync` (`:114-138`), `isSyncInProgress` check-and-set, iOS `BGAppRefreshTask` register/schedule/handle (`:39-87`), macOS timer (`:94-109`). The class carries no isolation annotation, so under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` it is main-actor; the comment at `:41` saying the handler "is not @MainActor" is stale.
- `Today/Services/BackgroundSyncActor.swift` — `@concurrent` pipeline with `assert(!Thread.isMainThread)` guards (`:68`, `:397`); bounded-concurrency task group (`:158-184`); per-feed targeted GUID dedup (`:447-456`); per-feed save (`:501`); a save per 304 (`:437-441`).
- `Today/Services/ConditionalHTTPClient.swift` — delegate-free configured session (`:80-85`), per-task redirect observer, injectable `session`.
- `Today/TodayApp.swift` — launch tasks in root `.onAppear` (`:114-149`), `checkAndSyncIfNeeded` (`:284-293`), DEBUG flags (`:85-106`), seeding (`:371-442`). Seeded feeds use `https://example.invalid/...`, which fail at DNS — useless for measuring sync.
- `Today/Info.plist` — `UIBackgroundModes` = `fetch`, `audio`; one permitted identifier, `com.today.feedsync`.
- `Today/Utilities/PerformanceSignposts.swift` — `PerfPhase` / `Perf`.
- Tests: `TodayTests/SyncConcurrencyTests.swift`, `TodayTests/SyncOutcomeTests.swift`, `MockURLProtocol` with per-URL delay and a locked in-flight counter in `TodayTests/ConditionalHTTPClientTests.swift`. `TodayTests` is a synchronized folder.

### Constraints carried from `CLAUDE.md`

- New background entry points must be `@concurrent nonisolated` and open with `assert(!Thread.isMainThread)`. Plain `nonisolated async` runs on the caller's executor. Pure helpers called from background code need `nonisolated`.
- Feed selection must not lean on `#Predicate` for optional comparisons (SQL NULL semantics) and must not need a new `#Index` (indexes do not reach existing stores). A few hundred `Feed` rows are cheap to snapshot and sort in Swift, which avoids both traps.
- Fetch by identifier rather than `context.model(for:)`.
- `UserDefaults` cannot be changed from outside the app; test hooks must be launch arguments.

### iOS background execution, stated honestly

- **iOS decides if and when background tasks run.** `earliestBeginDate` is a floor, not a schedule. Frequency follows the user's usage pattern for the app. Tasks do not run when Background App Refresh is off, generally not in Low Power Mode, and not after the user force-quits the app until it is opened again. Some users will get several refreshes a day; some will get none. No design here can guarantee fresh content at launch — the goal is to make every granted second count and to make launch good even when no background run happened.
- **`BGAppRefreshTask`** gets roughly 30 seconds. The app must call `setTaskCompleted` before expiry; overrunning risks termination and fewer future grants.
- **`BGProcessingTask`** gets minutes, but iOS runs it when the device is idle — typically charging, often overnight. It needs the `processing` background mode and its own permitted identifier. Good for a daily full sweep; useless for "fresh at 5 pm".
- **Background `URLSession`** transfers continue while the app is suspended, but it is delegate-based, launch-rate-limited when started from the background, and built for a few large transfers rather than hundreds of small conditional GETs.
- Background tasks cannot be exercised meaningfully in the Simulator. Device verification uses the LLDB `_simulateLaunchForTaskWithIdentifier:` / `_simulateExpirationForTaskWithIdentifier:` hooks.

---

## Key Technical Decisions

- **Streaming commit: the task group's consuming loop is the single writer.** Fetch and parse stay concurrent; as each result is yielded, the same loop that today only appends to an array inserts and saves that feed on one background `ModelContext`. One writer, no new actor, no change to dedup. This one restructuring delivers R3 and R4 together and removes the all-results-in-memory peak.
- **Per-feed staleness replaces the global timestamp as the gate.** "Does launch need to sync?" becomes "which feeds are due?", answered by a pure planner over `Feed` snapshots. `com.today.lastGlobalSyncDate` is kept for display and for the legacy path but stops gating anything.
- **Order by last *attempt*, not last success.** Oldest-first on `lastFetched` would put every dead feed permanently at the head of the queue, and each would eat 15 s of a 20 s budget. A new optional `Feed.lastSyncAttempt` is written for success and failure alike; the planner sorts on it and applies failure backoff.
- **Select in Swift, not in SQL.** Snapshot active feeds (the fetch that already happens at `BackgroundSyncActor.swift:77-80`), then sort and filter in a `nonisolated` pure function. No new index, no optional-comparison predicate, trivially unit-testable.
- **A self-imposed deadline, with the expiration handler as backstop.** A background-refresh pass stops scheduling at a deadline comfortably inside the system budget (provisionally 20 s) and uses a shorter per-request timeout (provisionally 8 s), so it normally completes voluntarily and reports honestly. Expiry should be the exception.
- **Sync modes instead of one behavior.** `launch`/`foreground` (due feeds only, no deadline), `userInitiated` (all feeds, ignores freshness and backoff), `backgroundRefresh` (due feeds, deadline, short timeout), `backgroundProcessing` (all due feeds oldest-first, long budget, includes OPML). One pipeline, one planner, four small configurations.
- **Inject the container in `App.init`.** `sharedModelContainer` is a stored property with an initializer, so it exists before `init`'s body runs. Background launches then never depend on a view.
- **Coalesce saves by count or time, decided by measurement.** Per-feed saves were free at 14 feeds. At 300 the plan is to save every N feeds or T milliseconds, whichever comes first, and always on exit. N and T come from U1 numbers; if churn stays unmeasurable, keep per-feed saves.
- **Add `BGProcessingTask`; do not replace `BGAppRefreshTask`.** They cover different cases: short opportunistic top-ups versus a daily full sweep.

---

## Open Questions

### For the user

1. **Freshness target.** How stale may a feed be before launch or foregrounding fetches it? Today it is two hours, globally. The plan assumes 30 minutes per feed for automatic passes; shorter means more network at launch, longer means staler lists.
2. **Should new articles appear live at launch?** With streaming commits, articles will start landing in the list within a second or two of opening the app, while the user may already be reading. Keep live insertion (current behavior, just faster), or hold them behind a "N new articles" affordance? The second is new UI and would be its own unit.
3. **`BGProcessingTask`.** OK to add the `processing` background mode and a second task identifier? Should the daily sweep require external power, or Wi-Fi?
4. **Backoff for failing feeds.** Acceptable for a feed that keeps failing to be auto-checked as rarely as once a day (manual sync always retries)? And do you want a visible indicator for broken feeds — the data exists, no UI reads it.
5. **macOS.** Is "syncs while the app is running, catches up on wake and on activation" enough, or do you want sync with the app closed (a login item / background agent — a separate, larger project)?
6. **Indexes on upgraded stores.** Long-time users are the ones with hundreds of feeds, and their stores have no `Article` indexes. Should a `VersionedSchema` migration ride along with this work, or stay separate?
7. **Real scale.** What does the heaviest real library look like — feed count, how many Reddit feeds, how many dead? An exported OPML would make the U1 fixture realistic. Reddit matters because raising concurrency risks 429s from a single host.
8. **Is a server component permanently out of scope?** It is the only way to *guarantee* fresh content at launch; everything in this plan is best-effort by design of the platform.

### Answered by the user (2026-12-04)

- **Q1 Freshness:** 30 minutes per feed for automatic passes. Confirmed.
- **Q2 Live vs "N new":** **live.** New articles appear in the list as each feed is saved, accepting that the list can shift while reading. No "N new" affordance; U3 should save feeds with new articles promptly rather than batching them for long.
- **Q3 `BGProcessingTask`:** approved, constrained to Wi-Fi and charging. `BGProcessingTaskRequest` offers `requiresExternalPower` and `requiresNetworkConnectivity` but no Wi-Fi-only flag, so U6 sets both and additionally skips the sweep when `NWPathMonitor` reports an expensive (cellular or hotspot) path.
- **Q4 Broken feeds:** back off, and move persistently failing feeds into an inactive group in the Feeds list rather than hiding them. See U9.

### Resolved During Planning

- **Can a `BGAppRefreshTask` finish hundreds of feeds?** No, by the arithmetic in Problem Frame §1 — and it does not need to once passes are budgeted and resumable.
- **Is progress kept when it expires?** No. Zero feeds are persisted and the global date is still written (§2).
- **Is the UI blocked by the launch sync?** Not by design: the pipeline is `@concurrent` and asserted off-main. What the user most plausibly experiences is a minutes-long spinner with no new content, then an insertion burst. U1 must confirm at 300 feeds rather than assume.
- **Is the launch sync necessary when content is recent?** No, and under R2 it becomes a no-op with zero requests.

### Deferred to Implementation

- Deadline, timeout, concurrency and save-coalescing values — all provisional until U1 produces 300-feed numbers.
- Whether to raise foreground concurrency above 5, and whether a per-host cap is needed (Reddit).
- Whether cancelling a `URLSession` async request surfaces as `URLError.cancelled` rather than `CancellationError` in `fetchOne` (`BackgroundSyncActor.swift:215-221`). If so, feeds in flight at expiry are being recorded as failures. The existing mid-flight cancellation test does not assert on `failures`. Pin with a test in U2.
- Whether ATS permits a DEBUG fixture server over plain HTTP on localhost, or the fixture should be test-harness-only.

---

## High-Level Technical Design

> *Directional guidance for review, not implementation specification.*

Pass shape, current vs. target:

```
now:     select ALL active ─► fetch+parse ALL (5 slots) ─► insert ALL ─► write global date
         cancel/expiry anywhere before insert ⇒ nothing persisted, date still written

target:  snapshot feeds ─► SyncPlanner.select(mode, now) ─► ordered due list
            │
            ▼
         task group, ≤N in flight ── result ──► single writer: insert, mark attempt, save*
            ▲                                         │
            └── refill while !cancelled && now < deadline
         exit (done / deadline / cancel): flush save, report {attempted, committed, remaining}

         * coalesced by count or time; always flushed on exit
```

Who starts a pass:

```
App.init                 ─ inject container, register both BG tasks
scenePhase → .active     ─ launch/foreground mode: due feeds only (often zero)
scenePhase → .background ─ submit refresh + processing requests
BGAppRefreshTask         ─ backgroundRefresh mode: ~20 s slice, oldest-attempted first
BGProcessingTask         ─ backgroundProcessing mode: full sweep + OPML
pull-to-refresh / menu   ─ userInitiated mode: everything, ignores freshness and backoff
macOS                    ─ NSBackgroundActivityScheduler + did-wake + activation
```

---

## Implementation Units

```mermaid
graph TD
    U1[U1. Measurement + sync fixture]
    U2[U2. Background-launch correctness]
    U3[U3. Streaming per-feed commit]
    U4[U4. Staleness planner, budget, backoff]
    U5[U5. Launch + foreground policy]
    U6[U6. BGProcessingTask]
    U7[U7. macOS parity]
    U8[U8. Adaptive cadence - optional]

    U1 --> U3
    U2 --> U3
    U3 --> U4
    U4 --> U5
    U4 --> U6
    U4 --> U7
    U4 --> U8

    subgraph Phase1[Phase 1 — Make what exists work]
        U1
        U2
    end
    subgraph Phase2[Phase 2 — Launch payoff]
        U3
        U4
        U5
    end
    subgraph Phase3[Phase 3 — More background coverage]
        U6
        U7
        U8
    end
```

Each unit ships on its own. U2 is pure bug-fixing and can go out immediately; U3 is the first one the user will feel at launch.

---

### U1. Launch and sync measurement at 100–300 feeds

**Goal:** Produce the numbers this plan is judged against, at the scale the complaint is about. The existing baseline stops at 31 feeds and its seeded feeds cannot be synced.

**Requirements:** R10

**Dependencies:** None

**Files:**
- Modify: `Today/Utilities/PerformanceSignposts.swift`
- Modify: `Today/TodayApp.swift`
- Modify: `Today/Views/TodayView.swift`, `Today/ContentView.swift` (first-list signpost only)
- Modify: `Today/Services/BackgroundSyncActor.swift`
- Create: `scripts/sync-fixture-server.py` (or equivalent)
- Modify: `docs/performance-baseline.md`
- Test: `TodayTests/PerformanceSignpostsTests.swift`

**Approach:**
- Add phases: `launch-to-first-list` (begun in `App.init`, ended when the article list first appears with its window), `sync-first-commit` (pass start to first saved feed), `sync-plan`, and split `app-init` into audio-session and container portions. Tag `sync-total` with mode and feed counts.
- Add a DEBUG seeding option that points seeded feeds at a fixture base URL instead of `example.invalid`, plus a small local server that serves valid RSS with configurable latency, a dead-feed fraction, and 304 support. If ATS makes that awkward, fall back to measuring sync purely through the injected-`URLSession` test harness and say so in the baseline doc.
- Change `-ForceSyncOnLaunch` only as far as needed to keep working today; U4 redefines it.
- Capture and record, for 20 / 100 / 300 feeds: launch-to-first-list with sync due and not due; main-thread derivation and count-aggregate events during a full sync; fetch-phase duration with 0% and 10% dead feeds; time to first new article; peak memory during the fetch phase. Simulator Debug for relative numbers, one physical device in Release for absolutes.

**Risks:** Fixture numbers flatter or defame real feeds — mitigate with a real OPML from the user (Open Question 7). Seeding 300 feeds in `App.init` is slow; it is one-off and idempotent.

**Test scenarios:**
- New phases emit matched begin/end pairs; `launch-to-first-list` ends exactly once per launch even if the list reappears.
- Fixture seeding is idempotent and produces the requested feed count with reachable URLs.

**Verification:** The baseline doc has a 300-feed section. The claim "launch does not wait on sync" is either confirmed or replaced by a measured cause.

---

### U2. Make background launch and expiry correct

> **Status (2026-12-04): implemented, not yet built or run on device.** Two departures from the approach below:
> - A cancelled pass **never** advances `lastGlobalSyncDate`, even if it saved some feeds. Advancing it on partial progress is exactly what suppressed the launch sync; saved feeds answer 304 on the retry, so it is cheap.
> - Added a fix the plan missed: cancelling the pass cancels in-flight `URLSession` requests, which throw `URLError.cancelled`, not `CancellationError`, so every expiry charged a failure to each in-flight feed. `fetchOne` now treats both, and any error raised after cancellation, as "not attempted".

**Goal:** Fix the defects that make today's background refresh worthless or harmful for large libraries. Small, isolated, shippable before anything else.

**Requirements:** R4, R7

**Dependencies:** None

**Files:**
- Modify: `Today/TodayApp.swift`
- Modify: `Today/Services/BackgroundSyncManager.swift`
- Modify: `Today/Services/BackgroundSyncActor.swift`
- Test: `TodayTests/BackgroundSyncManagerTests.swift` (new), `TodayTests/SyncOutcomeTests.swift`, `TodayTests/SyncConcurrencyTests.swift`

**Approach:**
- Assign `BackgroundSyncManager.shared.modelContainer` in `TodayApp.init`, before registering tasks. Keep the `.onAppear` assignment harmless or remove it.
- Clear `isSyncInProgress` on every exit path of `performBackgroundSync` (single `defer`-style cleanup hop), including the missing-container path.
- Make `syncAllFeeds` return an outcome (attempted / committed / cancelled). Do not write `lastGlobalSyncDate` for a pass that was cancelled before persisting. As an interim measure until U3, on cancellation still commit results already in hand rather than breaking out of the insert loop before the first feed.
- Skip the OPML step when the pass was cancelled.
- Report `setTaskCompleted(success:)` from the outcome. Assign the expiration handler before starting work.
- Determine how request cancellation surfaces in `fetchOne` and make sure it is never recorded as a feed failure.
- Extract the handler's decision logic so it can be tested without a real `BGTask` (protocol or closure seam for `setTaskCompleted` / expiration).

**Risks:** Committing after cancellation spends time past expiry — bound it (stop after a small time cap) and rely on U3/U4 to make it moot. Touching `App.init` adds to `app-init`; assignment is a pointer store.

**Test scenarios:**
- Missing container: the flag is false afterwards and a subsequent sync runs.
- Cancel mid-fetch with 30 slow feeds: feeds that completed are persisted with articles and validators; the global date is not advanced unless something was committed.
- Cancel before any feed completes: nothing persisted, date untouched, `needsSync()` still true.
- Feeds in flight at cancellation have `consecutiveSyncFailureCount` unchanged and `lastSyncError` nil.
- OPML sync is not invoked after a cancelled pass.
- Completion is reported `false` on expiry and `true` on a clean pass.

**Verification:** On a device, with the app terminated, simulate the task launch; the log shows a sync running with a non-nil container. Simulate expiration; articles from completed feeds are in the store on next launch and the spinner is not stuck.

---

### U3. Commit each feed as it completes

> **Status (2026-12-04): implemented, not yet built or run on device.** Done ahead of U1, so the coalescing rule is a judgement call rather than a measured one: a feed that inserted new articles is saved at once (live updates, per Q2); feeds that changed nothing visible — 304s, no new items, failures — are batched up to 20 per save. A failed save rolls back that batch so it cannot poison later ones. `recordFeedHealth` is gone; failures go through the same writer. `parseAllFeedsInBackground` survives as a collecting wrapper over the new `forEachFetchResult` engine, so `SyncConcurrencyTests` exercises the same scheduler. Time to first commit is emitted as a `sync-insert` event.

**Goal:** Turn fetch-all-then-insert-all into a streaming pipeline. This is the unit that changes what launch feels like: new articles begin appearing about one feed-latency after the pass starts instead of after the slowest feed.

**Requirements:** R3, R4

**Dependencies:** U1 (numbers to choose coalescing from), U2 (outcome type)

**Files:**
- Modify: `Today/Services/BackgroundSyncActor.swift`
- Modify: `Today/Utilities/PerformanceSignposts.swift`
- Test: `TodayTests/SyncStreamingTests.swift` (new), `TodayTests/SyncOutcomeTests.swift`, `TodayTests/SyncConcurrencyTests.swift`

**Approach:**
- Split the per-feed body of `insertArticlesInChunks` into a `nonisolated` single-feed commit that takes the writer context. Keep `insertArticlesInChunks` as a thin loop over it so `SyncOutcomeTests` keeps its entry point.
- In the task-group consuming loop, commit each success and record each failure as it arrives, on one background `ModelContext` created inside the `@concurrent` function. Health recording folds into the same writer; the separate `recordFeedHealth` pass and the `FetchPhaseResults` accumulation of full article arrays go away (keep counts).
- Coalesce saves: every N feeds or T ms, flush on exit. A 304 only touches `lastFetched`, so it must never cost its own save.
- On cancellation: stop refilling, commit anything already yielded, flush, return the outcome. Keep `parseAllFeedsInBackground` available for existing tests or migrate those tests to the streaming entry point.
- Keep both `assert(!Thread.isMainThread)` guards; add one to any new `@concurrent` entry point.

**Risks:**
- Parsing concurrency and writing now interleave; the writer must stay strictly serial. The consuming loop guarantees that structurally — do not move commits into child tasks.
- More frequent saves mean more `@Query` invalidations while the user scrolls. Mitigated by coalescing and verified with the derivation and count-aggregate signposts at 300 feeds.
- A slow commit back-pressures refilling. Per-feed insert measured ~24 ms in Debug (336 ms / 14 feeds); acceptable, but watch `sync-first-commit` and total duration.

**Test scenarios:**
- 50 feeds, one delayed 2 s: the other 49 are persisted before the slow one responds (assert via a store read while the slow request is outstanding).
- Peak in-flight still never exceeds the configured ceiling.
- Cancel mid-pass: every feed that had responded is persisted; the rest are untouched; no partial feed.
- 300 feeds all returning 304: number of saves is bounded by the coalescing rule, not 300.
- A save failure for one batch does not stop later feeds.
- Dedup, audio backfill, redirect handling and deleted-feed handling produce the same results as before (existing `SyncOutcomeTests` pass unchanged).
- Streaming entry point traps if called without `@concurrent` (called from the XCTest main thread, as `testFetchAndParseRunsOffTheMainThread` does for OPML).

**Verification:** `sync-first-commit` at 300 feeds is close to the fastest feed's latency. No `article-list-derivation` or `article-count-aggregate` storm during the pass. Peak memory during sync drops versus U1.

---

### U4. Staleness-driven planning, time budget, and failure backoff

> **Status (2026-12-04): implemented, not yet built or run on device.** Policies are `SyncPolicy.userInitiated` (everything; pull to refresh, Sync buttons, Mac menu, and the `syncAllFeeds` default so existing tests keep full-sync semantics), `.automatic` (launch, Mac timer; 30-minute freshness, backoff) and `.backgroundRefresh` (20 s deadline, 8 s request timeout via a dedicated session, timeouts not counted against health, no OPML). Decisions taken during implementation:
> - Backoff is 15 min doubling per consecutive failure, capped at 24 h, and never shorter than the freshness interval.
> - The planner falls back to `lastFetched` when `lastSyncAttempt` is nil, so upgrading does **not** make every feed due at once (the plan above expected it would).
> - Automatic passes skip OPML when no feed was due, so a launch with fresh content makes no requests at all.
> - The background handler reschedules at the 15-minute floor when `outcome.remaining > 0`, otherwise an hour.
> - Per-request timeouts come from a second `URLSession` rather than a parameter threaded through every fetch function.
> - Not verified: lightweight migration of the new optional `Feed.lastSyncAttempt` against a real pre-existing store. It follows the same pattern as `lastSyncError`, but needs the on-device check `CLAUDE.md` asks for.

**Goal:** Replace "sync everything if the global date is old" with "sync what is due, oldest attempt first, within this run's budget". This is what lets a 20-second background grant make durable progress through 300 feeds, and what lets launch do nothing when nothing is due.

**Requirements:** R2, R5, R6

**Dependencies:** U3

**Files:**
- Create: `Today/Services/SyncPlanner.swift`
- Modify: `Today/Models/Feed.swift` (add optional `lastSyncAttempt`)
- Modify: `Today/Services/BackgroundSyncActor.swift`
- Modify: `Today/Services/BackgroundSyncManager.swift`
- Modify: `Today/Services/ConditionalHTTPClient.swift` (per-request timeout parameter)
- Modify: `Today/Services/FeedManager.swift` (`needsSync` no longer gates)
- Modify: `Today/TodayApp.swift` (`-ForceSyncOnLaunch` semantics)
- Test: `TodayTests/SyncPlannerTests.swift` (new), `TodayTests/SyncBudgetTests.swift` (new), `TodayTests/ModelSchemaTests.swift`

**Approach:**
- `SyncMode` carries: minimum freshness interval, whether backoff applies, deadline, per-request timeout, concurrency, and whether OPML runs.
- `SyncPlanner.select` is a `nonisolated` pure function over Sendable feed snapshots (`id`, `url`, validators, `lastFetched`, `lastSyncAttempt`, failure count). It drops feeds attempted within the freshness interval, drops feeds inside their backoff window (exponential on failure count, capped at a day), and orders the rest by `lastSyncAttempt ?? .distantPast`, never-fetched first. `userInitiated` skips both filters.
- The streaming loop stops refilling when the deadline passes. The outcome reports how many due feeds remain so the caller can reschedule sooner when work is left over.
- `lastSyncAttempt` is written for every attempted feed, success or failure, in the same coalesced save.
- Launch gating moves from `FeedManager.needsSync()` to "planner returned a non-empty list". `lastGlobalSyncDate` is still written when a pass commits something, for display and for the legacy path.
- `-ForceSyncOnLaunch` becomes "run this launch's pass in `userInitiated` mode"; add `-SyncMode <mode>` and `-SyncDeadline <seconds>` so budgeted passes can be measured in the foreground.
- `BGAppRefreshTask` handler uses `backgroundRefresh` mode and, when due feeds remain, reschedules with a shorter `earliestBeginDate` (not below the 15-minute floor).

**Risks:**
- Schema change: optional property, lightweight migration, but it must be verified against a pre-existing store per `CLAUDE.md`. Existing rows have `nil`, which the planner treats as "never attempted" — on first run after upgrade every feed is due, which matches today's behavior.
- Backoff hiding a feed that recovered: capped at a day, and any manual sync retries everything.
- Too-aggressive freshness interval makes launch do network every time; too lax defeats the point. It is one constant, set by Open Question 1.
- Shorter background timeout misclassifies slow-but-alive feeds as failures. Either do not count background-mode timeouts toward backoff, or keep the count but require foreground confirmation — decide with U1 latency data.

**Test scenarios:**
- Planner: never-attempted feeds first; then ascending attempt date; fresh feeds excluded; backed-off feeds excluded until the window elapses; `userInitiated` returns all active feeds; inactive feeds never returned; empty input returns empty.
- Coverage: 300 feeds, a deadline that fits ~80 per pass — repeated passes attempt every feed exactly once before any feed is attempted twice.
- Starvation: 30 always-failing feeds among 300 do not appear in consecutive automatic passes and do not reduce the number of healthy feeds attempted per pass after the first.
- Deadline: a pass with a 1 s deadline and 200 ms feeds stops scheduling at the deadline, commits what completed, and reports the remainder.
- Nothing due: zero requests issued (assert on `MockURLProtocol` counters), no save, global date untouched.
- Migration: a store created without `lastSyncAttempt` opens and its feeds are all due.
- A background-mode request honours the shorter per-request timeout.

**Verification:** With `-SyncMode backgroundRefresh -SyncDeadline 20` on the 300-feed fixture, consecutive launches walk the whole library with no repeats and each `sync-total` ends inside the deadline.

---

### U5. Launch and foreground policy

> **Status (2026-12-05): implemented, not yet built or run on device.**
> - `scenePhase` drives sync: `.active` runs an automatic pass (the first activation honours the DEBUG flags), `.background` submits the next background refresh. `checkAndSyncIfNeeded` is gone, and so is the 1.5 s launch delay — it predates streaming commits; U1 should confirm first frame is unaffected.
> - `performBackgroundSync` queues a full user-initiated request that arrives mid-pass and runs it straight after, keeping `isSyncInProgress` set across both. Not queued when the running pass is already a full one. Pull to refresh awaits the real pass instead of firing and polling.
> - `addDefaultFeedsIfNeeded` counts instead of fetching every `Feed`, and is now `@concurrent` with a main-thread assert — it was main-actor isolated by the module default despite running from `Task.detached`.
> - `-ResetArticlesOnLaunch` also clears each feed's sync clock and validators, so it remains a true cold start under per-feed planning.
> - Not done: audio-session setup stays in `App.init` (unmeasured; moving it risks the audio-hijack class of bug), and no `beginBackgroundTask` assertion on backgrounding mid-pass.

**Goal:** Opening or returning to the app refreshes only what is due, immediately and without an all-feeds sweep; leaving the app queues background work. Also trims the main-actor launch items that scale with the library.

**Requirements:** R1, R2, R8

**Dependencies:** U4

**Files:**
- Modify: `Today/TodayApp.swift`
- Modify: `Today/Services/BackgroundSyncManager.swift`
- Modify: `Today/Views/TodayView.swift` (refresh while a pass is running)
- Test: `TodayTests/BackgroundSyncManagerTests.swift`, `TodayTests/LaunchPolicyTests.swift` (new)

**Approach:**
- Observe `scenePhase` at the app level. `.active` → request a `foreground` pass (the planner makes it a no-op when nothing is due, so no extra debounce state is needed). `.background` → submit background requests. Remove the one-shot `checkAndSyncIfNeeded` call and reassess the 1500 ms delay against `launch-to-first-list`; with streaming commits the delay now directly delays fresh content.
- Give `BackgroundSyncManager` a single request API taking a `SyncMode`. If a pass is running and a stronger request arrives (user pulls to refresh during an automatic pass), remember it and run it when the current pass ends, instead of silently dropping it as `TodayView.swift:572-574` does today.
- Replace the fetch-all-feeds emptiness check in `addDefaultFeedsIfNeeded` with a count or a limit-1 fetch (or a completed-once flag), and have first-install default feeds trigger a `userInitiated` pass as now.
- If U1 shows the audio-session calls are a meaningful share of `app-init`, move them out of `init` to after first frame.
- Optionally hold a short `beginBackgroundTask` assertion when backgrounding mid-pass so the writer can flush.

**Risks:** `scenePhase` fires `.active` at launch *and* on every return from Control Center or a share sheet — harmless because of the freshness interval, but verify with the request counter. Queued "upgrade" requests must not loop. Moving audio-session setup could reintroduce the audio-hijack class of bug fixed in `4240be1`; only move it if measured, and re-test with music playing.

**Test scenarios:**
- Activation with everything fresh issues zero requests.
- Activation with 10 of 300 feeds due fetches exactly those 10.
- Two activations in quick succession produce one pass.
- A user-initiated request during an automatic pass results in a full pass afterwards, exactly once; pull-to-refresh's spinner ends when that pass ends.
- Backgrounding submits the request(s) (through the scheduler seam from U2).
- Emptiness check performs no full `Feed` fetch.

**Verification:** `launch-to-first-list` at 300 feeds matches the 20-feed figure within noise, sync due or not. Resuming after the freshness interval shows new articles without user action.

---

### U6. Add a `BGProcessingTask` for full sweeps

**Goal:** Give iOS a way to run a long pass when the device is idle, so libraries too large for refresh slices still get fully swept roughly daily.

**Requirements:** R9

**Dependencies:** U4

**Files:**
- Modify: `Today/Info.plist` (`processing` in `UIBackgroundModes`; second permitted identifier)
- Modify: `Today/Services/BackgroundSyncManager.swift`
- Modify: `Today/TodayApp.swift`
- Modify: `BACKGROUND_SETUP.md`, `CLAUDE.md` (Background Fetch notes)
- Test: `TodayTests/BackgroundSyncManagerTests.swift`

**Approach:**
- Register a second identifier in `App.init` alongside the first. Submit a `BGProcessingTaskRequest` with network required and power per Open Question 3. Run `backgroundProcessing` mode: all due feeds oldest-first, then OPML subscriptions, then housekeeping that is currently done at launch if any proves worth moving.
- Same expiration, outcome and completion handling as U2. Reschedule on completion.
- Skip submitting it when the refresh task is keeping up (few feeds, nothing left over) to avoid waking for nothing.

**Risks:** The plist is shared with macOS-only code paths guarded by `#if os(iOS)`; confirm the macOS target is unaffected (it uses `Today-MacOS-Info.plist`). A new background mode is visible to App Review. iOS may run it rarely; it is additive, never the only mechanism.

**Test scenarios:**
- Handler picks `backgroundProcessing` mode and runs OPML only when not cancelled.
- Expiry mid-sweep persists completed feeds and the next run resumes with the remainder first.
- Both identifiers are registered before launch finishes (registration after that point is a crash — keep it in `init`).

**Verification:** On a device, simulate the processing task; a 300-feed library completes in one run; simulate expiration part-way and confirm resumption order.

---

### U7. macOS parity

**Goal:** Same planner and modes on macOS, with scheduling that survives sleep.

**Requirements:** R9

**Dependencies:** U4

**Files:**
- Modify: `Today/Services/BackgroundSyncManager.swift`
- Modify: `Today/TodayApp.swift`
- Test: `TodayTests/SyncPlannerTests.swift` (shared), macOS build of the test target if one runs these

**Approach:**
- Replace the repeating `Timer` with `NSBackgroundActivityScheduler` (repeating, with tolerance), running a no-deadline due-feeds pass. Add a did-wake observer and use the `scenePhase` activation from U5. The planner makes redundant triggers free.
- Keep "Sync All Feeds" (⌘R) as `userInitiated`.

**Risks:** The scheduler defers under load or on battery — acceptable, activation and wake cover the gaps. Build both schemes; most of this file is shared and `#if`-split.

**Test scenarios:** Wake and activation each request a foreground pass; nothing due issues no requests; the interval trigger does not overlap a running pass.

**Verification:** Leave the Mac asleep past the freshness interval, wake it with the app open: new articles arrive without interaction.

---

### U8. Adaptive per-feed cadence (optional)

**Goal:** Stop spending budget polling feeds that rarely publish.

**Requirements:** R5

**Dependencies:** U4, and evidence from U1/U4 that budget is still the constraint

**Approach:** Derive a per-feed interval from recent publishing gaps and consecutive 304s, clamped between the global freshness interval and a day, and feed it to the planner in place of the single constant. Only worth doing if 300-feed libraries are still not fully covered between typical launches after U4–U6. Not specified further until that evidence exists.

---

### U9. "Not Responding" group for persistently failing feeds

> **Status (2026-12-04): implemented, not yet built or run on device.** Retry Now reuses the background sync restricted to one feed (`syncAllFeeds(onlyFeedIDs:)`, user-initiated policy, no OPML) rather than the legacy main-actor `FeedManager.syncFeed`, so health is updated the same way as every other pass. Retry is offered in the row's context menu and trailing swipe actions, and is disabled while any sync runs. Rows keep their normal navigation, edit and delete.

**Goal:** Make backed-off feeds visible and recoverable, per the user's answer to Q4: move them into their own group in the Feeds list instead of silently skipping them.

**Requirements:** R6

**Dependencies:** U4 (backoff and `lastSyncAttempt`)

**Files:**
- Modify: `Today/Views/FeedListView.swift` (new section, row affordances)
- Modify: `Today/Models/Feed.swift` (computed `isNotResponding`; no stored field)
- Test: `TodayTests/FeedHealthTests.swift` (new)

**Approach:**
- Derive the state, don't store it: `isNotResponding = (consecutiveSyncFailureCount ?? 0) >= threshold` (start at 5, roughly a day of backoff). A feed that succeeds resets the count, so it leaves the group on its own.
- Do **not** reuse `isActive`. OPML sync owns that flag — it deactivates feeds removed from a subscription — so overloading it would let OPML re-activate a dead feed or let health checks deactivate an OPML feed.
- Feeds list: a "Not Responding" section after the categories, showing `lastSyncError` and the last success date. Row actions: **Retry now** (single-feed `userInitiated` fetch), **Edit URL**, **Delete**.
- Not-responding feeds stay in the planner at the capped backoff (once a day) and are always included in a manual sync.
- Today list and sidebar are unaffected: existing articles from those feeds still show.

**Test scenarios:**
- Count at threshold → in group; one success → out of group.
- An OPML-managed feed that is failing appears in the group and keeps `isActive == true`.
- Retry now on a recovered feed clears the error and moves it back.

---

## System-Wide Impact

- **Interaction graph:** `BackgroundSyncManager` stays the single entry point but gains modes and five callers (launch/activation, backgrounding, two BG tasks, manual). `SyncPlanner` is new and pure. `FeedManager.needsSync()` loses its role as gate.
- **State lifecycle:** A pass is now resumable by construction — `lastSyncAttempt` is the cursor. Partial passes are the normal case, not an error. `lastGlobalSyncDate` degrades to a display value.
- **Error propagation:** Per-feed failures now influence scheduling (backoff). Cancellation is explicitly not a failure.
- **Schema:** One optional `Feed` property. No new indexes.
- **Unchanged invariants:** One sync at a time. Single-writer background context. Article dedup by GUID per feed. `ArticleQuery` semantics. OPML matching through `FeedURLNormalizer`. `@concurrent` + off-main assertions on every background entry point.
- **Not provable by unit tests:** whether iOS launches the app for refresh without a scene; actual grant frequency; behavior under Low Power Mode. Each needs a device pass, and grant frequency can only be observed over days — add a lightweight local log of background passes (mode, attempted, committed, duration) to make that observable.

---

## Risks & Dependencies

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| iOS grants background time rarely for some users, so launch content is still stale | High | Med | Stated up front; U3–U5 make launch good regardless (fast first articles, due-only fetch); U6 adds a second mechanism |
| Streaming saves cause `@Query` churn at 300 feeds | Med | High | Coalesced saves sized from U1; derivation and count-aggregate signposts as the gate |
| Dead feeds monopolise budgeted passes | High without U4 design | High | Order by last attempt, not last success; backoff; explicit starvation test |
| Background-launch behavior differs from what the code reading suggests | Med | Med | U2 device verification; container injection is correct either way |
| `lastSyncAttempt` migration fails on an existing store | Low | High | Optional property; pre-existing-store test in `ModelSchemaTests` |
| Higher concurrency triggers host rate limits (Reddit) | Med | Med | Keep 5 until measured; per-host cap if raised |
| New `@concurrent` code silently lands on the main actor | Med | High | Off-main assertions plus a test that calls each entry point from the main thread |
| Short background timeout penalises slow feeds | Med | Low | Do not let background-mode timeouts alone drive backoff |
| Manual refresh swallowed during an automatic pass | Exists today | Med | Queued upgrade in U5, with a test |
| Unindexed upgraded stores blunt every gain | High for long-time users | Med | Surfaced as Open Question 6; not silently folded in |

---

## Success Metrics

Measured on the U1 fixture at 100 and 300 feeds, same device and store, before and after. Absolute targets are provisional until U1 records the baseline.

- **Time to interactive** (`launch-to-first-list`): at 300 feeds within 10% of the 20-feed figure, and identical whether or not a sync is due. Provisional absolute on a device in Release: under 1 s.
- **Time to first fresh article** (`sync-first-commit`, all feeds stale): under 3 s after the pass starts, versus the full fetch phase today (estimated 36–90+ s at 300 feeds).
- **Launch with fresh content:** zero network requests.
- **Main thread during sync:** no hang over 250 ms; no repeated `article-list-derivation` above its 10 ms threshold during a 300-feed pass.
- **Budgeted pass:** ends voluntarily inside its deadline and calls completion before expiry; every feed that responded is persisted (today: none on expiry).
- **Coverage:** repeated budgeted passes attempt all 300 feeds once before repeating any — deterministic test.
- **Dead feeds:** 10% dead adds no more than one request timeout to the first pass and nothing to subsequent automatic passes inside the backoff window.
- **Field signal:** the background-pass log shows passes committing feeds on real devices over several days.

---

## Alternative Approaches Considered

- **Background `URLSession` for feed downloads.** Transfers survive suspension, which is attractive. Not chosen: it requires a session delegate and an app-delegate relaunch hook (this codebase deliberately keeps sessions delegate-free after an earlier crash, `ConditionalHTTPClient.swift:74-79`), it is designed for a few large downloads rather than hundreds of small conditional GETs, background-initiated tasks are rate-limited by the system, and results still need app runtime to parse and insert. Revisit only if U6's sweep proves insufficient.
- **Only add `BGProcessingTask`, keep all-or-nothing sync.** Smallest diff. Not chosen: it leaves launch behavior untouched, runs mostly overnight, and still loses everything on expiry.
- **Just raise concurrency.** Cuts the fetch phase but does not make progress durable, does not help a 30 s budget finish 300 feeds reliably, and risks rate limits. Kept as a tunable inside U4.
- **Shorten the global threshold / sync on every launch.** Makes the visible problem worse.
- **Server-side aggregation or silent push.** The only approach that can guarantee freshness at launch. Out of scope — it needs infrastructure and changes the app's privacy posture. Raised as Open Question 8.
- **A sync actor owning all feed state.** Structurally cleaner than a consuming loop with a context. Not chosen for the same reason as in the prior plan: it is a rewrite, and it would make each step here unmeasurable against the last.

---

## Documentation / Operational Notes

- `CLAUDE.md`: update Background Fetch (two identifiers, `processing` mode, container injected in `init`), the launch-flag table (`-SyncMode`, `-SyncDeadline`, new `-ForceSyncOnLaunch` meaning), and Common Tasks (manual sync is a mode).
- `BACKGROUND_SETUP.md`: device commands for simulating launch and expiration of both tasks.
- `docs/performance-baseline.md`: 300-feed section from U1, then a result section per unit, as the prior plan did.
- Release notes: user-visible change is "opens with fresh articles more often; refreshes when you come back to the app". Do not promise background freshness.

---

## Sources & References

- Prior plans: `docs/plans/2026-05-31-001-fix-cold-launch-main-thread-blocking-plan.md`, `docs/plans/2026-08-11-003-fix-startup-and-sync-performance-plan.md` (both completed)
- Baseline and harness: `docs/performance-baseline.md`
- Sync: `Today/Services/BackgroundSyncManager.swift`, `Today/Services/BackgroundSyncActor.swift`, `Today/Services/ConditionalHTTPClient.swift`, `Today/Services/FeedManager.swift`, `Today/Services/OPMLSubscriptionManager.swift`
- Launch: `Today/TodayApp.swift`, `Today/ContentView.swift`, `Today/Views/TodayView.swift`
- Model and config: `Today/Models/Feed.swift`, `Today/Info.plist`, `Today-MacOS-Info.plist`
- Tests: `TodayTests/SyncConcurrencyTests.swift`, `TodayTests/SyncOutcomeTests.swift`, `TodayTests/ConditionalHTTPClientTests.swift` (`MockURLProtocol`)
- `CLAUDE.md` — Concurrency, SwiftData constraints, Measuring performance

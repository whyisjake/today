//
//  SyncPlanner.swift
//  Today
//
//  Decides which feeds a sync pass should fetch, and in what order.
//
//  Replaces "if the global sync date is older than two hours, fetch every feed". That rule
//  was all-or-nothing: with hundreds of feeds a 30-second background refresh could never
//  finish, a launch either did nothing or fetched everything, and a dead feed was retried on
//  every pass. Now each feed carries its own clock (`Feed.lastSyncAttempt`), a pass fetches
//  only what is due, oldest first, within a time budget — so repeated short passes walk the
//  whole library instead of restarting from the top each time.
//
//  Everything here is pure and `nonisolated`: it runs inside the background sync and is
//  tested without a store.
//

import Foundation
import SwiftData

/// How a sync pass behaves. Chosen by whoever starts the pass.
nonisolated struct SyncPolicy: Sendable, Equatable {
    /// For logs and signposts.
    var name: String
    /// A feed attempted more recently than this is skipped. Zero fetches everything.
    var freshnessInterval: TimeInterval
    /// Failing feeds are retried less often once they have failed this many times in a row.
    /// Nil: never — every feed in the pass is fetched regardless of its failures.
    var backoffAfterFailures: Int?
    /// Stop starting new requests this long after the pass begins. Nil: no limit.
    var deadline: TimeInterval?
    /// Use the short-timeout session, so one slow feed cannot eat a background grant.
    var usesShortTimeouts: Bool
    /// Whether a timeout counts against a feed's health. Off for background passes, whose
    /// short timeouts would otherwise mark slow-but-alive feeds as broken.
    var timeoutsCountAsFailures: Bool
    /// Whether OPML subscriptions are refreshed after the feeds.
    var runsOPML: Bool

    /// Feeds are refreshed at most this often by automatic passes. The user's target.
    nonisolated static let freshnessTarget: TimeInterval = 30 * 60

    /// Consecutive failures after which even a user-initiated pass leaves a feed to its
    /// backoff. A feed that has failed this often is usually dead rather than briefly down —
    /// Reddit refusing a subreddit is the case that prompted it — and without this, every pull
    /// to refresh spent a request (or a full timeout) on each one. One or two failures are
    /// still retried at once, so a blip clears on the next pull. "Retry Now" (`.retry`)
    /// always fetches.
    nonisolated static let userBackoffThreshold = 3

    /// Pull to refresh, the Sync button, the Mac menu item: fetch everything now, except feeds
    /// that keep failing and are still inside their backoff.
    /// Also the default for `syncAllFeeds`, so tests and legacy callers keep full-sync behaviour.
    nonisolated static let userInitiated = SyncPolicy(
        name: "user-initiated",
        freshnessInterval: 0,
        backoffAfterFailures: userBackoffThreshold,
        deadline: nil,
        usesShortTimeouts: false,
        timeoutsCountAsFailures: true,
        runsOPML: true
    )

    /// Launch, return to foreground, the Mac timer: fetch only what is due. When nothing is,
    /// the pass issues no requests at all.
    nonisolated static let automatic = SyncPolicy(
        name: "automatic",
        freshnessInterval: freshnessTarget,
        backoffAfterFailures: 1,
        deadline: nil,
        usesShortTimeouts: false,
        timeoutsCountAsFailures: true,
        runsOPML: true
    )

    /// `BGAppRefreshTask`: iOS allows roughly 30 seconds. Stop starting requests at 20 so
    /// in-flight ones (8s timeout) can finish and be saved before expiry.
    nonisolated static let backgroundRefresh = SyncPolicy(
        name: "background-refresh",
        freshnessInterval: freshnessTarget,
        backoffAfterFailures: 1,
        deadline: 20,
        usesShortTimeouts: true,
        timeoutsCountAsFailures: false,
        runsOPML: false
    )

    /// "Retry Now" on a feed in the Feeds list: fetch it whatever its backoff says.
    nonisolated static let retry = SyncPolicy(
        name: "retry",
        freshnessInterval: 0,
        backoffAfterFailures: nil,
        deadline: nil,
        usesShortTimeouts: false,
        timeoutsCountAsFailures: true,
        runsOPML: false
    )
}

/// The planner's view of one feed: Sendable values only, read once from a background context.
nonisolated struct FeedSyncSnapshot: Sendable {
    let request: FeedFetchRequest
    /// Last time this feed was fetched, successfully or not.
    let lastAttempt: Date?
    let consecutiveFailures: Int
}

nonisolated enum SyncPlanner {

    /// Retry delay after `failures` consecutive failures: 15 min doubling, capped at a day.
    /// Never shorter than the policy's freshness interval (applied by the caller).
    nonisolated static func backoff(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        let exponent = min(failures - 1, 10) // avoid overflow; the cap bites long before
        return min(15 * 60 * pow(2, Double(exponent)), maxBackoff)
    }

    nonisolated static let maxBackoff: TimeInterval = 24 * 60 * 60

    /// When this feed next becomes due under `policy`. Nil: due now, never attempted.
    nonisolated static func nextDue(_ feed: FeedSyncSnapshot, policy: SyncPolicy) -> Date? {
        guard let last = feed.lastAttempt else { return nil }
        var wait = policy.freshnessInterval
        if let threshold = policy.backoffAfterFailures, feed.consecutiveFailures >= threshold {
            wait = max(wait, backoff(afterFailures: feed.consecutiveFailures))
        }
        return last.addingTimeInterval(wait)
    }

    /// The feeds a pass should fetch, in the order it should fetch them: never-attempted
    /// first, then the longest-waiting. Fresh and backed-off feeds are left out.
    nonisolated static func select(
        _ feeds: [FeedSyncSnapshot],
        policy: SyncPolicy,
        now: Date = Date()
    ) -> [FeedSyncSnapshot] {
        feeds
            .filter { feed in
                guard let due = nextDue(feed, policy: policy) else { return true }
                return due <= now
            }
            .sorted { lhs, rhs in
                (lhs.lastAttempt ?? .distantPast) < (rhs.lastAttempt ?? .distantPast)
            }
    }
}

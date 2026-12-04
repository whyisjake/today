//
//  FeedBackoff.swift
//  Today
//
//  When a feed that keeps failing is fetched again.
//

import Foundation

/// When a feed that keeps failing is tried again.
///
/// A feed that fails a few syncs in a row is usually dead rather than briefly down. Reddit's
/// feeds are the case that prompted this: Reddit refuses them outright (404, 429, 403), and
/// they were fetched on every sync anyway. After `threshold` consecutive failures a feed is
/// tried again after 6 hours, then 12, then every 24. Any success resets the count. The
/// sync applies the rule; the feed list's Retry action resets it.
nonisolated enum FeedBackoff {
    /// Consecutive failures before a feed is tried less often.
    static let threshold = 3

    /// How long to wait after the last attempt, or nil while the feed is fetched every sync.
    static func retryInterval(afterFailures failures: Int) -> TimeInterval? {
        guard failures >= threshold else { return nil }
        let hour: TimeInterval = 3_600
        let steps = min(failures - threshold, 2)  // 6h, 12h, then 24h
        return 6 * hour * pow(2, Double(steps))
    }

    /// When the feed will next be fetched, or nil if it is fetched every sync.
    static func nextAttempt(failures: Int?, lastAttempt: Date?) -> Date? {
        guard let interval = retryInterval(afterFailures: failures ?? 0) else { return nil }
        guard let lastAttempt else { return nil }
        return lastAttempt.addingTimeInterval(interval)
    }

    /// Whether this sync should fetch the feed.
    static func shouldFetch(failures: Int?, lastAttempt: Date?, now: Date) -> Bool {
        guard let next = nextAttempt(failures: failures, lastAttempt: lastAttempt) else { return true }
        return now >= next
    }
}

//
//  Feed.swift
//  Today
//
//  RSS Feed model for storing feed subscriptions
//

import Foundation
import SwiftData

@Model
final class Feed {
    // BackgroundFeedSync.syncAllFeeds fetches on exactly this predicate every sync.
    #Index<Feed>([\.isActive])

    var title: String
    var url: String
    var feedDescription: String?
    var category: String // e.g., "work", "social", "tech"
    var lastFetched: Date?
    var isActive: Bool

    // HTTP caching headers for conditional GET
    var httpLastModified: String?  // Server's Last-Modified header value
    var httpEtag: String?          // Server's ETag header value

    // Sync health. No UI reads these yet; they exist so a persistently broken feed is
    // diagnosable instead of just being silently absent from every sync's results.
    // Optional so existing stores migrate without a default.
    var lastSyncError: String?
    var consecutiveSyncFailureCount: Int?
    /// Last time sync tried this feed, whether or not it worked. Drives `SyncPlanner`: each
    /// feed is refreshed on its own clock, and a failing feed is retried with backoff.
    /// Optional for the same migration reason; nil means "never attempted" (the planner falls
    /// back to `lastFetched`).
    var lastSyncAttempt: Date?

    // OPML subscription tracking — if set, this feed is managed by an OPML subscription
    var opmlSubscriptionURL: String?

    // The original URL used to subscribe (before any redirects)
    // Useful for matching against OPML URLs which may differ from the final (redirected) url
    var sourceURL: String?

    // RSS Cloud element — parsed from <cloud> in RSS 2.0 feeds
    var cloudDomain: String?
    var cloudPort: Int?
    var cloudPath: String?
    var cloudProtocol: String?
    var cloudRegisterProcedure: String?

    @Relationship(deleteRule: .cascade, inverse: \Article.feed)
    var articles: [Article]?

    init(title: String, url: String, feedDescription: String? = nil, category: String = "general", isActive: Bool = true) {
        self.title = title
        self.url = url
        self.feedDescription = feedDescription
        self.category = category
        self.isActive = isActive
        self.lastFetched = nil
        self.articles = []
    }
    
    /// Consecutive failures after which a feed moves to the Feeds list's "Not Responding"
    /// group. With `SyncPlanner`'s backoff, five failures means it has been failing for
    /// several hours; one success resets the count and moves it back.
    static let notRespondingThreshold = 5

    /// Derived, not stored, and deliberately separate from `isActive`: OPML sync owns that
    /// flag (it deactivates feeds removed from a subscription), so reusing it would let OPML
    /// re-activate a dead feed or let sync health deactivate an OPML-managed one.
    var isNotResponding: Bool {
        (consecutiveSyncFailureCount ?? 0) >= Self.notRespondingThreshold
    }

    /// Returns true if this feed is from Reddit
    var isRedditFeed: Bool {
        return url.contains("reddit.com/r/") && url.hasSuffix(".rss")
    }
    
    /// Extracts the subreddit name from the feed URL if it's a Reddit feed
    var redditSubreddit: String? {
        guard isRedditFeed else { return nil }
        let pattern = "reddit\\.com/r/([^/\\.]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: url, options: [], range: NSRange(location: 0, length: url.utf16.count)),
              match.numberOfRanges > 1 else {
            return nil
        }
        let range = match.range(at: 1)
        guard let swiftRange = Range(range, in: url) else { return nil }
        return String(url[swiftRange])
    }
}

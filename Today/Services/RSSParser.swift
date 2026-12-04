//
//  RSSParser.swift
//  Today
//
//  Service for fetching and parsing RSS feeds
//

import Foundation

/// `nonisolated` at type level, and it has to stay that way. This module builds with
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, so an unannotated `RSSParser` was main-actor
/// isolated: the `@concurrent` sync pipeline hopped to the main actor for every `parse` call
/// and the whole parse, texturizing included, ran on the main thread. Nonisolated, `parse`
/// runs on whatever thread calls it — the global executor from the pipeline, the main actor
/// from `FeedManager`. The annotation is on the type so it also covers `init`, the
/// `XMLParserDelegate` callbacks and anything added later.
nonisolated class RSSParser: NSObject, XMLParserDelegate {
    /// Where the last parse body ran. Written by the parse entry point, read by the sync
    /// pipeline's `sync-feed-parse` interval.
    let parseThreadProbe = Perf.ParseThreadProbe()

    private var currentElement = ""
    private var currentTitle = ""
    private var currentLink = ""
    private var currentDescription = ""
    private var currentContent = ""
    private var currentContentEncoded = ""
    private var currentImageUrl = ""
    private var currentPubDate = ""
    private var currentAuthor = ""
    private var currentGuid = ""
    private var currentAudioUrl = ""
    private var currentAudioDuration: TimeInterval?
    private var currentAudioDurationString = ""
    private var currentAudioType = ""
    private var insideItem = false
    private var feedTitleParsed = false

    private(set) var articles: [ParsedArticle] = []

    /// The most items one parse turns into articles.
    ///
    /// Texturizing is most of a parse's cost, and long-running podcast feeds carry their whole
    /// archive: 721 episodes with full show notes in one feed, 11.9 s to parse of which 9.9 s
    /// was texturizing. The app only shows recent articles, and items already stored are
    /// kept, so the newest `maxArticlesPerParse` by date are processed and the rest skipped.
    /// A feed with this many items or fewer parses exactly as before.
    static let maxArticlesPerParse = 50

    /// An item as read from the XML, before the costly normalizing and texturizing.
    private struct RawItem {
        let title: String
        let link: String
        let description: String
        let content: String
        let contentEncoded: String
        let imageUrl: String
        let feedImageUrl: String
        let publishedDate: Date?
        let author: String
        let guid: String
        let audioUrl: String
        let audioDurationString: String
        let audioType: String
    }

    private var rawItems: [RawItem] = []
    private(set) var feedTitle = ""
    private(set) var feedDescription = ""
    private(set) var feedImageUrl = ""  // Channel-level image (podcast artwork)

    // RSS Cloud element (channel-level)
    private(set) var cloudDomain: String?
    private(set) var cloudPort: Int?
    private(set) var cloudPath: String?
    private(set) var cloudRegisterProcedure: String?
    private(set) var cloudProtocol: String?

    /// Annotated in its own right rather than relying on the enclosing type: this value is
    /// built inside the parse and carried across the pipeline's task group, so it must be
    /// constructible off-main and `Sendable` whatever happens to `RSSParser`'s annotation.
    nonisolated struct ParsedArticle: Sendable {
        let title: String
        let link: String
        let description: String?
        let content: String?
        let contentEncoded: String?
        let imageUrl: String?
        let publishedDate: Date?
        let author: String?
        let guid: String
        
        // Reddit-specific fields
        let redditSubreddit: String?
        let redditCommentsUrl: String?
        let redditPostId: String?
        
        // Podcast/audio enclosure fields
        let audioUrl: String?
        let audioDuration: TimeInterval?
        let audioType: String?
    }

    func parse(data: Data) -> Bool {
        SyncIsolation.assertOffMainDuringSync(.rssParser)
        parseThreadProbe.recordCurrentThread()
        let parser = XMLParser(data: data)
        parser.delegate = self
        let success = parser.parse()

        articles = Self.newest(rawItems, limit: Self.maxArticlesPerParse).map(makeArticle)
        rawItems = []

        // Normalize feed-level fields after parsing completes
        if success {
            feedTitle = normalizeWhitespace(feedTitle)
            feedDescription = normalizeWhitespace(feedDescription)
        }

        return success
    }

    // MARK: - XMLParserDelegate

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String : String] = [:]) {
        currentElement = elementName

        // Support both RSS <item> and Atom <entry>
        if elementName == "item" || elementName == "entry" {
            insideItem = true
            currentTitle = ""
            currentLink = ""
            currentDescription = ""
            currentContent = ""
            currentContentEncoded = ""
            currentImageUrl = ""
            currentPubDate = ""
            currentAuthor = ""
            currentGuid = ""
            currentAudioUrl = ""
            currentAudioDuration = nil
            currentAudioDurationString = ""
            currentAudioType = ""
        }

        // Handle Atom <link> tags which use attributes instead of text content
        if insideItem && elementName == "link" {
            // Atom feeds have: <link rel="alternate" type="text/html" href="..." />
            if let href = attributeDict["href"], let rel = attributeDict["rel"], rel == "alternate" {
                currentLink = href
            } else if let href = attributeDict["href"], attributeDict["rel"] == nil {
                // Some Atom feeds don't specify rel, just use href
                if currentLink.isEmpty {
                    currentLink = href
                }
            }
        }

        // Check for image in attributes (media:content, enclosure, etc.)
        if insideItem {
            // Handle <enclosure> tag (common for podcasts and images)
            if elementName == "enclosure", let url = attributeDict["url"], let type = attributeDict["type"] {
                if type.contains("audio") {
                    // Audio enclosure (podcast)
                    currentAudioUrl = url
                    currentAudioType = type
                    // Note: "length" attribute is file size in bytes, not duration
                    // Duration comes from itunes:duration element
                } else if type.contains("image") {
                    currentImageUrl = url
                }
            }

            // Handle <media:content> tag
            if elementName == "media:content" || elementName == "content", let url = attributeDict["url"] {
                if currentImageUrl.isEmpty { // Only set if we don't already have an image
                    currentImageUrl = url
                }
            }

            // Handle <media:thumbnail>
            if elementName == "media:thumbnail" || elementName == "thumbnail", let url = attributeDict["url"] {
                if currentImageUrl.isEmpty {
                    currentImageUrl = url
                }
            }

            // Handle <itunes:image> tag (podcast episode artwork)
            if elementName == "itunes:image", let href = attributeDict["href"] {
                if currentImageUrl.isEmpty {
                    currentImageUrl = href
                }
            }
        } else {
            // Feed-level tags (outside of items)
            // Handle channel-level <itunes:image> (podcast feed artwork)
            if elementName == "itunes:image", let href = attributeDict["href"] {
                if feedImageUrl.isEmpty {
                    feedImageUrl = href
                }
            }

            // Handle RSS Cloud <cloud> element
            if elementName == "cloud" {
                cloudDomain = attributeDict["domain"]
                cloudPort = Int(attributeDict["port"] ?? "")
                cloudPath = attributeDict["path"]
                cloudRegisterProcedure = attributeDict["registerProcedure"]
                cloudProtocol = attributeDict["protocol"]
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        // Don't trim whitespace here! XMLParser calls this method multiple times for text
        // containing HTML entities. Trimming would strip spaces around entities like &#8216;
        // We'll normalize whitespace later in the processing pipeline.
        //
        // Example: "<title>Biden &#8216;Dark Days&#8217; Trump</title>" triggers:
        //   1. foundCharacters("Biden ")
        //   2. foundCharacters("&#8216;")
        //   3. foundCharacters("Dark Days")
        //   4. foundCharacters("&#8217;")
        //   5. foundCharacters(" Trump")
        // If we trim each, we lose the spaces!

        if insideItem {
            switch currentElement {
            case "title":
                currentTitle += string
            case "link":
                // RSS feeds use text content for link, Atom uses attributes (handled in didStartElement)
                if currentLink.isEmpty {
                    currentLink += string
                }
            case "description", "summary": // Atom uses <summary>, RSS uses <description>
                currentDescription += string
            case "content":
                currentContent += string
            case "content:encoded", "encoded":
                currentContentEncoded += string
            case "pubDate", "published", "updated": // Atom uses <published> or <updated>
                if currentPubDate.isEmpty { // Prefer published over updated
                    currentPubDate += string
                }
            case "author", "dc:creator":
                currentAuthor += string
            case "name": // Atom feeds have <author><name>...</name></author>
                if !currentAuthor.isEmpty {
                    currentAuthor += " "
                }
                currentAuthor += string
            case "guid", "id": // Atom uses <id>
                currentGuid += string
            case "itunes:duration", "duration": // Podcast episode duration
                currentAudioDurationString += string
            default:
                break
            }
        } else {
            // Feed-level metadata
            switch currentElement {
            case "title":
                if !feedTitleParsed {
                    feedTitle += string
                }
            case "description", "subtitle": // Atom uses <subtitle>, RSS uses <description>
                feedDescription += string
            default:
                break
            }
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        // Support both RSS <item> and Atom <entry>
        if elementName == "item" || elementName == "entry" {
            insideItem = false

            // Normalize link and guid (trim whitespace that may have been accumulated from XML)
            currentLink = normalizeWhitespace(currentLink)
            currentGuid = normalizeWhitespace(currentGuid)

            // Use link as guid if guid is not provided
            let finalGuid = currentGuid.isEmpty ? currentLink : currentGuid

            rawItems.append(RawItem(
                title: currentTitle,
                link: currentLink,
                description: currentDescription,
                content: currentContent,
                contentEncoded: currentContentEncoded,
                imageUrl: currentImageUrl,
                feedImageUrl: feedImageUrl,
                publishedDate: parseDate(currentPubDate),
                author: currentAuthor,
                guid: finalGuid,
                audioUrl: currentAudioUrl,
                audioDurationString: currentAudioDurationString,
                audioType: currentAudioType
            ))
        } else if elementName == "title" && !insideItem {
            // Mark feed title as parsed when we finish the feed-level title element
            feedTitleParsed = true
        }
    }

    /// The newest `limit` items by published date, in document order. Undated items rank
    /// after dated ones, and ties keep document order, so a feed with no dates keeps its
    /// first `limit` items.
    private static func newest(_ items: [RawItem], limit: Int) -> [RawItem] {
        guard items.count > limit else { return items }
        let keep = Set(
            items.indices
                .sorted { lhs, rhs in
                    let l = items[lhs].publishedDate ?? .distantPast
                    let r = items[rhs].publishedDate ?? .distantPast
                    return l != r ? l > r : lhs < rhs
                }
                .prefix(limit)
        )
        return items.indices.filter(keep.contains).map { items[$0] }
    }

    /// Normalizes, decodes and texturizes one item. Unchanged from when this ran per item
    /// inside the XML pass; it moved here so skipped items never pay for it.
    private func makeArticle(_ item: RawItem) -> ParsedArticle {
        // If no explicit image found, try to extract from HTML content or use feed image
        var finalImageUrl = item.imageUrl
        if finalImageUrl.isEmpty {
            // Try content:encoded first, then content, then description
            if !item.contentEncoded.isEmpty {
                finalImageUrl = extractFirstImageUrl(from: item.contentEncoded)
            } else if !item.content.isEmpty {
                finalImageUrl = extractFirstImageUrl(from: item.content)
            } else if !item.description.isEmpty {
                finalImageUrl = extractFirstImageUrl(from: item.description)
            }
        }
        // Fall back to the feed-level image (e.g. podcast channel artwork) as it stood when
        // the item was read
        if finalImageUrl.isEmpty && !item.feedImageUrl.isEmpty {
            finalImageUrl = item.feedImageUrl
        }

        let processedTitle = normalizeWhitespace(item.title).decodeHTMLEntities().texturize()
        let processedDescription = item.description.isEmpty ? nil : normalizeWhitespace(item.description).decodeHTMLEntities().texturize()

        var processedContent: String? = nil
        if !item.content.isEmpty {
            processedContent = normalizeWhitespace(item.content).decodeHTMLEntities().texturize()
        }

        var processedContentEncoded: String? = nil
        if !item.contentEncoded.isEmpty {
            processedContentEncoded = normalizeWhitespace(item.contentEncoded).decodeHTMLEntities().texturize()
        }

        // Extract Reddit metadata if this is a Reddit post
        let redditMetadata = extractRedditMetadata(from: processedContentEncoded ?? processedContent, link: item.link)

        // Parse audio duration if available
        let audioDuration: TimeInterval? = item.audioDurationString.isEmpty ? nil : parseDuration(item.audioDurationString)

        return ParsedArticle(
            title: processedTitle,
            link: item.link,
            description: processedDescription,
            content: processedContent,
            contentEncoded: processedContentEncoded,
            imageUrl: finalImageUrl.isEmpty ? nil : finalImageUrl,
            publishedDate: item.publishedDate,
            author: item.author.isEmpty ? nil : normalizeWhitespace(item.author),
            guid: item.guid,
            redditSubreddit: redditMetadata.subreddit,
            redditCommentsUrl: redditMetadata.commentsUrl,
            redditPostId: redditMetadata.postId,
            audioUrl: item.audioUrl.isEmpty ? nil : item.audioUrl,
            audioDuration: audioDuration,
            audioType: item.audioType.isEmpty ? nil : item.audioType
        )
    }

    /// Normalize whitespace in text - collapses multiple spaces/newlines into single space and trims
    private func normalizeWhitespace(_ text: String) -> String {
        // First, convert non-breaking spaces to regular spaces
        var normalized = text.replacingOccurrences(of: "\u{00A0}", with: " ")

        // Replace all sequences of whitespace (spaces, tabs, newlines) with a single space
        normalized = normalized.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Extract the first image URL from HTML content
    private func extractFirstImageUrl(from html: String) -> String {
        // Look for <img src="..." patterns
        let pattern = "<img[^>]*src=[\"']([^\"']+)[\"'][^>]*>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return ""
        }

        let nsString = html as NSString
        let results = regex.matches(in: html, options: [], range: NSRange(location: 0, length: nsString.length))

        if let match = results.first, match.numberOfRanges > 1 {
            let range = match.range(at: 1)
            return nsString.substring(with: range)
        }

        return ""
    }

    private func parseDate(_ dateString: String) -> Date? {
        // Try ISO 8601 decoder first (Atom feeds) - handles various formats
        if #available(iOS 15.0, *) {
            let isoFormatter = ISO8601DateFormatter()
            isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = isoFormatter.date(from: dateString) {
                return date
            }
            // Try without fractional seconds
            isoFormatter.formatOptions = [.withInternetDateTime]
            if let date = isoFormatter.date(from: dateString) {
                return date
            }
        }

        let dateFormatters = [
            // RFC 822 format with numeric timezone (common in RSS)
            { () -> DateFormatter in
                let formatter = DateFormatter()
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
                formatter.locale = Locale(identifier: "en_US_POSIX")
                return formatter
            }(),
            // RFC 822 format with timezone abbreviation (e.g., EDT, PST)
            { () -> DateFormatter in
                let formatter = DateFormatter()
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                formatter.locale = Locale(identifier: "en_US_POSIX")
                return formatter
            }(),
            // ISO 8601 format variations (Atom feeds)
            { () -> DateFormatter in
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
                formatter.locale = Locale(identifier: "en_US_POSIX")
                return formatter
            }(),
            { () -> DateFormatter in
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
                formatter.locale = Locale(identifier: "en_US_POSIX")
                return formatter
            }()
        ]

        for formatter in dateFormatters {
            if let date = formatter.date(from: dateString) {
                return date
            }
        }

        return nil
    }
    
    /// Extract Reddit metadata from the article content and link
    private func extractRedditMetadata(from content: String?, link: String) -> (subreddit: String?, commentsUrl: String?, postId: String?) {
        var subreddit: String? = nil
        var commentsUrl: String? = nil
        var postId: String? = nil
        
        // Extract subreddit from link (e.g., https://www.reddit.com/r/baseball/comments/...)
        if link.contains("reddit.com/r/") {
            let pattern = "reddit\\.com/r/([^/]+)"
            if let regex = try? NSRegularExpression(pattern: pattern, options: []),
               let match = regex.firstMatch(in: link, options: [], range: NSRange(location: 0, length: link.utf16.count)),
               match.numberOfRanges > 1 {
                let range = match.range(at: 1)
                if let swiftRange = Range(range, in: link) {
                    subreddit = String(link[swiftRange])
                }
            }
            
            // The link itself is usually the comments URL for Reddit posts
            commentsUrl = link
        }
        
        // Extract post ID from content (e.g., "t3_abc123" in the id field) or link
        if let content = content {
            // Look for Reddit post ID pattern in content
            let idPattern = "t3_[a-zA-Z0-9]+"
            if let regex = try? NSRegularExpression(pattern: idPattern, options: []),
               let match = regex.firstMatch(in: content, options: [], range: NSRange(location: 0, length: content.utf16.count)) {
                let range = match.range
                if let swiftRange = Range(range, in: content) {
                    postId = String(content[swiftRange])
                }
            }
        }
        
        // Also try to extract post ID from link
        if postId == nil && link.contains("reddit.com") {
            let pattern = "comments/([a-zA-Z0-9]+)"
            if let regex = try? NSRegularExpression(pattern: pattern, options: []),
               let match = regex.firstMatch(in: link, options: [], range: NSRange(location: 0, length: link.utf16.count)),
               match.numberOfRanges > 1 {
                let range = match.range(at: 1)
                if let swiftRange = Range(range, in: link) {
                    postId = "t3_" + String(link[swiftRange])
                }
            }
        }
        
        return (subreddit, commentsUrl, postId)
    }
    
    /// Parse iTunes duration format into seconds
    /// Supports formats: "HH:MM:SS", "MM:SS", or just seconds "1234"
    /// Returns nil for invalid formats, negative values, or empty strings
    func parseDuration(_ durationString: String) -> TimeInterval? {
        let trimmed = durationString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Reject negative values (duration should always be positive)
        if trimmed.hasPrefix("-") {
            return nil
        }

        // If it's just a number (seconds), parse directly
        if let seconds = TimeInterval(trimmed) {
            return seconds >= 0 ? seconds : nil
        }

        // Split by colons for HH:MM:SS or MM:SS format
        let components = trimmed.split(separator: ":")

        // Must have 1-3 components (seconds, MM:SS, or HH:MM:SS)
        guard components.count >= 1, components.count <= 3 else { return nil }

        var totalSeconds: TimeInterval = 0

        if components.count == 3 {
            // HH:MM:SS format
            guard let hours = TimeInterval(components[0]),
                  let minutes = TimeInterval(components[1]),
                  let seconds = TimeInterval(components[2]),
                  hours >= 0, minutes >= 0, seconds >= 0 else {
                return nil
            }
            totalSeconds = hours * 3600 + minutes * 60 + seconds
        } else if components.count == 2 {
            // MM:SS format
            guard let minutes = TimeInterval(components[0]),
                  let seconds = TimeInterval(components[1]),
                  minutes >= 0, seconds >= 0 else {
                return nil
            }
            totalSeconds = minutes * 60 + seconds
        } else if components.count == 1 {
            // Just seconds
            guard let seconds = TimeInterval(components[0]),
                  seconds >= 0 else {
                return nil
            }
            totalSeconds = seconds
        }

        return totalSeconds
    }
}

// MARK: - Feed Fetching Service

class RSSFeedService {
    static let shared = RSSFeedService()

    private init() {}

    func fetchFeed(url: String) async throws -> (feedTitle: String, feedDescription: String, articles: [RSSParser.ParsedArticle]) {
        guard let feedURL = SafeURL.webOpenable(url) else {
            throw RSSError.invalidURL
        }

        let (data, _) = try await URLSession.shared.data(from: feedURL)

        let parser = RSSParser()
        guard parser.parse(data: data) else {
            throw RSSError.parsingFailed
        }

        return (parser.feedTitle, parser.feedDescription, parser.articles)
    }

    enum RSSError: LocalizedError {
        case invalidURL
        case parsingFailed

        var errorDescription: String? {
            switch self {
            case .invalidURL:
                return "Invalid RSS feed URL"
            case .parsingFailed:
                return "Failed to parse RSS feed"
            }
        }
    }
}

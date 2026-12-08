//
//  ScreenshotMode.swift
//  Today
//
//  Staged state for App Store screenshots. DEBUG builds only.
//
//  `scripts/screenshots.sh` launches the app with `-ScreenshotMode -ScreenshotScene <scene>`
//  on each simulator and in each language, and captures the screen. In this mode the app:
//
//  - uses an in-memory store filled with the demo library below, so the reader's real
//    library — and anything in it that would break Apple's 4+ rule for store assets — never
//    appears, and the real store is not touched;
//  - runs no sync, adds no default feeds and runs no migrations, so nothing changes between
//    launches and nothing reaches the network;
//  - opens the requested scene: a tab or sidebar item, or the first article.
//
//  The publications and headlines are invented. Store assets may not show other companies'
//  names or logos, and the articles are original text.
//

import Foundation
import SwiftData

enum ScreenshotMode {

    enum Scene: String {
        /// The Today list.
        case today
        /// The first article, open.
        case article
        /// The Feeds tab or sidebar item.
        case feeds
        /// AI Summary.
        case ai
    }

    #if DEBUG
    static let isActive = ProcessInfo.processInfo.arguments.contains("-ScreenshotMode")
    #else
    static let isActive = false
    #endif

    /// The scene to open: `-ScreenshotScene <name>` on the command line, which lands in the
    /// argument domain of `UserDefaults`. Today when the flag is absent or unknown.
    static var scene: Scene {
        guard isActive else { return .today }
        return UserDefaults.standard.string(forKey: "ScreenshotScene")
            .flatMap(Scene.init(rawValue:)) ?? .today
    }

    /// The article scene opens the first article once, not every time the list reappears.
    static var hasOpenedArticle = false

    /// Whether the article scene should open `article` now. Consumes the one opening.
    static func shouldOpenFirstArticle() -> Bool {
        guard isActive, scene == .article, !hasOpenedArticle else { return false }
        hasOpenedArticle = true
        return true
    }

    // MARK: - Demo library

    private struct DemoFeed {
        let title: String
        let category: String
        let articles: [DemoArticle]
    }

    private struct DemoArticle {
        let title: String
        let summary: String
        let minutesAgo: Int
        var isRead = false
        var isFavorite = false
        var isEpisode = false
    }

    private static let library: [DemoFeed] = [
        DemoFeed(title: "The Daily Signal Path", category: "Technology", articles: [
            DemoArticle(title: "Why Your Next Laptop Might Not Need a Fan",
                        summary: "A new generation of efficient chips is quietly rewriting the rules of thermal design.",
                        minutesAgo: 12),
            DemoArticle(title: "The Return of the Keyboard Shortcut",
                        summary: "Power users never left. Now app makers are designing for them again.",
                        minutesAgo: 95, isFavorite: true),
            DemoArticle(title: "Small Models, Big Results: On-Device AI Grows Up",
                        summary: "Running language models locally used to be a demo. This year it became a feature.",
                        minutesAgo: 240, isRead: true),
            DemoArticle(title: "A Field Guide to Open Standards",
                        summary: "RSS, ActivityPub and the quiet comeback of the open web.",
                        minutesAgo: 410),
        ]),
        DemoFeed(title: "Morning Ledger", category: "News", articles: [
            DemoArticle(title: "City Council Approves Plan for Car-Free Downtown Weekends",
                        summary: "The pilot begins in spring and will close twelve blocks to traffic on Saturdays.",
                        minutesAgo: 25),
            DemoArticle(title: "Record Rainfall Ends a Three-Year Drought",
                        summary: "Reservoirs are at their highest level in a decade, officials said Tuesday.",
                        minutesAgo: 140),
            DemoArticle(title: "Libraries Report a Surge in Young Readers",
                        summary: "Borrowing among teenagers is up sharply, led by graphic novels and audiobooks.",
                        minutesAgo: 300, isRead: true),
        ]),
        DemoFeed(title: "Pocket Science", category: "Science", articles: [
            DemoArticle(title: "Astronomers Spot a Planet With Two Suns and a Ring System",
                        summary: "The discovery challenges models of how rings survive in binary star systems.",
                        minutesAgo: 48, isFavorite: true),
            DemoArticle(title: "How Octopuses Taste With Their Arms",
                        summary: "Researchers mapped the receptors that let each arm make its own decisions.",
                        minutesAgo: 190),
            DemoArticle(title: "The Surprising Physics of a Perfect Espresso",
                        summary: "Grind size, pressure and a little chaos theory.",
                        minutesAgo: 520, isRead: true),
        ]),
        DemoFeed(title: "Margin Notes", category: "Design", articles: [
            DemoArticle(title: "Designing for Calm: Interfaces That Get Out of the Way",
                        summary: "The best apps of the year share one trait: they ask for less attention.",
                        minutesAgo: 70),
            DemoArticle(title: "Type Specimens Are Having a Moment",
                        summary: "Foundries are turning their catalogues into small works of art.",
                        minutesAgo: 360),
        ]),
        DemoFeed(title: "Signal & Noise", category: "Technology", articles: [
            DemoArticle(title: "Episode 112: Building Software That Lasts",
                        summary: "We talk maintenance, boring technology and the joy of deleting code.",
                        minutesAgo: 160, isEpisode: true),
            DemoArticle(title: "Episode 111: The State of Personal Computing",
                        summary: "A long conversation about what a computer is for in 2026.",
                        minutesAgo: 1_600, isRead: true, isEpisode: true),
        ]),
        DemoFeed(title: "Trail Journal", category: "Outdoors", articles: [
            DemoArticle(title: "Ten Quiet Hikes for the First Cold Weekend",
                        summary: "Short loops, big views and almost nobody else on the trail.",
                        minutesAgo: 220),
            DemoArticle(title: "What to Pack for a Winter Day Hike",
                        summary: "Layers, light and the one item everyone forgets.",
                        minutesAgo: 680),
        ]),
    ]

    /// Body text for an article. Original filler, a few paragraphs long, so the article
    /// view looks like an article.
    private static func body(for article: DemoArticle) -> String {
        """
        <p>\(article.summary)</p>
        <p>For years the conventional wisdom held steady, and for good reason: the trade-offs were \
        well understood and the alternatives were immature. That is no longer true. Over the past \
        year a series of small, practical improvements has added up to something larger.</p>
        <p>"It didn't happen all at once," one researcher told us. "Each change looked minor on \
        its own. Put them together and you get a different experience entirely."</p>
        <p>The details matter. The best examples share a few habits: they start from what people \
        actually do, they remove steps rather than adding features, and they are patient about \
        getting the fundamentals right before reaching for anything new.</p>
        <p>What comes next is less certain, but the direction is clear, and it is a hopeful one.</p>
        """
    }

    /// Fill `container` with the demo library. Call once, before the first view appears.
    static func seed(_ container: ModelContainer, now: Date = .now) {
        let context = ModelContext(container)
        var index = 0
        for demoFeed in library {
            let slug = demoFeed.title.lowercased().filter { $0.isLetter || $0.isNumber }
            let feed = Feed(
                title: demoFeed.title,
                url: "https://\(slug).example.com/feed.xml",
                category: demoFeed.category
            )
            feed.lastFetched = now
            feed.lastSyncAttempt = now
            context.insert(feed)

            for demo in demoFeed.articles {
                index += 1
                let article = Article(
                    title: demo.title,
                    link: "https://\(slug).example.com/\(index)",
                    articleDescription: demo.summary,
                    contentEncoded: body(for: demo),
                    publishedDate: now.addingTimeInterval(-Double(demo.minutesAgo) * 60),
                    author: demo.isEpisode ? nil : "Staff",
                    guid: "screenshot-\(index)",
                    feed: feed,
                    audioUrl: demo.isEpisode ? "https://\(slug).example.com/\(index).mp3" : nil,
                    audioDuration: demo.isEpisode ? 3_840 : nil,
                    audioType: demo.isEpisode ? "audio/mpeg" : nil
                )
                article.isRead = demo.isRead
                article.isFavorite = demo.isFavorite
                context.insert(article)
            }
        }
        try? context.save()
    }
}

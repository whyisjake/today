//
//  RSSParserItemCapTests.swift
//  TodayTests
//
//  Pins RSSParser.maxArticlesPerParse: a long feed keeps only its newest items, in document
//  order, and a feed at or under the cap parses exactly as before.
//

import XCTest
@testable import Today

final class RSSParserItemCapTests: XCTestCase {
    private let cap = RSSParser.maxArticlesPerParse

    /// An RSS document whose items carry the given day offsets (days before a fixed date),
    /// or no date at all for nil.
    private func feed(dayOffsets: [Int?]) -> Data {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let items = dayOffsets.enumerated().map { index, offset -> String in
            let date = offset.map {
                "<pubDate>\(formatter.string(from: base.addingTimeInterval(TimeInterval(-$0 * 86_400))))</pubDate>"
            } ?? ""
            return "<item><title>Item \(index)</title><link>https://example.com/\(index)</link><guid>g\(index)</guid>\(date)<description>\"Quoted\" -- text</description></item>"
        }.joined()
        return Data("<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>T</title>\(items)</channel></rss>".utf8)
    }

    private func guids(_ data: Data) -> [String] {
        let parser = RSSParser()
        XCTAssertTrue(parser.parse(data: data))
        return parser.articles.map(\.guid)
    }

    func testFeedAtTheCapKeepsEveryItem() {
        XCTAssertEqual(guids(feed(dayOffsets: Array(0..<cap))).count, cap)
    }

    func testLongFeedKeepsTheNewestItemsInDocumentOrder() {
        // Oldest first in the document, so the newest are at the end.
        let offsets: [Int?] = (0..<(cap + 25)).map { (cap + 25) - $0 }
        let kept = guids(feed(dayOffsets: offsets))
        XCTAssertEqual(kept, (25..<(cap + 25)).map { "g\($0)" })
    }

    func testNewestAreChosenByDateNotPosition() {
        // Newest-first except one fresh item buried at the end.
        var offsets: [Int?] = (0..<(cap + 10)).map { $0 + 1 }
        offsets.append(0)
        let kept = guids(feed(dayOffsets: offsets))
        XCTAssertEqual(kept.count, cap)
        XCTAssertEqual(kept.last, "g\(cap + 10)")
        XCTAssertEqual(kept.first, "g0")
        XCTAssertFalse(kept.contains("g\(cap)"))
    }

    func testUndatedItemsRankAfterDatedOnes() {
        let offsets: [Int?] = Array(repeating: nil, count: 10) + (0..<cap).map { $0 }
        let kept = guids(feed(dayOffsets: offsets))
        XCTAssertEqual(kept, (10..<(cap + 10)).map { "g\($0)" })
    }

    func testAllUndatedFeedKeepsItsFirstItems() {
        let kept = guids(feed(dayOffsets: Array(repeating: nil, count: cap + 5)))
        XCTAssertEqual(kept, (0..<cap).map { "g\($0)" })
    }

    func testKeptItemsAreStillTexturized() {
        let parser = RSSParser()
        XCTAssertTrue(parser.parse(data: feed(dayOffsets: Array(0..<(cap + 5)))))
        let description = try? XCTUnwrap(parser.articles.first?.description)
        XCTAssertNotEqual(description, "\"Quoted\" -- text", "kept items must go through the texturizer")
    }
}

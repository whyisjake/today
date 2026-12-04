//
//  ArticleNavigationTests.swift
//  TodayTests
//
//  ArticleNavigation decides where previous and next go from the open article. The open
//  article can be missing from the list (the launch auto-select picked it from "Latest
//  from <date>", then a catch-up sync moved the list on), and previous and next must then
//  go to the first article rather than do nothing.
//

import XCTest
@testable import Today

final class ArticleNavigationTests: XCTestCase {
    private let ids = ["a", "b", "c", "d"]

    func testCurrentInTheMiddleMovesOneEitherWay() {
        XCTAssertEqual(ArticleNavigation.targetIndex(.next, ids: ids, currentID: "b"), 2)
        XCTAssertEqual(ArticleNavigation.targetIndex(.previous, ids: ids, currentID: "b"), 0)
    }

    func testCurrentAtTheEndsGoesNowherePastThem() {
        XCTAssertNil(ArticleNavigation.targetIndex(.previous, ids: ids, currentID: "a"))
        XCTAssertEqual(ArticleNavigation.targetIndex(.next, ids: ids, currentID: "a"), 1)
        XCTAssertNil(ArticleNavigation.targetIndex(.next, ids: ids, currentID: "d"))
        XCTAssertEqual(ArticleNavigation.targetIndex(.previous, ids: ids, currentID: "d"), 2)
    }

    func testCurrentAbsentFromTheListGoesToTheFirstArticle() {
        XCTAssertEqual(ArticleNavigation.targetIndex(.next, ids: ids, currentID: "z"), 0)
        XCTAssertEqual(ArticleNavigation.targetIndex(.previous, ids: ids, currentID: "z"), 0)
    }

    func testSingleArticleListContainingCurrentGoesNowhere() {
        XCTAssertNil(ArticleNavigation.targetIndex(.next, ids: ["a"], currentID: "a"))
        XCTAssertNil(ArticleNavigation.targetIndex(.previous, ids: ["a"], currentID: "a"))
    }

    func testEmptyListGoesNowhere() {
        XCTAssertNil(ArticleNavigation.targetIndex(.next, ids: [String](), currentID: "a"))
        XCTAssertNil(ArticleNavigation.targetIndex(.previous, ids: [String](), currentID: "a"))
    }
}

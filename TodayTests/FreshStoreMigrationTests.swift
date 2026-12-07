//
//  FreshStoreMigrationTests.swift
//  TodayTests
//
//  A new install has nothing for the upgrade migrations to do, but they ran on its first
//  launch anyway and held the main thread for 942 ms. `markFreshStoreMigrated` marks them
//  done before the default feeds go in.
//
//  Uses its own UserDefaults suite: the app host shares `.standard`, and a flag set there
//  would mark the developer's real store migrated without migrating it.
//

import XCTest
@testable import Today

final class FreshStoreMigrationTests: XCTestCase {

    private let suiteName = "FreshStoreMigrationTests"
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        try super.tearDownWithError()
    }

    func testFreshStoreMarksTheMainActorMigrationsDone() {
        let keys = [
            DatabaseMigration.texturizerMigrationKey,
            DatabaseMigration.categoryMigrationKey,
            DatabaseMigration.deduplicateFeedsMigrationKey,
        ]
        XCTAssertFalse(keys.contains { defaults.bool(forKey: $0) })

        DatabaseMigration.markFreshStoreMigrated(defaults: defaults)

        for key in keys {
            XCTAssertTrue(defaults.bool(forKey: key), "\(key) should be marked done")
        }
    }

    /// The off-main derived-field backfill keeps its own flag.
    func testDerivedFieldBackfillIsLeftToRun() {
        DatabaseMigration.markFreshStoreMigrated(defaults: defaults)
        XCTAssertFalse(defaults.bool(forKey: "hasCompletedDerivedArticleFieldsBackfill_v1"))
    }
}

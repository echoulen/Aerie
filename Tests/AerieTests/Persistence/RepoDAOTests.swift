import XCTest
import GRDB
@testable import Aerie

final class RepoDAOTests: XCTestCase {
    // MARK: - Helpers

    private var tempURLs: [URL] = []

    override func tearDownWithError() throws {
        for url in tempURLs {
            try? FileManager.default.removeItem(at: url)
        }
        tempURLs.removeAll()
    }

    private func makeDB() throws -> AppDatabase {
        let url = URL(fileURLWithPath: NSTemporaryDirectory() + UUID().uuidString + ".sqlite")
        tempURLs.append(url)
        return try AppDatabase(url: url)
    }

    @discardableResult
    private func insertAccount(_ db: AppDatabase, id: UUID = UUID(), login: String = "tester") throws -> UUID {
        try db.dbQueue.write { dbConn in
            try dbConn.execute(
                sql: "INSERT INTO accounts (id, login, host) VALUES (?, ?, ?)",
                arguments: [id.uuidString, login, "github.com"]
            )
        }
        return id
    }

    private func makeRepo(
        id: UUID = UUID(),
        name: String = "Example",
        accountId: UUID,
        sortOrder: Int = 0,
        hidden: Bool = false,
        owner: String = "octocat",
        repo: String = "hello-world",
        defaultBranch: String = "main",
        localPath: URL = URL(fileURLWithPath: "/tmp/example")
    ) -> Repository {
        Repository(
            id: id,
            name: name,
            localPath: localPath,
            githubOwner: owner,
            githubRepo: repo,
            defaultBranch: defaultBranch,
            primaryAccountId: accountId,
            sortOrder: sortOrder,
            hidden: hidden
        )
    }

    // MARK: - Tests

    func test_insertAndFetchAll() async throws {
        let db = try makeDB()
        let acct = try insertAccount(db)
        let r = makeRepo(accountId: acct)
        try await db.repos.insert(r)

        let all = try await db.repos.all()
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.id, r.id)
        XCTAssertEqual(all.first, r)
    }

    func test_find_returnsInserted() async throws {
        let db = try makeDB()
        let acct = try insertAccount(db)
        let r = makeRepo(name: "FindMe", accountId: acct)
        try await db.repos.insert(r)

        let found = try await db.repos.find(id: r.id)
        XCTAssertEqual(found, r)
    }

    func test_find_returnsNilForUnknown() async throws {
        let db = try makeDB()
        let found = try await db.repos.find(id: UUID())
        XCTAssertNil(found)
    }

    func test_update_changesPersistedFields() async throws {
        let db = try makeDB()
        let acct = try insertAccount(db)
        var r = makeRepo(name: "Old", accountId: acct)
        try await db.repos.insert(r)

        r.name = "New"
        r.defaultBranch = "develop"
        r.sortOrder = 42
        r.hidden = true
        r.localPath = URL(fileURLWithPath: "/var/tmp/elsewhere")
        try await db.repos.update(r)

        let found = try await db.repos.find(id: r.id)
        XCTAssertEqual(found?.name, "New")
        XCTAssertEqual(found?.defaultBranch, "develop")
        XCTAssertEqual(found?.sortOrder, 42)
        XCTAssertEqual(found?.hidden, true)
        XCTAssertEqual(found?.localPath, URL(fileURLWithPath: "/var/tmp/elsewhere"))
    }

    func test_delete_removesRow() async throws {
        let db = try makeDB()
        let acct = try insertAccount(db)
        let r = makeRepo(accountId: acct)
        try await db.repos.insert(r)
        try await db.repos.delete(id: r.id)

        let all = try await db.repos.all()
        XCTAssertTrue(all.isEmpty)
        let found = try await db.repos.find(id: r.id)
        XCTAssertNil(found)
    }

    func test_delete_removesDependentCacheRows() async throws {
        // A tracked repo accumulates cache rows in tables that REFERENCE
        // repos(id) (pr_cache, pr_local_state_cache, git_status_cache,
        // issue_cache). With `PRAGMA foreign_keys = ON` and no ON DELETE
        // CASCADE, deleting the repo would raise a FOREIGN KEY constraint
        // failure unless `delete` clears the children in the same transaction.
        let db = try makeDB()
        let acct = try insertAccount(db)
        let r = makeRepo(accountId: acct)
        try await db.repos.insert(r)

        // Seed one row in each child table for this repo.
        try await db.dbQueue.write { dbConn in
            try dbConn.execute(
                sql: "INSERT INTO pr_cache (repo_id, number, payload_json, fetched_at) VALUES (?, ?, ?, ?)",
                arguments: [r.id.uuidString, 1, "{}", 0.0]
            )
            try dbConn.execute(
                sql: "INSERT INTO pr_local_state_cache (pr_id, repo_id, payload_json, fetched_at) VALUES (?, ?, ?, ?)",
                arguments: [UUID().uuidString, r.id.uuidString, "{}", 0.0]
            )
            try dbConn.execute(
                sql: "INSERT INTO git_status_cache (repo_id, payload_json, fetched_at) VALUES (?, ?, ?)",
                arguments: [r.id.uuidString, "{}", 0.0]
            )
            try dbConn.execute(
                sql: "INSERT INTO issue_cache (repo_id, number, payload_json, fetched_at) VALUES (?, ?, ?, ?)",
                arguments: [r.id.uuidString, 1, "{}", 0.0]
            )
            try dbConn.execute(
                sql: "INSERT INTO merged_branch_cache (repo_id, payload_json, fetched_at) VALUES (?, ?, ?)",
                arguments: [r.id.uuidString, "{}", 0.0]
            )
        }

        // Must not throw on the FK constraint.
        try await db.repos.delete(id: r.id)

        let all = try await db.repos.all()
        XCTAssertTrue(all.isEmpty)

        // Child rows are gone too — no orphaned cache.
        let childCounts: [Int] = try await db.dbQueue.read { dbConn in
            try ["pr_cache", "pr_local_state_cache", "git_status_cache", "issue_cache", "merged_branch_cache"].map { table in
                try Int.fetchOne(
                    dbConn,
                    sql: "SELECT COUNT(*) FROM \(table) WHERE repo_id = ?",
                    arguments: [r.id.uuidString]
                ) ?? -1
            }
        }
        XCTAssertEqual(childCounts, [0, 0, 0, 0, 0])
    }

    func test_setHidden_togglesFlag() async throws {
        let db = try makeDB()
        let acct = try insertAccount(db)
        let r = makeRepo(accountId: acct, hidden: false)
        try await db.repos.insert(r)

        try await db.repos.setHidden(id: r.id, true)
        let afterTrue = try await db.repos.find(id: r.id)
        XCTAssertEqual(afterTrue?.hidden, true)

        try await db.repos.setHidden(id: r.id, false)
        let afterFalse = try await db.repos.find(id: r.id)
        XCTAssertEqual(afterFalse?.hidden, false)
    }

    func test_insert_defaultsApiSyncDisabledToFalse() async throws {
        let db = try makeDB()
        let acct = try insertAccount(db)
        let r = makeRepo(accountId: acct)
        try await db.repos.insert(r)

        let found = try await db.repos.find(id: r.id)
        XCTAssertEqual(found?.apiSyncDisabled, false)
    }

    func test_setApiSyncDisabled_togglesFlag() async throws {
        let db = try makeDB()
        let acct = try insertAccount(db)
        let r = makeRepo(accountId: acct)
        try await db.repos.insert(r)

        try await db.repos.setApiSyncDisabled(id: r.id, true)
        let afterTrue = try await db.repos.find(id: r.id)
        XCTAssertEqual(afterTrue?.apiSyncDisabled, true)

        try await db.repos.setApiSyncDisabled(id: r.id, false)
        let afterFalse = try await db.repos.find(id: r.id)
        XCTAssertEqual(afterFalse?.apiSyncDisabled, false)
    }

    func test_update_changesApiSyncDisabled() async throws {
        // Dedicated coverage for the new column's position in `update`'s SQL
        // + `arguments(for:)` — `test_update_changesPersistedFields` doesn't
        // touch this field, so a column-order mistake there wouldn't be
        // caught without this test.
        let db = try makeDB()
        let acct = try insertAccount(db)
        var r = makeRepo(accountId: acct)
        try await db.repos.insert(r)

        r.apiSyncDisabled = true
        try await db.repos.update(r)

        let found = try await db.repos.find(id: r.id)
        XCTAssertEqual(found?.apiSyncDisabled, true)
        XCTAssertEqual(found?.name, r.name, "other fields unaffected")
        XCTAssertEqual(found?.hidden, false, "other fields unaffected")
    }

    func test_setSortOrder_updatesOrder() async throws {
        let db = try makeDB()
        let acct = try insertAccount(db)
        let r = makeRepo(accountId: acct, sortOrder: 0)
        try await db.repos.insert(r)

        try await db.repos.setSortOrder(id: r.id, 99)
        let found = try await db.repos.find(id: r.id)
        XCTAssertEqual(found?.sortOrder, 99)
    }

    func test_setName_updatesName() async throws {
        let db = try makeDB()
        let acct = try insertAccount(db)
        let r = makeRepo(name: "Before", accountId: acct)
        try await db.repos.insert(r)

        try await db.repos.setName(id: r.id, "After")
        let found = try await db.repos.find(id: r.id)
        XCTAssertEqual(found?.name, "After")
    }

    func test_setAccount_updatesAccountId() async throws {
        let db = try makeDB()
        let acct1 = try insertAccount(db, login: "first")
        let acct2 = try insertAccount(db, login: "second")
        let r = makeRepo(accountId: acct1)
        try await db.repos.insert(r)

        try await db.repos.setAccount(id: r.id, acct2)
        let found = try await db.repos.find(id: r.id)
        XCTAssertEqual(found?.primaryAccountId, acct2)
    }

    func test_all_sortedBySortOrderThenName() async throws {
        let db = try makeDB()
        let acct = try insertAccount(db)
        // Insert out of order on purpose.
        let rB1 = makeRepo(name: "Bravo", accountId: acct, sortOrder: 1)
        let rA1 = makeRepo(name: "Alpha", accountId: acct, sortOrder: 1)
        let rZ0 = makeRepo(name: "Zulu", accountId: acct, sortOrder: 0)
        try await db.repos.insert(rB1)
        try await db.repos.insert(rA1)
        try await db.repos.insert(rZ0)

        let all = try await db.repos.all()
        XCTAssertEqual(all.map { $0.name }, ["Zulu", "Alpha", "Bravo"])
    }

    func test_insertAndFind_withoutLocalPath() async throws {
        let db = try makeDB()
        let acct = try insertAccount(db)
        var r = makeRepo(accountId: acct)
        r.localPath = nil
        try await db.repos.insert(r)

        let found = try await db.repos.find(id: r.id)
        XCTAssertEqual(found, r)
        XCTAssertNil(found?.localPath)
    }

    /// A v5 database (local_path NOT NULL, with cache rows referencing the
    /// repo) migrates to v6 keeping every row, and then accepts NULL paths.
    func test_v6Migration_keepsRows_andAllowsNullLocalPath() async throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory() + UUID().uuidString + ".sqlite")
        tempURLs.append(url)
        let repoId = UUID(), acct = UUID()
        do {
            let queue = try DatabaseQueue(path: url.path)
            var m = DatabaseMigrator()
            m.registerMigration("v1") { try $0.execute(sql: AppDatabase.schemaV1) }
            m.registerMigration("v2") { try $0.execute(sql: AppDatabase.schemaV2) }
            m.registerMigration("v3") { try $0.execute(sql: AppDatabase.schemaV3) }
            m.registerMigration("v4") { try $0.execute(sql: AppDatabase.schemaV4) }
            m.registerMigration("v5") { try $0.execute(sql: AppDatabase.schemaV5) }
            try m.migrate(queue)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO accounts (id, login, host) VALUES (?, 'a', 'github.com')",
                               arguments: [acct.uuidString])
                try db.execute(sql: """
                    INSERT INTO repos (id, name, local_path, owner, repo, account_id, api_sync_disabled)
                    VALUES (?, 'n', '/tmp/x', 'o', 'r', ?, 1)
                    """, arguments: [repoId.uuidString, acct.uuidString])
                try db.execute(sql: "INSERT INTO pr_cache (repo_id, number, payload_json, fetched_at) VALUES (?, 1, '{}', 0)",
                               arguments: [repoId.uuidString])
            }
        }

        let db = try AppDatabase(url: url)
        let migrated = try await db.repos.find(id: repoId)
        XCTAssertEqual(migrated?.localPath, URL(fileURLWithPath: "/tmp/x"))
        XCTAssertEqual(migrated?.apiSyncDisabled, true)
        let cacheRows = try await db.dbQueue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM pr_cache") }
        XCTAssertEqual(cacheRows, 1)

        var remote = makeRepo(accountId: acct, repo: "other")
        remote.localPath = nil
        try await db.repos.insert(remote)
        // Child FKs still point at the rebuilt table: deleting cascades cleanly.
        try await db.repos.delete(id: repoId)
        let remaining = try await db.repos.all()
        XCTAssertEqual(remaining.map(\.id), [remote.id])
    }
}

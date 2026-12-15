import XCTest
@testable import Aerie

/// Mirrors the temp-DB pattern used by `AppearanceViewModelTests`: each test spins up a throwaway SQLite file and
/// exercises the real `SettingsDAO`.
@MainActor
final class AIModelViewModelTests: XCTestCase {
    private var tempURLs: [URL] = []
    private var home: URL!

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        tempURLs.append(home)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        let alt = home.appendingPathComponent(".claude-alt")
        try FileManager.default.createDirectory(at: alt, withIntermediateDirectories: true)
        try Data().write(to: alt.appendingPathComponent(".claude.json"))
    }

    override func tearDownWithError() throws {
        for url in tempURLs { try? FileManager.default.removeItem(at: url) }
        tempURLs.removeAll()
    }

    private func makeDB() throws -> AppDatabase {
        let url = URL(fileURLWithPath: NSTemporaryDirectory() + UUID().uuidString + ".sqlite")
        tempURLs.append(url)
        return try AppDatabase(url: url)
    }

    private func makeVM(_ db: AppDatabase, auth: FakeClaudeAuthClient = FakeClaudeAuthClient()) -> AIModelViewModel {
        AIModelViewModel(db: db, accounts: ClaudeAccounts(home: home), auth: auth)
    }

    func test_refresh_noStoredValue_defaultsToSonnet5() async throws {
        let vm = makeVM(try makeDB())
        await vm.refresh()
        XCTAssertEqual(vm.selected, .sonnet5)
    }

    func test_refresh_loadsPersistedModel() async throws {
        let db = try makeDB()
        try await db.settings.setString(AIModelViewModel.settingsKey, ClaudeModel.opus55.rawValue)
        let vm = makeVM(db)
        await vm.refresh()
        XCTAssertEqual(vm.selected, .opus55)
    }

    func test_refresh_unknownPersistedValue_fallsBackToDefault() async throws {
        let db = try makeDB()
        try await db.settings.setString(AIModelViewModel.settingsKey, "claude-legacy-1")
        let vm = makeVM(db)
        await vm.refresh()
        XCTAssertEqual(vm.selected, .sonnet5)
    }

    func test_setModel_updatesSelectionAndPersists() async throws {
        let db = try makeDB()
        let vm = makeVM(db)
        await vm.refresh()

        await vm.setModel(.haiku45)

        XCTAssertEqual(vm.selected, .haiku45)
        let stored = try await db.settings.getString(AIModelViewModel.settingsKey)
        XCTAssertEqual(stored, "claude-haiku-4-5-20251001")
    }

    // MARK: - Accounts

    func test_refresh_listsAccountsWithStatus_defaultSelected() async throws {
        let auth = FakeClaudeAuthClient(statuses: [
            "": ClaudeAuthStatus(loggedIn: true, email: "me@example.com", subscriptionType: "max"),
        ])
        let vm = makeVM(try makeDB(), auth: auth)
        await vm.refresh()
        XCTAssertEqual(vm.accounts.map(\.id), ["claude", "claude-alt"])
        XCTAssertEqual(vm.accounts[0].status?.email, "me@example.com")
        XCTAssertEqual(vm.accounts[1].status?.loggedIn, false)
        XCTAssertEqual(vm.selectedAccount, "claude")
    }

    func test_selectAccount_persists_andSurvivesRefresh() async throws {
        let db = try makeDB()
        let vm = makeVM(db)
        await vm.refresh()
        await vm.selectAccount("claude-alt")
        let stored = try await db.settings.getString(ClaudeAccounts.settingsKey)
        XCTAssertEqual(stored, "claude-alt")
        let again = makeVM(db)
        await again.refresh()
        XCTAssertEqual(again.selectedAccount, "claude-alt")
    }

    func test_addAccount_createsSelectsAndLogsIn() async throws {
        let auth = FakeClaudeAuthClient()
        let vm = makeVM(try makeDB(), auth: auth)
        await vm.refresh()
        await vm.addAccount()
        XCTAssertEqual(vm.selectedAccount, "claude-2")
        XCTAssertEqual(vm.loggingIn, "claude-2")
        // Wait for the fake login to finish and the list to refresh.
        for _ in 0..<100 where vm.loggingIn != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(vm.loggingIn)
        XCTAssertEqual(auth.loginEnvironments,
                       [["CLAUDE_CONFIG_DIR": home.appendingPathComponent(".claude-2").path]])
        XCTAssertEqual(vm.accounts.map(\.id), ["claude", "claude-2", "claude-alt"])
    }
}

/// Status keyed by `CLAUDE_CONFIG_DIR` ("" = default account); unknown → logged out.
final class FakeClaudeAuthClient: ClaudeAuthClient, @unchecked Sendable {
    private let lock = NSLock()
    private let statuses: [String: ClaudeAuthStatus]
    private var _loginEnvironments: [[String: String]] = []
    var loginEnvironments: [[String: String]] { lock.lock(); defer { lock.unlock() }; return _loginEnvironments }

    init(statuses: [String: ClaudeAuthStatus] = [:]) { self.statuses = statuses }

    func status(environment: [String: String]) async -> ClaudeAuthStatus? {
        statuses[environment["CLAUDE_CONFIG_DIR"] ?? ""]
            ?? ClaudeAuthStatus(loggedIn: false, email: nil, subscriptionType: nil)
    }

    func login(environment: [String: String]) async -> Bool {
        lock.lock(); _loginEnvironments.append(environment); lock.unlock()
        return true
    }
}

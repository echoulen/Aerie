import XCTest
@testable import Aerie

final class ClaudeAccountsTests: XCTestCase {
    private var home: URL!
    private var accounts: ClaudeAccounts { ClaudeAccounts(home: home) }
    private let fm = FileManager.default

    override func setUpWithError() throws {
        home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: home.appendingPathComponent(".claude/projects"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: home.appendingPathComponent(".claude/settings.json"))
        try Data("# me".utf8).write(to: home.appendingPathComponent(".claude/CLAUDE.md"))
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: home) }

    private func makeDir(_ name: String, file: String? = nil) throws {
        let dir = home.appendingPathComponent(name)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let file { try Data().write(to: dir.appendingPathComponent(file)) }
    }

    func test_list_detectsUsedOrMarkedFolders_only() throws {
        try makeDir(".claude-alt", file: ".claude.json")
        try makeDir(".claude-10", file: ".claude.json")
        try makeDir(".claude-2", file: ".vision-claude-account")
        try makeDir(".claude-backup")              // no .claude.json / marker
        try makeDir(".claudebar", file: ".claude.json")  // not an account name
        try Data().write(to: home.appendingPathComponent(".claude.json"))
        XCTAssertEqual(accounts.list().map(\.id), ["claude", "claude-2", "claude-10", "claude-alt"])
    }

    func test_create_picksNextFreeNumber_andSymlinksSharedEntries() throws {
        try makeDir(".claude-2", file: ".claude.json")
        let account = try accounts.create()
        XCTAssertEqual(account.id, "claude-3")
        XCTAssertTrue(accounts.exists("claude-3"))
        for name in ["projects", "settings.json", "CLAUDE.md"] {
            let dest = try fm.destinationOfSymbolicLink(atPath: account.path.appendingPathComponent(name).path)
            XCTAssertEqual(dest, home.appendingPathComponent(".claude/\(name)").path)
        }
        XCTAssertFalse(fm.fileExists(atPath: account.path.appendingPathComponent("skills").path))
    }

    func test_environment_andResolve() throws {
        try makeDir(".claude-alt", file: ".claude.json")
        XCTAssertEqual(accounts.environment(for: "claude"), [:])
        XCTAssertEqual(accounts.environment(for: "claude-alt"),
                       ["CLAUDE_CONFIG_DIR": home.appendingPathComponent(".claude-alt").path])
        XCTAssertEqual(accounts.environment(for: "claude-gone"), [:])
        XCTAssertEqual(accounts.resolve(stored: "claude-alt"), "claude-alt")
        XCTAssertEqual(accounts.resolve(stored: "claude-gone"), "claude")
        XCTAssertEqual(accounts.resolve(stored: "../etc"), "claude")
        XCTAssertEqual(accounts.resolve(stored: nil), "claude")
    }
}

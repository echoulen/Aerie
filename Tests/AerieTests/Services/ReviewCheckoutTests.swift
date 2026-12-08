import XCTest
@testable import Aerie

/// End-to-end against real git: a local "GitHub" (a plain repo with a
/// `refs/pull/7/head`) stands in for github.com via `url.<base>.insteadOf`,
/// injected through the runner's environment.
final class ReviewCheckoutTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("review-checkout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    @discardableResult
    private func git(_ args: [String], at dir: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git", "-C", dir.path] + args
        p.environment = SubprocessPATH.environment(extra: [
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t",
        ])
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "git \(args)")
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    /// `<scratch>/server/octo/demo.git` with `main` and a PR head at `refs/pull/7/head`.
    private func makeServer() throws -> URL {
        let repo = scratch.appendingPathComponent("server/octo/demo.git", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], at: repo)
        try "base".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try git(["add", "."], at: repo)
        try git(["commit", "-q", "-m", "base"], at: repo)
        try git(["checkout", "-q", "-b", "feature"], at: repo)
        try "from the PR".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "pr"], at: repo)
        try git(["update-ref", "refs/pull/7/head", "HEAD"], at: repo)
        try git(["checkout", "-q", "main"], at: repo)
        return repo
    }

    private func makeCheckout() -> LiveReviewCheckout {
        let server = scratch.appendingPathComponent("server", isDirectory: true)
        return LiveReviewCheckout(
            root: scratch.appendingPathComponent("clones", isDirectory: true),
            worktreeRoot: scratch.appendingPathComponent("worktrees", isDirectory: true),
            makeRunner: { env in
                LiveSubprocessRunner(extraEnvironment: env.merging([
                    "GIT_CONFIG_COUNT": "1",
                    "GIT_CONFIG_KEY_0": "url.\(server.absoluteString).insteadOf",
                    "GIT_CONFIG_VALUE_0": "https://github.com/",
                ]) { $1 })
            })
    }

    func test_prepare_clonesOnce_andChecksOutPRHead_thenReleaseRemovesWorktree() async throws {
        try makeServer()
        let checkout = makeCheckout()
        let lines = LineBox()

        let wt = try await checkout.prepare(owner: "octo", repo: "demo", number: 7, token: nil) { lines.add($0) }
        XCTAssertEqual(try String(contentsOf: wt.appendingPathComponent("a.txt"), encoding: .utf8), "from the PR")
        XCTAssertTrue(lines.all.contains { $0.hasPrefix("$ git clone") })

        await checkout.release(wt, owner: "octo", repo: "demo")
        XCTAssertFalse(FileManager.default.fileExists(atPath: wt.path))

        // Second review reuses the clone: no clone line, still the PR head.
        let again = LineBox()
        let wt2 = try await checkout.prepare(owner: "octo", repo: "demo", number: 7, token: nil) { again.add($0) }
        XCTAssertFalse(again.all.contains { $0.hasPrefix("$ git clone") })
        XCTAssertEqual(try String(contentsOf: wt2.appendingPathComponent("a.txt"), encoding: .utf8), "from the PR")
        await checkout.release(wt2, owner: "octo", repo: "demo")
        let size = await checkout.cacheSize()
        XCTAssertGreaterThan(size, 0)
    }

    func test_prepare_unknownRepo_throwsAndLeavesNoClone() async throws {
        let checkout = makeCheckout()
        do {
            _ = try await checkout.prepare(owner: "octo", repo: "missing", number: 1, token: nil) { _ in }
            XCTFail("expected a throw")
        } catch {}
        let clones = scratch.appendingPathComponent("clones/octo", isDirectory: true)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: clones.path)) ?? []
        XCTAssertEqual(left, [], "a failed clone leaves nothing behind")
    }

    func test_prune_removesUntrackedClones() async throws {
        try makeServer()
        let checkout = makeCheckout()
        let wt = try await checkout.prepare(owner: "octo", repo: "demo", number: 7, token: nil) { _ in }
        await checkout.release(wt, owner: "octo", repo: "demo")
        let dir = scratch.appendingPathComponent("clones/octo/demo")

        await checkout.prune(keeping: ["octo/demo"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
        await checkout.prune(keeping: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }
}

private final class LineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ l: String) { lock.lock(); lines.append(l); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}

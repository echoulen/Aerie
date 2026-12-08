import Foundation

/// Gives AI review a checkout of a PR's head without the user having cloned
/// the repo: one Aerie-owned partial bare clone per repo (cloned on first
/// review), plus a throwaway detached worktree at the PR head per review.
protocol ReviewCheckout: Sendable {
    /// Clones (first time) / fetches the PR head and returns a fresh worktree
    /// at it. The caller must `release` it once the review ends.
    func prepare(
        owner: String, repo: String, number: Int, token: String?,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> URL
    func release(_ worktree: URL, owner: String, repo: String) async
    /// Deletes the clones of repos no longer tracked. `keeping` holds
    /// lowercased `owner/repo` ids.
    func prune(keeping: Set<String>) async
    /// Bytes used by every clone.
    func cacheSize() async -> Int64
    /// Deletes every clone.
    func clearAll() async
}

struct ReviewCheckoutError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

actor LiveReviewCheckout: ReviewCheckout {
    /// `<root>/<owner>/<repo>` holds each bare clone.
    let root: URL
    /// Per-review worktrees live here; wiped on first use after launch so a
    /// crash mid-review can't leak them.
    let worktreeRoot: URL
    private let makeRunner: @Sendable (_ env: [String: String]) -> SubprocessRunner
    /// Per-repo tail of the clone/fetch/worktree chain, so two reviews of one
    /// repo never run git against the same clone at once.
    private var tails: [String: Task<Void, Never>] = [:]
    private var wipedWorktrees = false

    static func defaultRoot() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Aerie/clones", isDirectory: true)
    }

    init(
        root: URL = LiveReviewCheckout.defaultRoot(),
        worktreeRoot: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aerie-review", isDirectory: true),
        makeRunner: @escaping @Sendable ([String: String]) -> SubprocessRunner = {
            LiveSubprocessRunner(extraEnvironment: $0)
        }
    ) {
        self.root = root
        self.worktreeRoot = worktreeRoot
        self.makeRunner = makeRunner
    }

    func cloneDir(owner: String, repo: String) -> URL {
        root.appendingPathComponent(owner, isDirectory: true)
            .appendingPathComponent(repo, isDirectory: true)
    }

    func prepare(
        owner: String, repo: String, number: Int, token: String?,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        if !wipedWorktrees {
            wipedWorktrees = true
            try? FileManager.default.removeItem(at: worktreeRoot)
        }
        let dir = cloneDir(owner: owner, repo: repo)
        let worktree = worktreeRoot.appendingPathComponent(
            "\(owner)-\(repo)-\(number)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let git = Git(runner: makeRunner(Self.environment(token: token)))
        let worktreeRoot = self.worktreeRoot
        return try await serialized("\(owner)/\(repo)") {
            let fm = FileManager.default
            if !fm.fileExists(atPath: dir.path) {
                // Clone beside the final path and move it in on success, so a
                // failed or interrupted clone never leaves a half-made cache.
                let staging = dir.deletingLastPathComponent()
                    .appendingPathComponent(".\(repo)-\(UUID().uuidString)", isDirectory: true)
                try fm.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
                onLine("$ git clone --bare --filter=blob:none github.com/\(owner)/\(repo)")
                do {
                    try await git.run(["clone", "--bare", "--filter=blob:none",
                                       "https://github.com/\(owner)/\(repo).git", staging.path])
                    try fm.moveItem(at: staging, to: dir)
                } catch {
                    try? fm.removeItem(at: staging)
                    throw error
                }
            }
            onLine("$ git fetch origin pull/\(number)/head")
            try await git.run(["-C", dir.path, "fetch", "--no-tags", "origin",
                               "+refs/pull/\(number)/head:refs/aerie/pr/\(number)"])
            // Drop records of worktrees whose directories are gone (crash, wipe).
            try? await git.run(["-C", dir.path, "worktree", "prune"])
            try fm.createDirectory(at: worktreeRoot, withIntermediateDirectories: true)
            try await git.run(["-C", dir.path, "worktree", "add", "--detach",
                               worktree.path, "refs/aerie/pr/\(number)"])
            return worktree
        }
    }

    func release(_ worktree: URL, owner: String, repo: String) async {
        let dir = cloneDir(owner: owner, repo: repo)
        let git = Git(runner: makeRunner(Self.environment(token: nil)))
        _ = try? await serialized("\(owner)/\(repo)") {
            if (try? await git.run(["-C", dir.path, "worktree", "remove", "--force", worktree.path])) == nil {
                try? FileManager.default.removeItem(at: worktree)
                try? await git.run(["-C", dir.path, "worktree", "prune"])
            }
        }
    }

    func prune(keeping: Set<String>) async {
        let fm = FileManager.default
        for owner in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where !owner.hasPrefix(".") {
            let ownerDir = root.appendingPathComponent(owner, isDirectory: true)
            for repo in (try? fm.contentsOfDirectory(atPath: ownerDir.path)) ?? [] where !repo.hasPrefix(".") {
                let key = "\(owner)/\(repo)"
                guard !keeping.contains(key.lowercased()) else { continue }
                _ = try? await serialized(key) {
                    try? FileManager.default.removeItem(at: ownerDir.appendingPathComponent(repo, isDirectory: true))
                }
            }
        }
    }

    func cacheSize() async -> Int64 {
        let root = self.root
        return await Task.detached {
            guard let e = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
            var total: Int64 = 0
            while let url = e.nextObject() as? URL {
                total += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?
                    .totalFileAllocatedSize ?? 0)
            }
            return total
        }.value
    }

    func clearAll() async {
        // Wait for in-flight git work on every repo before deleting under it.
        for tail in tails.values { await tail.value }
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    /// `GH_TOKEN` makes `gh auth git-credential` answer as the repo's bound
    /// account; no terminal prompt (there's no TTY, it would just hang).
    private static func environment(token: String?) -> [String: String] {
        var env = ["GIT_TERMINAL_PROMPT": "0"]
        if let token { env["GH_TOKEN"] = token }
        return env
    }

    private func serialized<T: Sendable>(
        _ key: String, _ op: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let previous = tails[key]
        let task = Task { () async throws -> T in
            await previous?.value
            return try await op()
        }
        tails[key] = Task { _ = try? await task.value }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private struct Git: Sendable {
        let runner: SubprocessRunner

        /// Runs `git` with gh as the github.com credential helper (whatever the
        /// user's git config says), throwing git's stderr on a non-zero exit.
        @discardableResult
        func run(_ args: [String]) async throws -> String {
            try Task.checkCancellation()
            let auth = ["-c", "credential.https://github.com.helper=",
                        "-c", "credential.https://github.com.helper=!gh auth git-credential"]
            let (out, err, code) = try await runner.run("git", auth + args, cwd: nil)
            guard code == 0 else {
                let detail = err.trimmingCharacters(in: .whitespacesAndNewlines)
                throw ReviewCheckoutError(message: detail.isEmpty ? "git \(args.first ?? "") failed (exit \(code))" : detail)
            }
            return out
        }
    }
}

import Foundation

/// The parts of `claude auth status --json` Aerie shows.
struct ClaudeAuthStatus: Decodable, Equatable, Sendable {
    var loggedIn: Bool
    var email: String?
    var subscriptionType: String?
}

/// Talks to `claude auth …` for one account (selected via the environment
/// from `ClaudeAccounts.environment(for:)`).
protocol ClaudeAuthClient: Sendable {
    /// nil when the CLI is missing or its output can't be read.
    func status(environment: [String: String]) async -> ClaudeAuthStatus?
    /// Runs `claude auth login` (the CLI opens the browser) until it exits.
    /// Returns whether it succeeded. Cancelling the task kills the login.
    func login(environment: [String: String]) async -> Bool
}

struct LiveClaudeAuthClient: ClaudeAuthClient {
    /// The CLI waits for the browser callback; give up after this long.
    var loginTimeout: TimeInterval = 300

    func status(environment: [String: String]) async -> ClaudeAuthStatus? {
        let runner = LiveSubprocessRunner(extraEnvironment: environment)
        // The exit code isn't checked: a logged-out account may exit non-zero
        // while still printing `{"loggedIn": false, …}`.
        guard let (out, _, _) = try? await runner.run("claude", ["auth", "status", "--json"]) else { return nil }
        return try? JSONDecoder().decode(ClaudeAuthStatus.self, from: Data(out.utf8))
    }

    func login(environment: [String: String]) async -> Bool {
        let runner = LiveSubprocessRunner(extraEnvironment: environment, keepStdinOpen: true)
        let timeout = loginTimeout
        return await withTaskGroup(of: Bool?.self) { group in
            group.addTask {
                let code = try? await runner.stream("claude", ["auth", "login", "--claudeai"], cwd: nil) { _ in }
                return code == 0
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil   // timed out (or cancelled)
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? false
        }
    }
}

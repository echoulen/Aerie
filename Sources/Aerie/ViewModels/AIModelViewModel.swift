import Foundation
import Observation

/// One Claude account row in Settings → AI Model.
struct ClaudeAccountRow: Identifiable, Equatable {
    let account: ClaudeAccount
    /// nil while loading, or when `claude auth status` couldn't be read.
    var status: ClaudeAuthStatus?
    var id: String { account.id }
}

/// View model for Settings → AI Model.
///
/// Holds the Claude model and the Claude account used by AI Review. Both always
/// resolve to a concrete value — there is no "unset" state; see
/// `ClaudeModel.resolve(stored:)` / `ClaudeAccounts.resolve(stored:)`.
/// Persisted via `SettingsDAO` under `ai.model` / `ai.claudeAccount`.
@MainActor
@Observable
final class AIModelViewModel {
    static let settingsKey = "ai.model"

    private(set) var selected: ClaudeModel = .default
    private(set) var accounts: [ClaudeAccountRow] = []
    private(set) var selectedAccount: String = ClaudeAccounts.defaultID
    /// The account whose `claude auth login` is running, if any.
    private(set) var loggingIn: String?
    private(set) var accountError: String?

    private let db: AppDatabase
    private let claudeAccounts: ClaudeAccounts
    private let auth: ClaudeAuthClient
    private var loginTask: Task<Void, Never>?

    init(db: AppDatabase, accounts: ClaudeAccounts = .live, auth: ClaudeAuthClient = LiveClaudeAuthClient()) {
        self.db = db
        self.claudeAccounts = accounts
        self.auth = auth
    }

    /// Loads the persisted model (retired models map to their successor; an
    /// absent or unrecognised value falls back to `ClaudeModel.default`) and
    /// the account list with each account's login status.
    func refresh() async {
        let stored = (try? await db.settings.getString(Self.settingsKey)) ?? nil
        selected = ClaudeModel.resolve(stored: stored)
        await refreshAccounts()
    }

    /// Selects a model and persists it immediately (no debounce — this is a
    /// discrete picker choice, not free text).
    func setModel(_ model: ClaudeModel) async {
        selected = model
        try? await db.settings.setString(Self.settingsKey, model.rawValue)
    }

    func selectAccount(_ id: String) async {
        selectedAccount = id
        try? await db.settings.setString(ClaudeAccounts.settingsKey, id)
    }

    /// Creates `~/.claude-N`, selects it, and starts its login.
    func addAccount() async {
        accountError = nil
        do {
            let account = try claudeAccounts.create()
            accounts.append(ClaudeAccountRow(account: account, status: nil))
            await selectAccount(account.id)
            login(account.id)
        } catch {
            accountError = "無法建立帳號資料夾:\(error.localizedDescription)"
        }
    }

    /// Runs `claude auth login` for `id`; the CLI opens the browser.
    func login(_ id: String) {
        loginTask?.cancel()
        accountError = nil
        loggingIn = id
        let env = claudeAccounts.environment(for: id)
        let auth = self.auth
        loginTask = Task {
            let ok = await auth.login(environment: env)
            guard !Task.isCancelled else { return }
            loggingIn = nil
            if !ok { accountError = "登入沒有完成。" }
            await refreshAccounts()
        }
    }

    func cancelLogin() {
        loginTask?.cancel()
        loginTask = nil
        loggingIn = nil
    }

    private func refreshAccounts() async {
        let list = claudeAccounts.list()
        let stored = (try? await db.settings.getString(ClaudeAccounts.settingsKey)) ?? nil
        selectedAccount = claudeAccounts.resolve(stored: stored)
        // Keep known statuses while the new ones load.
        let previous = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.status) })
        accounts = list.map { ClaudeAccountRow(account: $0, status: previous[$0.id] ?? nil) }

        let auth = self.auth, claudeAccounts = self.claudeAccounts
        let statuses = await withTaskGroup(of: (String, ClaudeAuthStatus?).self) { group in
            for account in list {
                let env = claudeAccounts.environment(for: account.id)
                group.addTask { (account.id, await auth.status(environment: env)) }
            }
            var result: [String: ClaudeAuthStatus?] = [:]
            for await (id, status) in group { result[id] = status }
            return result
        }
        accounts = list.map { ClaudeAccountRow(account: $0, status: statuses[$0.id] ?? nil) }
    }
}

import Foundation

/// A Claude account = one Claude Code config directory in the home folder.
///
/// Same convention as vision-claude / Bottega, so accounts made by any of them
/// show up everywhere:
/// - `~/.claude` is the default account (id `claude`); the rest are
///   `~/.claude-<name>` / `~/.claude_<name>` (id = folder name without the dot).
/// - The CLI is pointed at an account with `CLAUDE_CONFIG_DIR`; credentials and
///   `.claude.json` stay per account.
/// - A matching folder is only an account if the CLI has used it
///   (`.claude.json`) or a tool created it (marker file) — so backups like
///   `~/.claude-backup` aren't listed.
struct ClaudeAccount: Identifiable, Hashable, Sendable {
    let id: String
    let path: URL
    var isDefault: Bool { id == ClaudeAccounts.defaultID }
    /// `~/.claude-alt` style label.
    var displayPath: String { "~/.\(id)" }
}

struct ClaudeAccounts: Sendable {
    static let defaultID = "claude"
    /// Settings key for the account AI Review runs as.
    static let settingsKey = "ai.claudeAccount"
    static let live = ClaudeAccounts(home: URL(fileURLWithPath: NSHomeDirectory()))

    /// Marker Aerie writes into folders it creates; vision-claude's marker is
    /// accepted too.
    private static let markers = [".aerie-account", ".vision-claude-account"]
    /// Entries of `~/.claude` symlinked into a new account so it keeps the
    /// user's conversations, settings and extensions. Credentials, account
    /// state and caches are never shared. Top-level `*.md` files are shared too.
    private static let sharedEntries = [
        "projects", "file-history", "todos", "plans",
        "settings.json", "skills", "agents", "commands", "plugins", "hooks", "output-styles",
    ]

    let home: URL

    static func isValidID(_ id: String) -> Bool {
        id.range(of: #"^claude(?:[-_][A-Za-z0-9._-]+)?$"#, options: .regularExpression) != nil
    }

    func path(for id: String) -> URL {
        home.appendingPathComponent(".\(id)", isDirectory: true)
    }

    func exists(_ id: String) -> Bool {
        guard Self.isValidID(id) else { return false }
        if id == Self.defaultID { return true }
        let dir = path(for: id)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        return (Self.markers + [".claude.json"]).contains {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
    }

    /// Default account first, then the rest in natural order.
    func list() -> [ClaudeAccount] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        let others = names
            .filter { $0.hasPrefix(".") }
            .map { String($0.dropFirst()) }
            .filter { $0 != Self.defaultID && exists($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return ([Self.defaultID] + others).map { ClaudeAccount(id: $0, path: path(for: $0)) }
    }

    /// The stored account if it still exists, else the default account.
    func resolve(stored: String?) -> String {
        guard let stored, exists(stored) else { return Self.defaultID }
        return stored
    }

    /// Environment that points the `claude` CLI at `id` (empty for the default).
    func environment(for id: String) -> [String: String] {
        guard id != Self.defaultID, exists(id) else { return [:] }
        return ["CLAUDE_CONFIG_DIR": path(for: id).path]
    }

    /// Creates the next free `~/.claude-N` (N ≥ 2) with the shared entries
    /// symlinked back to `~/.claude`. Not logged in yet.
    func create() throws -> ClaudeAccount {
        let fm = FileManager.default
        var n = 2
        while fm.fileExists(atPath: path(for: "\(Self.defaultID)-\(n)").path) { n += 1 }
        let id = "\(Self.defaultID)-\(n)"
        let dir = path(for: id)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let defaultDir = path(for: Self.defaultID)
        let mdFiles = ((try? fm.contentsOfDirectory(atPath: defaultDir.path)) ?? []).filter { $0.hasSuffix(".md") }
        for name in Set(Self.sharedEntries + mdFiles) {
            let source = defaultDir.appendingPathComponent(name)
            guard fm.fileExists(atPath: source.path) else { continue }
            try fm.createSymbolicLink(at: dir.appendingPathComponent(name), withDestinationURL: source)
        }
        try Data("Managed by Aerie: shared entries are symlinked to ~/.claude\n".utf8)
            .write(to: dir.appendingPathComponent(Self.markers[0]))
        return ClaudeAccount(id: id, path: dir)
    }
}

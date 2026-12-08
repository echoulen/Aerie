import Foundation

/// The single GitHub-fetch capability `PRSyncService` needs. Extracted as a
/// narrow protocol so tests can supply an in-memory fetcher without standing up
/// the full `MultiAccountAPI` actor. `MultiAccountAPI` conforms below.
protocol PRFetching: Sendable {
    /// Fetches the repo's open PRs using exactly `accountId`'s token.
    func listOpenPRs(
        owner: String,
        repo: String,
        repoId: UUID,
        accountId: UUID
    ) async throws -> MultiAccountAPIResult<[PullRequest]>
}

extension MultiAccountAPI: PRFetching {}

/// The PR fetch → cache orchestration that sits between the `PollingScheduler`
/// and the persistence layer — the piece that was previously a no-op stub, so
/// the PRs tab always showed 0 (see issue #29).
///
/// Given a repoId it loads the `Repository`, fetches its open PRs with the
/// repo's **bound** account (`primaryAccountId`) — precise, one API call, and it
/// sidesteps the cross-account fallback path — writes them into `pr_cache`, and
/// fires `onChange` so the view layer can re-project.
///
/// Errors are deliberately swallowed (logged, not thrown): a single repo's
/// failure must not crash a polling tick or block the other repos in the same
/// tick. On failure the existing cache is left untouched and `onChange` does not
/// fire (nothing changed).
actor PRSyncService {
    private let db: AppDatabase
    private let api: PRFetching
    private let git: any GitService
    private let onChange: @Sendable () async -> Void
    private let resyncDelay: Duration

    /// Pending follow-up sync per repo (see `scheduleResync`).
    private var resyncTasks: [UUID: Task<Void, Never>] = [:]
    /// Follow-ups spent on the repo's current run of `UNKNOWN` rows.
    private var unknownResyncs: [UUID: Int] = [:]

    private static let maxUnknownResyncs = 3

    init(
        db: AppDatabase,
        api: PRFetching,
        git: any GitService,
        onChange: @escaping @Sendable () async -> Void = {},
        resyncDelay: Duration = .seconds(5)
    ) {
        self.resyncDelay = resyncDelay
        self.db = db
        self.api = api
        self.git = git
        self.onChange = onChange
    }

    /// Syncs a single repo. Safe to call from a polling tick — never throws.
    func sync(repoId: UUID) async {
        do {
            guard let repo = try await db.repos.find(id: repoId) else { return }
            guard !repo.apiSyncDisabled else { return }
            let result = try await api.listOpenPRs(
                owner: repo.githubOwner,
                repo: repo.githubRepo,
                repoId: repo.id,
                accountId: repo.primaryAccountId
            )
            try await db.prCache.upsert(result.value, for: repo.id)

            // Resolve and cache each PR's local checkout state so the PRs tab
            // can render dirty/ahead/behind (or "exists locally") instead of a
            // permanent muted "Not checked out locally". Best-effort per PR: a
            // single branch's git failure must not drop the rest of the repo's
            // local-state refresh, nor block the `onChange` re-projection below.
            // A repo added by `owner/repo` has no checkout to inspect.
            for pr in repo.localPath == nil ? [] : result.value {
                do {
                    let localState = try await git.prLocalState(
                        repoAt: repo.localPath!,
                        prId: pr.id,
                        sourceBranch: pr.sourceBranch
                    )
                    try await db.prLocalStateCache.upsert(localState, repoId: repo.id)
                } catch {
                    NSLog("PRSyncService: prLocalState failed for PR \(pr.id): \(error)")
                }
            }

            await onChange()
            resyncIfMergeStateUnknown(result.value, repoId: repoId)
        } catch {
            // Swallow — one repo's failure shouldn't abort the tick. The stale
            // cache (if any) stays put; the next tick retries.
            NSLog("PRSyncService: sync failed for repo \(repoId): \(error)")
        }
    }

    /// Syncs the repo again shortly, without waiting for the next poll. For when
    /// its PRs' merge state is known to be in flux: right after a merge moves
    /// the base, GitHub can still report siblings as CLEAN, which would keep
    /// their Merge keys lit on an answer that's about to change.
    func scheduleResync(repoId: UUID) {
        guard resyncTasks[repoId] == nil else { return }
        let delay = resyncDelay
        resyncTasks[repoId] = Task {
            try? await Task.sleep(for: delay)
            await self.runResync(repoId: repoId)
        }
    }

    private func runResync(repoId: UUID) async {
        resyncTasks[repoId] = nil
        await sync(repoId: repoId)
    }

    /// `UNKNOWN` resolves within seconds, but only a later read shows it, so
    /// follow up rather than leave the row undecided until the next poll.
    /// Capped so a PR GitHub never resolves falls back to the poll cadence.
    private func resyncIfMergeStateUnknown(_ prs: [PullRequest], repoId: UUID) {
        guard prs.contains(where: { $0.mergeStateStatus == "UNKNOWN" }) else {
            unknownResyncs[repoId] = nil
            return
        }
        let spent = unknownResyncs[repoId, default: 0]
        guard spent < Self.maxUnknownResyncs, resyncTasks[repoId] == nil else { return }
        unknownResyncs[repoId] = spent + 1
        scheduleResync(repoId: repoId)
    }

    /// Syncs every non-hidden repo, in order. Used for the initial fetch on
    /// launch; the scheduler drives subsequent per-repo ticks.
    func syncAll() async {
        let repos = (try? await db.repos.all()) ?? []
        for repo in repos where !repo.hidden {
            await sync(repoId: repo.id)
        }
    }
}

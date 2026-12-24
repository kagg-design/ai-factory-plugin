# Targeted workers, full local publication checks, asynchronous CI

The default verification policy is:

1. Workers add regression coverage and run targeted tests plus relevant lint or
   static analysis. Before reporting the final commit, they use native sync
   under the verify lease, release that lease, and rerun targeted checks on the
   synchronized commit. Explicit repository/operator requirements and concrete
   cross-cutting risks can still require a full suite under the verify lease.
2. `go` validates the exact approved commit and runs the configured full local
   integration checks. Release candidate checks remain enabled and run alongside
   integration checks when a production branch is configured. Failed local
   checks still prevent pushes. No review, SHA, database-isolation, or lease
   guard is removed.
3. After accepted pushes, GitHub Actions runs normally. Factory records each
   exact published candidate SHA and branch in `publication-ci.json` under the
   selected private project runtime. This journal survives task cleanup/archive.
   CI does not hold the test lane or delay the next task until it finishes.

`Factory tests` runs the full Windows suite for the Factory plugin on pull
requests and pushes to `main`. The push event lets the existing observer match
both `Factory tests` and `Public mirror` to the same registered SHA. A successful
mirror does not clear a suite failure. Follow the failed run link in
`factory ci` and download the failed job's `factory-test-results-runtime`,
`factory-test-results-a` or `factory-test-results-b` artifact for logs and a JSON summary.
Workers and reviewers list their targeted checks and report "full suite deferred to CI"
unless their task explicitly requires the full local run.

`done` continues to mean that local publication and cleanup finished, not that
CI passed or deployment completed. Worker notes must describe actual targeted
coverage rather than imply a full-suite pass.

## Observation and failures

`factory status` shows a compact CI section; `factory ci` shows recent entries,
their published SHAs, branches, task titles, last observation, and run URLs.
The native scheduler's regular reconciliation and `factory wait` perform
rate-limited snapshots. There is no additional daemon and no `gh run watch`.
GitHub reads run outside task-state/journal write locks. Each `gh` call has a
15-second timeout by default, within a 20-second poll budget. Due entries are
ordered by their last observation, so a slow call cannot permanently starve
other publications. Private `ciMonitoring` config can set `apiTimeoutSeconds`,
`pollBudgetSeconds`, and `maxObservationAttempts` (default 5). Values are
bounded to 1–60, 1–60, and 1–20 respectively.

The observer uses [GitHub's workflow-runs API](https://docs.github.com/en/rest/actions/workflow-runs)
through the locally authenticated `gh` executable. It requires Actions read
access. It filters by repository, exact SHA, branch, and `push` event, including
deployment workflows triggered by that push. Local and non-GitHub remotes are
not monitored. No run is created, cancelled, rerun, or otherwise changed.

Pending/running or not-yet-visible CI does **not** block publication. Known
`failure`, `timed_out`, `action_required`, or `startup_failure` outcomes block
further pushes and leave not-yet-started approvals queued. Workers can continue.
The gate is checked before candidate preparation and again before each push;
it is not an atomic guarantee against a remote failure occurring after the
last snapshot. CI failures trigger the existing attention journal once per
unchanged issue, including when the associated task has already been cleaned.

A successful rerun of the same failed run, on that exact SHA, clears its
failure. A different SHA/workflow success, a pending/cancelled rerun, or an API
error cannot clear known red evidence. Older API attempts cannot roll back
the recorded attempt or reuse an acknowledgement of an earlier failure.
An entirely skipped or neutral completed run set has status `skipped` and
does not request attention. When at least one workflow succeeds and its only
companions are skipped or neutral, the aggregate passes. Detail output retains
the run conclusions. Cancelled runs remain unverified. A passed workflow is not
a claim that every optional job/test ran.

Private `ciMonitoring.requireSuccessfulRunOn` defaults to `null`. Completed
skipped/neutral workflows are quiet. A SHA with no visible push runs stays
pending through the seven-day observation window. Once the window closes,
Factory marks it `skipped` if the last poll returned a complete, error-free
empty snapshot and there are no recorded runs or failures. This can happen
when a push starts workflows only for its tip. `factory ci` shows the reason
and keeps the original SHA and last check time. Each SHA keeps its own result.

To declare branches that require a successful run, set an array of branch names
or PowerShell wildcard patterns, for example:

```json
"ciMonitoring": {
  "enabled": true,
  "requireSuccessfulRunOn": ["master", "release/*"]
}
```

With this policy, develop has no required CI: an empty complete snapshot or
skipped/neutral-only set is `skipped`. On master and release branches, a
skipped/neutral-only set is `unverified`; no visible run remains pending.
An empty array declares no required CI on any branch. Running workflows still
remain pending, and known failures still block publication on every branch.
This setting describes Actions verification; it does not verify external
deployments made by other services.

Authentication errors and timeouts leave a new entry
pending until the configured attempt limit, then mark it unverified. Truncated
snapshots (more than 100 matching runs), missing known runs, or stale attempts
remain unverified and visible. These conditions do not create
a new failure block, but preserve existing ones. An unreadable/corrupt journal
blocks publications instead of resetting history.

An unverified outcome produces one attention edge per published repository,
branch, and SHA during the seven-day observation window. After a bridge or
default-wait delivery it stays visible in CI status but is excluded from the
default wait and subsequent bridge delivery. Repeated timeout messages and a
temporary pending/unknown outcome do not wake the orchestrator again. A new
failed run attempt or a new published SHA can produce a new edge. The durable
CI identity ledger survives attention-history trimming. A missing, unreadable,
or empty CI journal preserves the prior active CI keys; recovery cannot turn
the same evidence into a fresh batch. An unreadable journal still blocks pushes.

Snapshots are at most every 30 seconds per unresolved entry; successful or
otherwise terminal unverified entries are checked every five minutes. Monitoring
covers the last seven days; unacknowledged failures are retained and polled
beyond that window. History is not automatically deleted. Runs started/rerun
outside that window on an already successful SHA are not monitored.

## Explicit recovery

Inspect the failing run first. A successful rerun clears the block automatically.
If the operator decides to proceed despite the failure (for example, to publish
a repair), use the **published candidate SHA shown by `factory ci`**, not the
worker SHA:

```powershell
factory ci acknowledge <full-published-sha> "Failure investigated; authorize publication of the repair"
```

This audits the operator's reason and accepts only the currently recorded failed
run attempts for that SHA. It does not change the workflow or label CI green.
A new failed attempt blocks again. It is not a general bypass of local tests,
review, or publication validation. The orchestrator must not acknowledge a
failure without explicit operator authorization. Other known failures remain
blocking; an acknowledged failure is still displayed as failed.

If CI becomes red during local candidate checks, approval is preserved but the
checks may run again when the gate opens. If development was already pushed
before a failure blocks production, Factory retains a partial-publication
blocker for explicit review/recovery; it does not pretend nothing was pushed.

## Rollout

No task-state schema migration or runtime move is needed. Old configs default
to monitoring future GitHub publications. `ciMonitoring.enabled: false` opts
out of registering new pushes, but does not erase existing evidence or bypass
known failures. Previously published tasks are not automatically backfilled.
The same rules apply to existing journals. Eligible pending entries with no
runs and error-free unverified entries with only completed skipped or neutral
runs become `skipped` unless their branch explicitly requires success. Status
and attention reflect the change immediately. The next CI synchronization
saves it once, including for entries older than seven days.
No operator journal edits or additional GitHub calls are needed for migration.

Existing native schedulers load the updated reconciliation and integration
scripts on subsequent calls, so no restart is required for those paths. Already
running integration processes finish using their loaded code. New worker
sessions receive the targeted policy; already-running workers may retain the
old instructions. Reload/restart an idle orchestrator when convenient to refresh
its protocol; do not interrupt active work merely to change test policy.

Review existing `workerRequiredChecks` before rollout. A private instruction
explicitly requiring every worker to run a full suite remains authoritative;
the plugin does not silently rewrite it. Replace that instruction with targeted
coverage when opting that project into this policy. Preserve any required full
suite command/process limit for explicitly requested or risk-justified runs,
and leave `integrationTestCommands` / `releaseTestCommands` unchanged.

Synthetic checks: `pwsh -NoProfile -File tests/publication-ci.tests.ps1`.
Native local Git publication/CI-gate E2E:
`pwsh -NoProfile -File tests/publication-ci-pipeline.tests.ps1`.

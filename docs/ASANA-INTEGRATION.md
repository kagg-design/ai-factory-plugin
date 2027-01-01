# Factory and Asana

The optional integration uses an operator-configured Asana board.
The legacy automatic board poller and rock launcher use a personal access token
through the Asana API. The direct ROCK mode instead uses local events and the
coordinator's existing authorized Asana capability.

Ordinary `factory add` sources do not enter the legacy worker-comment protocol.
After native successful completion, `source-completion` wakes the existing
factory orchestrator. It completes the original card through its authorized
Asana access and records actual readback with `factory source confirm`.
No extra publisher, chat timer or machine comment is required. ROCK-owned task
completion stays with the shared coordinator.

## Factory setup

1. Set `FACTORY_ASANA_TOKEN` for the Windows account that runs the factory.
   Keep the token out of files, logs, and comments.
2. Run `factory config path` for the target repository. Set the Asana workspace,
   project, field and section IDs, plus `asana.operatorGid` for comment-based
   merge approval. Configure the factory's `autopilot` routing; leave
   `autopilot.enabled` false until the dry run below shows the expected tickets. Set `asana.enabled` to `true` and `launcher.path` to the
   absolute path of `rock-cycle.ps1`.
   The shipped default is disabled until setup is complete.
3. Preview pickup decisions without writing local state, events or Asana:

   ```powershell
   pwsh -NoProfile -File scripts\asana-poller.ps1 -Repository C:\path\to\your-app -DryRun
   ```

The Factory field is retired for intake: no code path reads or sets
Factory = Ready, and a queued task is never projected as Ready. Direct ROCK
still writes the Factory field for its owned tasks, but only Taken, Question,
Done and Failed.
Board intake is **autopilot pickup**, off until a factory sets
`autopilot.enabled` (see
[PROJECT-CONFIG.md](dev/PROJECT-CONFIG.md#autopilot-intake)). While the factory
is active and pickup is on, the scheduler polls every `poll.intervalMinutes`
(five by default); with pickup off it starts no poll at all.
The poll lists the board's open tickets from the cutoff on, with no Factory
field filter. The cutoff is the later of `autopilot.createdAfter` and the start
of the current pickup period: tickets created before pickup was enabled, or
while it was off, are not picked up automatically. A paused factory does not
poll; tickets created while it was paused with pickup on are picked up when it
is unpaused. A skipped, unrouted or conflict decision is evaluated again when
its routing inputs (any factory's autopilot routing settings) or the ticket's
own inputs (sections, type, product, assignee, `Repo:` header) change. A
section move does not change Asana's `modified_at`, so it is not used.

Each ticket is routed to the owning factory's repository, and every factory
computes the same route:

- A first-line `Repo: owner/name` header names the registered factory whose
  repo is `<name>`. That factory accepts it when its `autopilot.headerRouting`
  is on and the owner matches its known slug (any owner when none is known);
  an accepted header wins. A sibling factory knows its slug from its own
  `repo` or publishes its Git remote slug at each poll; one that has not
  published it yet (paused, Asana off, or not polled since the update that
  added slug publishing) accepts any owner in the other factories' views
  until it polls. Its first poll changes the routing fingerprint, so a
  skipped, unrouted or conflict ticket decided meanwhile is evaluated again
  then. An unknown repo, a wrong owner or a factory that
  refuses headers makes the header fall back to the product; with no product
  route the ticket is unrouted (`invalid-header-...`, `header-owner-mismatch`
  or `header-routing-off`).
- Otherwise the ticket's product field (`autopilot.productField`) must have
  exactly one value, listed in one factory's `autopilot.products`.
- Tickets of another factory are left alone. If two factories with pickup on,
  on the same board, both match, none picks the ticket up. While a sibling
  factory's files cannot be read, a ticket this factory would pick up is an
  `intake.conflict` (`factory-unreadable`) instead.

Before pickup, Service Requests (the `Type` field), tickets in the Hold Off On
and audit-feed sections (`autopilot.skipSections`), tickets assigned to someone
other than the factory owner and, when `autopilot.allowedCreators` is set,
tickets by another creator are skipped. An unknown or ambiguous product with
no valid header is not picked up, and neither is a valid header for a factory
that does not pick up on this board (`header-target-not-enabled`). Each
skipped, unrouted or conflicting ticket gets one `intake.skipped`,
`intake.unrouted` or `intake.conflict` event in the factory's event log
([FACTORY-EVENT-LOG.md](dev/FACTORY-EVENT-LOG.md)), so it stays visible.

A pickup re-reads the ticket, posts one board marker
`PICKED UP (factory): repo <repo>, factory <id>, routed by ...` saying the
factory has claimed it, reads the stories back, queues the ticket as a native
task and writes one `intake.picked-up` event. The marker names only the repo,
a short factory id (a hash of the project key) and the route: no paths, tokens
or local details. When two factories claim a ticket at once, the earliest
marker wins; the other records `intake.conflict` (`lost-race`, or
`picked-up-elsewhere` when the marker was already there) and does not queue
it. The loser's own marker stays on the ticket, so a lost race leaves a second
"claimed" marker; the earliest one names the factory that has the ticket. The
factory id derives from the project key: a rebind changes it, so a ticket that
was mid-pickup during a rebind reads its old marker as another factory's and
ends as `picked-up-elsewhere`; add such a ticket by hand. At most
`poll.maxParallelWorkers` picked-up tasks are open at once. Pickup is
idempotent across retries, restarts and repeated polls: the local ledger
`<projectData>/autopilot-intake.json`, the marker read back from the board and
a deterministic event ID each prevent a second marker or event. A ticket
Factory can never queue (an empty or over-long title, a brief over 50,000
characters, or a header route whose repo is not this factory's) is refused
before the marker is posted: one terminal `intake.failed` event with a fixed
reason and no marker. A failure after the marker leaves the ticket claimed on
the board with nothing queued: a transient enqueue failure is retried at most
five times, then ends as `intake.failed` (`enqueue-retries-exhausted`), and a
refusal by the queue itself ends at once. `factory status` shows failed
pickups on a `board intake` line, `factory doctor` as the
`boardIntakeFailures` warning and `factory status --json` as
`boardIntake.failedPickups`: the count, how many are claimed, and the latest
ticket ids, never ticket text. Add such a ticket by hand or close it; once
added it no longer counts, and once closed the next poll records `closedAt` on
its ledger entry and it no longer counts either. Its outcome stays `failed`:
it is never evaluated or picked up again, and closing it writes nothing to the
board or the event log. A ticket already added by hand is never picked up,
even after it is rejected.

A factory with `asana.enabled` and pickup off has no board intake: the poll
does not run, and `factory status` and `factory doctor` say so. Tickets that
are Factory = Ready today are older than the cutoff and must be added by hand.

Picked-up tasks follow the ordinary native flow: plan-free automatic start
(or the plan stop with `autopilot.pickupStartMode: "interactive"`), review, GO
and publication, then `source-completion` closes the card. They do
not use the legacy Taken/Question/Done/Failed comment protocol. Automatic GO
applies only through `orchestrator.autoGoApprovedReviews` (off by default),
with `resources/my-call-policy.json` as the only MY CALL definition: a
`humanCall.required = true` review always waits for the operator.

Manual `factory add <asana-link>` and `--file` intake still use the `Repo:`
header or `defaultRepo` and refuse another repo unless `--force` is explicit.
`--force` also accepts a task without either, as autopilot does for a ticket
it routed by product; a header route to this factory needs no override. The
legacy transport keeps only runs it already owns (Factory = Taken or
Question), and a new run refuses a ticket such a run still holds.

Trust: any ticket author can start an unattended worker whose brief is the
ticket text. Review, MY CALL and the default-off auto-GO protect the merge,
not the run. `autopilot.allowedCreators`, `autopilot.headerRouting` and
`autopilot.pickupStartMode` narrow that when pickup is enabled.

## Quality gates

Repository profiles under `repos` configure `securityCommand` and optional
`securityPresentWhen`. For example, a PHP project can run `composer security`
when `composer.json` defines `scripts.security`; another repository can omit
the security command.
Workers run `securityScript` after tests. The native pipeline independently
checks the worker worktree before constructing candidates and after candidate
tests, before publishing. Nonzero security exits set Failed and retain the
worktree. Missing commands are skipped with `Security: command not present yet`;
unconfigured repositories report `Security: not configured for this repo`.
DONE includes the final task HEAD and the recorded security outcome.

A skip and a pass both exit with zero. `security-check.ps1 -Json` prints the
saved outcome instead of the `Security:` line:

```json
{"version":1,"taskId":"...","security":{"status":"skipped","reason":"not-configured","summary":"not configured for this repo","exitCode":0,"commit":"...","attempt":1,"checkedAt":"..."}}
```

`status` is `passed`, `failed` or `skipped`. `reason` is `scan-passed`,
`scan-failed`, `not-configured` or `command-not-present`. The outcome counts
only for the recorded commit and attempt, so a retry, sync or rework makes it
stale. A scan of uncommitted files and older records without these fields are
shown as unbound; they stay readable but certify nothing. Inspection, review
evidence, direct approval and the production report use this record. A
worker's own row for `security-check.ps1` is shown as a claim and never counts
as a passed check. The same holds for any row whose command or name mentions
`security-check.ps1` or the word `securityScript`, for example a piped or
wrapped run; inspection marks it `no pass credit`. A path in a plainly named
folder other than `scripts`, such as `tests/security-check.ps1`, is the
repository's own file and keeps its result.
A failed worker row always counts as a failed check, and so does a row whose
status is not `passed`, `skipped` or `failed`, such as `deferred`.

A failed record blocks `go --direct` and sync finalize until a newer scan of
the delivered commit replaces it, even when it is stale or unbound. To clear it,
fix the finding, commit it in the worker worktree, and run the check again. A
rework does this as part of its checks.
To rescan the current commit by hand:

```powershell
pwsh -NoProfile -File scripts/security-check.ps1 -Repository <repository> -TaskId <id>
```

A pass or an optional skip removes the block only when the scan is tied to a
commit, which requires a clean worktree. A file marked assume-unchanged or
skip-worktree makes the worktree unclean; an ignored file does not. An unbound
pass or skip is saved with `unresolvedFailure: true` and keeps the block: the
commit may still contain the finding. One tied to another commit, such as the
base or the commit before a sync, is saved with `clearedFailure: true` and
keeps the block as well. During rework it counts until the new result is
accepted; if that result has another commit, scan again.

Security commands must mask secrets and prefix summary lines with `Security:`,
`Summary:` or `[security-summary]`. Only these lines enter Factory state and
Asana; raw scanner output is never written to a Factory log. Workers must ask
`QUESTION (factory):` before baselining or suppressing a finding. They must emit
a new result after any synchronization or added commit. Sync finalize records
the final rebased HEAD.

`Merge gate: ask operator before merging` (or a single-word approver name in
place of `operator`) requires an additional confirmation for
the exact SHA when `go` was automatic or the approval source is unknown. Manual
`go`, including direct approval, authorizes merge of that same SHA after native
checks pass. Otherwise Factory posts `MERGE GATE
(factory): ready to merge ...`, then waits. The operator can comment `/merge` on
Asana when `asana.operatorGid` matches the comment author, or run `factory
merge <id> --yes`. Factory records `Operator confirmed (terminal|comment)`
on Asana before merging. Tagged comments never count as operator approval.
Changing the SHA invalidates its confirmation. Status and native attention
show this as a human decision; orchestration must never supply `--yes` itself.

`stallHours` defaults to 2. Session/transcript/event activity, rather than poll
heartbeats, controls the stall deadline. Stalled workers become Failed with
`stalled, no activity since ...`; their exact session is stopped outside the
state lock, retaining the checkout, branch and transcript for inspection.

Copied `.env*` files blank `blankEnvKeys`: `ASANA_ACCESS_TOKEN`, `ACCESS_*`,
`BILLING_*`, `GITHUB_APP_*`, `*_KEY_FILE`, `*_TOKEN`, `*_SECRET`, and
`*_API_KEY` by default. `APP_KEY` and `DB_*` remain intact. Logs contain blanked
key names only. This applies to worker, hook-created and pipeline worktrees.

## Metrics

```powershell
.\factory-metrics.ps1 -Repository C:\path\to\your-app -DryRun
.\factory-metrics.ps1 -Repository C:\path\to\your-app -Since 2026-10-12 -Until 2026-10-19T10:05:00Z -Post
.\install-factory-metrics-task.ps1 -Repository C:\path\to\your-app
```

`factory-metrics.ps1` no longer reads Asana. Since the Factory field was
retired it reads the factory event log only: no Factory field, Asana search,
stories or TAKEN/DONE/QUESTION/FAILED comments, and `metricsSeeds` and
`metricsReporterNames` are not read. The measures, the fixed baseline and
the gaps are described in [FACTORY-METRICS.md](dev/FACTORY-METRICS.md); the
console shows the same report at `#/metrics`. The event log has no
escaped-defect signal, so escaped defects are reported as not recorded.

The installer registers Monday 09:00 local with `-Post`, using the current
PowerShell 7.6+ executable and the logged-in user's environment. `-Post`
appends one row to `metrics/event-log/weekly.csv` under the factory's private
state directory and, when the factory config sets `metricsTaskGid`, posts the
summary as one `[factory-metrics]` comment there; the shipped
`metricsTaskGid` is empty. Without `-Post`, `latest.md` and `latest.json` are
refreshed without a weekly row or comment. `-DryRun` only prints, including
when combined with `-Post`: no files, initialization, state or Asana writes.
Both scripts are deterministic PowerShell with no AI calls.

The factory starts one rock launcher after Question, Done, or Failed. The
launcher chooses orchestrators from the task's Asana dependents. Factory
comments begin with `TAKEN (factory):`, `QUESTION (factory):`,
`DONE (factory):`, or `FAILED (factory):`. Orchestrator comments identify
their speaker with a tag such as `[alpha-orchestrator]`. Answers begin
with the corresponding tag, for example `ANSWER (alpha-orchestrator):`.
Use letters, digits, dots, underscores or hyphens in the name.
An untagged comment is an operator answer
only when its Asana author matches `asana.operatorGid`. Unverified comments
remain informational. When answers conflict, the verified operator's answer
takes precedence.

Questions resume only after Factory returns to Taken and every subsequent
comment is passed to the worker. After 24 hours, the terminal fallback posts
`ANSWER (operator via terminal):`. Done is reported only after the native
publication pipeline reaches done.

## Rock launcher setup

The opt-in local transport uses browser source snapshots and typed local
results instead of Asana machine comments. Configure it with the shipped
`rock-cycle.example.json` template and `factory rock` commands.
Both modes ship disabled; the legacy setup below is opt-in.

1. Copy `rock-cycle.example.json` to ignored `rock-cycle.json`, then set
   `operatorGid`, the orchestrator names and epic GIDs, and each `repoPath`
   and `extraDirs` for the local checkouts.
   Several orchestrators may share the same checkout because this launcher
   runs their Claude processes sequentially. Its global mutex also prevents
   separate launcher processes from overlapping.
2. Confirm `claude mcp list` shows Asana connected. For the connected
   `claude.ai Asana` server, tool names begin `mcp__claude_ai_Asana__`.
   Check a
   non-interactive call with
   `claude -p "read my Asana epic" --allowedTools mcp__claude_ai_Asana__get_task`.
   Claude Code must already be logged in.
3. Preview all decisions, or one configured orchestrator:

   ```powershell
   pwsh -NoProfile -File .\rock-cycle.ps1 -DryRun
   pwsh -NoProfile -File .\rock-cycle.ps1 -Epic YOUR_NAME -DryRun
   ```

   `-EpicGid <gid>` remains accepted as a compatibility alias for a
   configured epic. `-Task <gid>` looks up that task's Asana dependents and
   selects every configured epic among them. If none match, all epic change
   checks run without forcing Claude. `-DryRun` reads Asana but writes no
   state and does not start Claude.
4. Install one scheduled task to run the configured orchestrators every 30 minutes:

   ```powershell
   pwsh -NoProfile -File .\install-rock-cycle-task.ps1
   ```

   It runs only while the operator is logged on, starts missed runs when possible,
   and ignores overlapping scheduled runs. Remove it with
   `uninstall-rock-cycle-task.ps1`.

The launcher checks each epic and its dependencies for changes. A task may be
owned by one orchestrator as an epic child and watched by another as a
dependency. Both see its changes; the watcher is instructed to treat it as
read-only. Claude's Asana MCP permissions are broader than this instruction,
so correct ownership still depends on the epic instructions and the agent
following them. Claude runs in `dontAsk` mode with Edit, Write, and NotebookEdit
denied. The launcher runs the configured orchestrators, one Claude process
at a time. Each has `stateDir\<name>` for its lock, state, and logs.
Each Claude process has a 90-minute limit. The interactive launcher prints
when it checks Asana, when Claude starts, and once per minute while it runs.
An untagged `/pause` or `/resume` comment by the configured operator on one epic controls only
that orchestrator. Each runs once daily after 09:00 local time even without
other changes.

## Verification

`tests/asana-integration.tests.ps1` covers board listing, repo routing,
comment tags, named rock selection, pause handling, and pagination without
contacting Asana. `tests/autopilot-routing.tests.ps1` covers product and
header routing, header precedence, each skip rule, unknown, ambiguous and
conflicting routes, owner matching, header targets without pickup, snapshot
discovery, the trust levers, the config checks, the intake notice, the off
default and a regression scan of every shipped script for Factory = Ready
reads and writes, literal or by a computed field lookup; ROCK writes only
Taken, Question, Done and Failed. `tests/autopilot-pickup.tests.ps1` runs full
polls against a synthetic board: one marker and one event per pickup across
retries and restarts, two factories racing on one ticket, terminal and bounded
enqueue failures, manual adds, the cutoff across disable and re-enable, the
dry run on a fresh factory (no write of any kind), visible skip events, no
Factory field in any request, and the auto-GO contract for picked-up tasks.
`tests/quality-gates.tests.ps1`
adds seeded metrics, malformed lines, cross-project origins, dry runs/posts,
merge confirmation, environment redaction and stalled-session fixtures. The
publication pipeline and worker-chat suites cover security failure before
push, pending merge gates and recording the final task HEAD. Live acceptance
needs the token and runs only after the operator enables pickup: a test
ticket for a routed product starts within one poll interval, with one marker
and one `intake.picked-up` event.

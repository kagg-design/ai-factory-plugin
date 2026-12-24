# Factory defect handoff to Codex

Factory orchestrators report plugin defects directly to one durable local queue.
No Asana comment, permanent Codex supervisor or chat timer is required. Ordinary
application defects and expected worker/test failures stay in their own workflow.

## Claude-only installation

The incident policy is absent and disabled in a new installation. Claude can run
ordinary Factory orchestration and workers without Codex. If a Factory defect is
found, retain its report under `docs/tasks` in the Factory source checkout and
start a separate Claude development session there to reproduce, fix, test, and
review it. The operator must explicitly hand that report to the development
session. No automatic repair queue is required for this workflow.

Automatic incident dispatch currently invokes Codex-specific CLI arguments and
result handling. `codexCommand` is not a generic agent selector, so pointing it
at `claude` does not enable Claude repairs. A Claude backend would need its own
bounded invocation and the same native validation and installation gates.
An idle one-shot repair service can show as stopped while queued count is zero;
this does not mean a background Codex watcher needs restarting.

The native incident queue is the repair source of truth. A `docs/tasks/TASK-*.md`
file is evidence, not a queued request. After writing or updating a Factory
defect report, the orchestrator must submit structured evidence with `factory
incident report --file EVIDENCE` when the shared policy is enabled, then verify
the returned incident ID/status. The `existingReport` field links an older report
without making a duplicate. To reconcile reports written before incident
handoff existed, inspect each against current code: submit still-open defects;
use `incident supersede` with a verified installed regression for already fixed
queue entries. Do not infer queue state from filenames. Check the `policyPath`
returned by `factory incident status` to ensure the CLI is reading the intended
shared runtime home. An explicit `CLAUDE_FACTORY_HOME` selects an isolated
queue by default.

An operator configures this shared policy once with `factory incident configure
--file POLICY`, from an initialized Factory repository:

```json
{"version":1,"enabled":true,"autoDispatch":true,"autoInstall":true,
 "autoPush":false,"notifyInCodex":true,
 "sourceRepository":"C:\\path\\to\\ai-factory-plugin",
 "codexCommand":"codex","maxAttempts":2,"timeoutSeconds":1800,
 "validationScripts":["tests/rock-publication.tests.ps1",
                      "tests/worker-chat-attention-amend.tests.ps1"]}
```

To run repairs on a dedicated ChatGPT Business account, add the optional
`businessCodexHome` field to the owner's policy. Supply the absolute path to the
signed-in CLI profile directory. Before each repair, Factory asks a temporary
local Codex process for its account type. A missing directory, unavailable
login or non-Business plan fails the attempt before `codex exec`. Inspect the
incident before retrying. The probe and repair use the same child-only
`CODEX_HOME` and omit inherited API credentials. Ordinary workers and the
notification server keep their own profiles. Without this field, repairs
inherit the caller's profile. `factory incident status` shows the configured
mode in `repairAccount`. It does not perform a login check.

The incident queue uses the shared external runtime home even when a project's
existing task state still lives in a legacy repository `runtime/` directory.
To join an additional runtime to the existing incident queue, run
`factory incident configure --file LINK` from that runtime with this file.

```json
{"version":1,"sharedRuntimeHome":"C:\\FactoryRuntime"}
```

Use the absolute runtime directory that owns the enabled policy. A link
cannot replace a local queue, an existing policy or a link to another owner.
Configure repairs and notifications from the owner. Check that
`factory incident status` reports the same `policyPath` from both runtimes.
Restart the linked scheduler in its original environment if it was already
running when support for shared homes was installed.

Only incidents are shared. Each reporting runtime retains its own project
configuration, task queue and independent review, even for the same checkout.
The owner's scheduler handles maintenance chat notifications.

The policy authorizes diagnosis and a candidate Factory repair. Explicit
`autoInstall: true` additionally authorizes the guarded installation after
unanimous origin review. The separate optional boolean `autoPush` defaults to
`false`. It applies to verified installations in the Factory source repository
only. Keep it off for operator-managed publication. Shipped
installations have no enabled policy. A missing Codex installation leaves a
visible failed handoff; it does not become a requirement for normal workers.

`factory incident report --file EVIDENCE` accepts:

```json
{"version":1,"component":"attention","errorCode":"duplicate-source-edges",
 "summary":"One completion is delivered repeatedly",
 "observed":"Stable task/fingerprint produced repeated attention entries",
 "expected":"One edge for one unchanged fingerprint",
 "reproduction":"Run two native attention scans of the same fixture",
 "evidenceReferences":["task:123","bounded-log-reference"],
 "existingReport":"docs/tasks/TASK-existing-defect.md"}
```

Allowed components are scheduler, worker-launch, orchestrator, attention, CLI,
ROCK, runtime and publication. A stable component/code and source commit identify
one defect across projects. An already-open issue remains one incident even
when an unrelated source commit advances during its repair. Repeated reports
retain their occurrence count and origins, without another repair. A native report specification is saved under
Factory `docs/tasks`; an existing report can be reused. Secrets are prohibited;
native capture uses bounded evidence/references and redacts common secret forms.

Reporting immediately starts a bounded hidden job when autoDispatch is enabled.
The service claims the new queue item and invokes a separate Codex CLI process.
It does not send a message to an existing Codex chat. The repair result creates
an attention edge for the originating Factory orchestrator. No chat poller,
periodic automation, or model call is needed while the queue is unchanged.
The scheduler also reports unhandled native loop/process errors. Codex uses its
existing CLI authorization in a separate detached worktree. It receives no new
application work and cannot satisfy human gates. Native code independently runs
the policy's tests, validates the base and changed paths, and retains a patch hash
and receipt. A model's assertion of success is not a test result.

Each ready candidate creates a durable review request for every reporting
Factory. The originating orchestrator inspects the exact `attemptId`, patch
hash, report, candidate and native validation, then submits `factory incident
review ID --file RECEIPT`. The receipt has version 1, `attemptId`, `patchHash`,
`verdict` (`approved`, `changes-required`, `needs-human`), bounded `summary`,
`restartScope` and `restartReason`. A delivered attention event is not a review
receipt. If an orchestrator is stopped, the request stays in the shared queue
and its attention journal until it resumes. A stale or foreign receipt is
rejected. A negative review preserves the old attempt and triggers at most the
configured repair budget; exhaustion or a `needs-human` verdict stops the loop.

With `autoInstall: true`, approval from every reporting origin runs integration
in a separate worktree at the current clean Factory `main`, reapplies the exact
patch and reruns native policy tests. A fast-forward commit retains the human
Git author and the Codex co-author trailer; native resolution verifies that the
installed files match the candidate. Conflict, a changed source checkout, a
test failure or an interrupted installation leaves the artifacts for inspection
and raises a critical notice. With `autoInstall` absent or false, review is
recorded without automatic installation. The controller, live runtime,
environment files and application repositories remain outside candidate scope.
The root launcher `start-factory.ps1` also stays outside automatic repairs.
Changes to this entry point can affect every project at startup. Hand them
to the Factory development chat for explicit review and testing.

Automatic installation advances local Factory `main`. Publishing those commits
is an operator step. When the Factory source project uses direct delivery to
`main`, its attention journal raises one notice while local commits are missing
from the configured tracking branch. `factory status` shows the same warning.
Review all unpublished commits before using the displayed non-force push
command. If someone published elsewhere, refresh the tracking ref first
(for example, `git fetch origin main`). Diverged branches require reconciliation.

Direct publication waits before preparing a candidate and checks again before
push. Waiting preserves the worker's approval for its exact reviewed base.
Once the remote advances, the usual sync and review rules apply.

Before automatic installation and during manual resolution, Factory runs
`maintenance/public_snapshot.py --ref HEAD --check-only` when the source has
the public mirror policy. It checks the committed file list, modes and text
without creating a bundle. Review new public paths in `maintenance/public-files.txt`.
CI and the publication dry run still require Gitleaks.

Both candidate validation and installation run up to two checks at a time.
Only `rock-publication`, `worker-chat-attention-amend` and `powershell7-runtime`
can overlap. Each runs in a separate PowerShell process with a private temp
directory, Factory home and Git configuration. Other entries in
`validationScripts` wait for running checks and run alone. Each script has
its own `timeoutSeconds` deadline. After a failure the controller stops starting
checks and waits for any running check to finish or time out.

The job directory contains `validation.json` for the candidate and
`installation-validation.json` for the installation. Each lists active checks
in `runningScripts` and completed checks in `scripts` in policy order. Each
completed check has its own output file with redacted excerpts.

The controller saves `candidate.patch` and its identity in `candidate.json`
before the first check. It writes each local validation receipt before
publishing progress to the queue. A queue lock timeout retries only the
pending write for the same running attempt. The candidate remains unavailable
for review until all checks pass and its patch and base still match.

Native regressions for `resolve` and `supersede` run outside the queue lock.
The controller checks the incident record, policy and installed HEAD again
before saving a resolution. The shared `incidents` directory holds a separate
`*-owner.json` for each held lock and `*-locks.jsonl` for timeouts and slow
operations. The caller and PID identify the controller holding the lock.
The installation mutex uses the `-install` suffix.

When `validationScripts` includes `tests/package-portability.tests.ps1`,
candidate and installation validation also scan the public package before
commit. The test copies only the reviewed public paths from the working
tree so that it includes the applied repair. It uses the mirror's Gitleaks
scan and records a skip in the test output if Gitleaks is unavailable.
The controller's separate `--check-only` step does not run that scan.

### Publishing installed repairs

To opt in, copy the complete owner policy to a separate file, set
`"autoPush": true`, review the other settings and run
`factory incident configure --file REVIEWED_POLICY` from the owner runtime.
Check `autoPush` in `factory incident status`. Omit the field or set it to
`false` to disable publication. Configuration alone never pushes existing
commits.

After an automatic install or a successful manual `factory incident resolve`,
the controller records resolution before attempting publication. It checks
the configured source project for direct publication to `main` and uses its
named remote (default `origin`). Fetch and push must point to the same single
destination. The checkout must be clean with the installed commit at the tip
of `main`. Remote main must be an ancestor, and every unpublished commit must
match an installed repair in the same source repository's queue. Superseding
an incident does not authorize publication. Unrelated commits require operator
review and manual publication.

The controller makes one non-interactive fast-forward push of
`refs/heads/main:refs/heads/main`, with hooks enabled and a 30-second limit
per network command. It verifies the exact remote tip and registers the SHA
in the source project's existing CI journal when GitHub Actions monitoring
applies. Inspect `factory ci` for blocking failures.

Inspect `result.pushStatus` and `result.pushReason` in `factory incident status ID`.
The controller also records these fields in
`incidents/jobs/ID/ATTEMPT/installation-receipt.json`. A verified push includes
`remote`, `pushedCommit` and `pushedAt`. The operator's manual input file stays
unchanged. A skipped or failed push leaves the repair resolved. Review the
source-publication notice and reconcile divergence before a manual push. A
later installation can publish multiple recorded repairs together. Repeating
`resolve` on an already resolved incident never triggers another push.

### Installation notices

After native resolution verifies an installed commit, each originating factory
gets one `factory-incident-installed` attention edge. Routine completion is
quiet; a restart recommendation produces an operator notice. `ready-for-review`
only means a candidate is available. The
installed notice has a stable identity across repeated scans; previously
resolved incidents without a notice marker are not replayed on upgrade.
The reviewed installation receipt must explicitly classify restart needs with
`restartScope`: `none`, `orchestrator`, `scheduler`, or `both`. A non-`none`
scope requires a short single-line `restartReason`. This assessment is required
for new `resolve` and `supersede` transitions; already resolved incidents remain
idempotent with their earlier receipts. The installed notice relays the reason
and the appropriate scoped commands. It recommends an operator action and never
restarts a process itself.
With `notifyInCodex: true`, critical incidents and restart recommendations
also wake one persistent Codex maintenance notification chat. The first alert
creates it; later alerts reuse it. If that chat was deleted, the next alert
creates a replacement. Sent alert keys and operator replies are stored
separately in the shared runtime. A completed Codex turn establishes only that
the notice was sent. The chat presents one clickable question for the alert
batch, with `Да`, `Нет`, and `По форме`. The chat also includes a persistent
copy of these controls in the final answer. The host can hide the native
question when it collapses earlier messages. A saved question ID proves
neither display nor viewing. The form sends a follow-up with a short batch
reference and the selected answer. Only a matching reference in the original
notice can identify a form reply. A standalone typed choice (for example
`да`) only applies directly after the question, never across another turn.
An immediate native click may arrive after the question in that same turn.
The first matching answer records the exact
question identity, answer, affected alert keys, and UTC time. The service chat
then continues with the selected answer; `Да` asks it to pursue permitted
Factory work, `Нет` declines that continuation, and `По форме` invites a
free-text response. A click acknowledges viewing only; it never substitutes
for an origin review, installation, incident resolution, or a separate decision
about a specific restart. `factory incident status [ID]` lists active
unacknowledged alerts and whether a chat choice is pending. The CLI
`factory incident acknowledge "ALERT_KEY"` remains a fallback if chat choices
are unavailable. Critical incident reminders are due after six hours.
Restart, machine and Factory health reminders are due after 24 hours.
Legacy text-only notices get one consolidated question at migration, then
follow the interval for their kind. They remain open until acknowledged.
Delivery failures have a five-minute backoff.

The monitor reads the existing chat once per poll to reconcile outstanding
deliveries and replies. It ignores non-text content such as image attachments.
It requests a writer only when a new message is due after reconciliation.
Resuming the chat during read-only polls can cause Codex to initialize an
internal Guardian session even without a new turn.
When the desktop app owns the chat writer, the local app-server leaves alerts
pending and stores a one-time `desktopBatch` token with their keys. A Codex
desktop heartbeat sends the token and alert count through the app's chat tool;
it never sends the internal keys. The scheduler reads the resulting question
from the same chat, matches the token to locally stored keys, then records a
click exactly as it does for a locally sent question. While Desktop owns the
writer, the same pending batch keeps its token and the monitor continues to
check for delivery. It retries the writer after six hours, on a change to the
due keys, or on an explicit forced retry. A missing heartbeat leaves the
alerts pending in status. An accepted direct turn takes over delivery and
recovery from the Desktop batch.

The desktop delivery uses the first 12 hexadecimal characters of its batch
token as the form identifier. Direct delivery creates a fresh identifier for
each turn and persists it while waiting for completion. The form contains
only that identifier and the three fixed actions. It never contains alert
keys, runs commands or contacts a service directly.

`factory restart` replaces the orchestrator after its TUI exits.
`factory scheduler restart` replaces the scheduler and can run in a separate
terminal while the orchestrator is open.

Use `factory incident list`, `status ID`, `run [ID]` or explicit `retry ID`.
To decline an independently reviewed candidate permanently, run
`factory incident reject ID --file REJECTION_RECEIPT` from the configured
Factory development checkout. The receipt contains `version:1`, the exact
candidate `patchHash` and a non-empty `reason` (at most 4000 characters).
Only `ready-for-review` candidates can be rejected; running, interrupted and
installed repairs cannot. This maintenance command also works with dispatch
disabled. It records `status:rejected`, the reason, actor and time, preserving
the candidate, validation receipts, worktree and history. Identical receipts
are idempotent. Rejection withdraws review attention, emits no installed or
restart notice, and does not claim that the defect was fixed. Repeated reports,
`run` and `retry` cannot reopen it. A future repair needs a separate explicit
operator decision; automatic reopening is not supported. Notify the worker of
the final decision through its existing chat when authorized by the operator.

Status is read-only and includes a `service` summary: whether the recorded
one-shot runner is running, dead or absent, the queued count, a bounded error
category, and a recovery command when queued work has no live runner. It also
keeps the queue visible if the source checkout temporarily fails policy
validation (`policyCheck: invalid`). After checking that an earlier interrupted
attempt is safe, run the displayed `factory incident run ID` command to claim a
queued item. This native command does not reset its attempt count. If the
checkout is still unavailable, leave the queue intact and retry the command
after the source is healthy. Do not edit queue JSON or discard retained
worktrees to recover dispatch. When any interrupted or orphaned running attempt
exists, status withholds the recovery command and reports the inspection block.

After independent review and integration, only the Factory development checkout
can `factory incident resolve ID --file INSTALLED_RECEIPT`. The receipt names the
exact patchHash and installedCommit. Include `restartScope` and, when needed,
`restartReason` after assessing which long-running processes loaded old code.
Native checks compare every installed file with the immutable validated
candidate and verify commit reachability. Resolution is idempotent; it is not
an installation command.

If an independently installed change already fixes an older incident, use
`factory incident supersede ID --file RECEIPT` from that same development
checkout. The receipt contains `installedCommit`, `reason` and a tracked
`verificationScript` such as `tests/powershell7-runtime.tests.ps1`, plus the
same restart assessment. The native controller requires the exact clean
installed revision and runs that regression before closing the incident.
Previous errors, attempts and candidate worktrees
remain available. A running or uncertain interrupted attempt cannot be
superseded. This maintenance operation works with repair dispatch disabled.

Failed/interrupted jobs never retry themselves. Starting another repair
requires an available attempt. A running reservation excludes other repair jobs across projects.
When no event is queued, no model is called. No Runtime directory is cleaned.

If a review process stops during installation validation, reconciliation
records `needs-human` with `installation.status` set to `interrupted`.
Inspect the retained installation worktree and the receipts under
`installation.jobDirectory` shown by `factory incident status ID`. Once the
installer and its validation processes have exited, run
`factory incident retry ID` from the Factory checkout. Retry can also detect
an interruption before the next reconciliation.

Automatic installation must still be enabled. Recovery requires the same
clean main revision, policy, approvals, patch and registered detached worktree.
Unexpected files (including ignored files), staged edits, an unknown process
or missing evidence block recovery. Keep the worktree intact for inspection.
If the checks pass, the controller retains the earlier record in
`installationHistory`, runs every installation check again with a separate
receipt directory and follows the normal installation and publication policy.
It uses the same repair attempt even when the repair budget is exhausted.
Interruptions outside validation and older installations without this evidence
need manual inspection.

If a reviewed installation stopped at the **initial** clean-main check, inspect
`factory incident status ID`. The failed installation has an empty worktree
and `failureStage: initial-checkout`. Older records can qualify without the
stage when they contain the same checkout failure and an explicitly empty
worktree. Restore clean Factory `main`, then run `factory incident retry ID`.
This command retries installation immediately under the current policy,
including any configured automatic push. It needs automatic installation
enabled and an unused repair attempt.

The controller rechecks the approved attempt, patch, candidate worktree and
every reporting origin's review. It retains the prior failure in
`installationHistory`, runs installation checks in isolation and keeps the
same repair attempt and hash. No model is called. A conflicting patch, missing
approval or unsuitable checkout blocks the retry without spending an attempt.
The same checkout error after integration began still requires inspection.

If a reviewed patch applies cleanly but an independent edit to the same file
changes its final content, installation stops before updating main. Inspect
`factory incident status ID`. With `installation.stalePath` and an attempt left,
run `factory incident retry ID` on a clean Factory main. The controller checks
the original patch and worktree, verifies the advance in that path and keeps
the old reviews and failed installation in `reviewHistory`. The next attempt
reapplies the patch in a fresh worktree and runs native validation without a
model call. With auto-dispatch disabled, run `factory incident run ID`.
Every origin must approve the replacement attempt and patch hash. A conflict,
altered candidate or exhausted budget still requires inspection.

`tests/factory-incidents.tests.ps1` exercises shared deduplication, concurrent
reservation, a real isolated Git diff and native PowerShell regression, failed
tests despite model success, protected paths, no automatic install, origin
notifications and unchanged application activity/pause/task sets.

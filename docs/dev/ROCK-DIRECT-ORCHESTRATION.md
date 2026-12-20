# Direct ROCK orchestration and private memory

This document describes the optional direct orchestration protocol.

## Purpose and current boundary

Factory owns task execution. A ROCK owns its goal, task planning, verification,
and project-level decisions. Their operational exchange is local and durable.
Asana remains a source of requirements and an interface for people. The direct
planner has no Asana connector, token transport, shell, or mutation tools.

The implementation is opt-in and ships disabled. A two-goal rollout
uses the goals' complete current context and actual ownership,
watchers and cross-repository prerequisites. Historical completed work is baselined
and is not relaunched. Native migration preserves Factory activity and pause state.
Historic epic instructions remain intact; the current native protocol governs
operational exchange. Local regression tests use disposable fixtures.

One planning coordinator covers both ROCKs; tasks have one owner and
cross-repository prerequisites; live-behavior changes require human approval
before merge. Asana must retain readable milestones and human intervention from
a phone. Machine receipts remain local.
One shared coordinator now serializes events across both goals. Every model
request contains both goals, their task states and shared decision history.
Native prerequisite enforcement and a durable publication queue are implemented.
The shared ROCK coordinator owns publication after the affected factories review
its proposal. Its publication phase uses the existing authorized Claude ROCK
Asana connection. The planner remains read-only. No separate Codex publisher,
chat heartbeat, new connector, REST client or token path is required.

## Storage and identity

`direct.memoryDir/<Asana epic GID>/` is shared by every participating project.
The default root is `%LOCALAPPDATA%\ClaudeFactory\rocks`. It is independent of
project runtime placement and the ROCK's display name. Git checkouts and reparse
points are refused. Existing `rock-orchestrator/<name>` state is retained.

```text
<epic GID>/
  memory.json              checkpoint, attributed decisions, questions, pause
  memory.json.previous.bak preceding valid revision
  events/<event hash>.json durable input, saved result, action receipts
  cycles/<event>-N-<nonce>.request.json
  cycles/<event>-N-<nonce>.output.json
  cycles/<event>-N-<nonce>.code.json exact local task commit evidence, when available
  sources/<content hash>.json imported browser snapshots, verbatim
```

Memory writes are atomic and protected by a dedicated ROCK mutex. The model
cannot write these files. The native runner records its decisions with actor
`rock:<GID>`. Operator answers have separate attribution. Imports are source
material and do not grant operator authority. A missing memory file with a
recovery copy is an error; it is never silently initialized as an empty ROCK.

The request contains a compact checkpoint, the latest 20 decisions, open questions
and the latest 10 answered questions. It also includes the full memory path and
source paths. Older binding decisions remain available through Read/Grep.
For events with a commit SHA, native `git show` supplies the exact local task diff
without fetching or changing a checkout. This survives worker cleanup and avoids
verifying an outdated read-only clone. The evidence is bounded and marks
truncation explicitly; it is not proof of deployment or CI success.

## Event and action protocol

After reconciliation, the native scheduler publishes Question, done and failed
events independently of Asana availability. Events have stable identities from
project, task, run/attempt and question/commit. An owning ROCK and its configured
watchers receive separate events. A watcher gets no authority to mutate the task.

A hidden process handles pending events under one shared coordinator runner
mutex, across both goals and all participating projects. Individual goal memory
and ownership stay separate. The Factory task mutex is not held over model
execution. Shared memory lives in `_coordinator/<coordinatorId>/memory.json`;
the browser outbox is its sibling `outbox/` directory.

The planner returns versioned JSON with the exact event ID, checkpoint, decisions,
and a bounded action list. Native validation rejects unknown fields, unknown
actions, duplicate action IDs, mismatched event IDs, and unowned targets.
The contract is published in `resources/rock-result.schema.json`. Direct model
execution defaults to 900 seconds (`direct.timeoutSeconds`, range 1-3600).

Supported actions:

- `answer`: answer the originating question, tied to exact task and attempt.
- `dispatch`: enqueue a new, owned Asana-identified task from a normalized spec.
- `escalate`: save an operator question locally and surface it through attention.
- `report`: queue a meaningful human-readable result for browser publication.
- `refresh`: request browser evidence from the main orchestrator without asking
  a human or posting a comment. Internal checkpoints are never auto-published.

There are deliberately no approve, merge, shell, arbitrary write, or operator
impersonation actions. Existing tasks cannot be overwritten by dispatch. Failed
work requires inspection, a distinct follow-up task, or escalation.

Results are saved before actions run. Native intake and answer operations also
record their action IDs, closing the crash window between execution and receipt.
A replay uses the saved result and never invokes the model again. State updates
and operator questions are idempotent. Invalid model output stops after three
attempts and produces one durable operator question. Non-transient application
errors also stop after three attempts. Paused factories and still-closing worker
sessions defer actions without unpausing anything.

Pending events and unresolved questions count as unfinished work when an
already-active Factory considers going idle. Events are captured both before and
after publication in a tick. An inactive Factory is never activated by a ROCK
action. Start/resume it explicitly when enabling a pilot. An automatic ROCK
answer also cannot release a manually held task.

Direct dispatch preserves Asana task identity and URL, but uses the local Factory
execution mode (`asanaMode=false`, `rockId` set). It does not depend on Ready or
Taken, send machine comments, or enter the old Asana answer loop. The legacy poller
skips tasks assigned to a configured direct owner. Global worker concurrency and
the publication pipeline remain authoritative. The planner cannot satisfy a merge
gate or GO approval. Manual GO covers merge of the same SHA after native checks;
automatic GO keeps a separate human merge gate. Imported specs must retain every
existing merge-gate condition.
Trusted ownership bindings default to `requiresMergeGate:true`. Native intake
appends the gate even if the generated spec omits it. An explicitly reviewed
binding can set false for a task that does not change live behavior.

## Sources and existing access

The existing Claude ROCK adapter reads Asana through its configured tools. A
separate connector or REST/token path requires its own authorization and design.
Existing UTF-8 source snapshots and decision history remain in private memory.

Bootstrap requires the epic description, binding historical decisions, outstanding
questions, owned task requirements, watchers, and relevant external reports.
`factory rock import` retains the supplied file verbatim. Multiple snapshots are
allowed; no existing source is deleted. Factory's main orchestrator can perform
the browser reads and import snapshots. If the planner has no sources it queues
a `rock-source-refresh` attention event rather than calling the model blind.
The notification is AI-actionable and explicitly requests browser access only.

This version does not automatically detect changes made in Asana between imported
snapshots. Sources must be refreshed through the browser before dispatch when
requirements or external prerequisites may have changed. Full unattended browser
refresh and board-status projection need a verified browser-capable orchestrator;
they are rollout decisions, not implicit token/connector fallbacks.
Sources older than 60 minutes request a browser refresh before another model
call. Replacing source snapshots during an in-flight plan prevents automatically
applying that saved plan; its result is retained for inspection.

## Configuration and commands

For a new goal, start Factory in its target repository and send `rock <Asana
task URL>` in the orchestrator chat. The orchestrator reads the Asana source,
checks for an existing goal, prepares a private direct configuration with
explicit task ownership, imports the source, and runs the first native cycle.
Repeated `--extra-dir <absolute path>` arguments add read-only planner context.
This conversational request does not require the operator to create JSON or
invoke `factory rock cycle` manually. If Asana cannot be read or ownership is
unclear, the orchestrator reports the blocker without claiming a successful
start. The native `factory rock` commands below remain available for inspection
and recovery.

In a separate reviewed configuration, enable `direct.enabled` and set
an external `direct.memoryDir`. Each orchestrator needs explicit `ownedTasks` and
`watchedTasks`. A binding is:

```json
{"taskId":"123456789","repository":"C:\\path\\to\\main-repository"}
```

Each task has exactly one owner across this configuration. Its repository is the
canonical main checkout, not the ROCK's read-only code checkout. Watchers can span
repositories. The main Factory orchestrator may prepare bindings from a direct
operator ROCK request and inspected Asana evidence. ROCK planner output cannot
alter bindings. This permits a safe pilot with only a small set of known tasks.
Only directly owned tasks are excluded from legacy intake/wake-ups. Unbound
tasks retain their old launcher path during a pilot; keep the direct config in
a separate file rather than switching the shared legacy launcher's config.

Enable each participating project's private config:

```json
"rocks": {"enabled":true,"configPath":"C:\\private\\rock-cycle.direct.json"}
```

Before enabling, import source snapshots and review all ownership bindings. A
project must have its existing Factory runtime initialized. Starting this feature
does not create a project runtime or resume an explicitly paused factory.
Updating the board is a separate durable projection and never blocks native
completion. It writes the Factory field of owned tasks as Taken, Question, Done
or Failed only; Ready is retired, so a queued task is not projected and keeps
its current field value. Set `direct.publication.enabled:true` and initially use
`transport:"disabled"` to inspect factory review proposals. The existing ROCK
adapter is enabled with `transport:"existing-rock"` after capability verification.
The legacy `direct.browserProjection` and browser receipts remain available for
recovery; they do not require a permanent external publisher.

```text
factory rock status
factory rock configure --file C:\private\rock-cycle.direct.json
factory rock cycle ROCK_GID
factory rock dependencies ROCK_GID
factory rock publication list
factory rock publication pending
factory rock publication review --file C:\private\factory-review.json
factory rock browser list
factory rock browser claim ROCK_GID
factory rock browser confirm --file C:\private\observed-receipt.json
factory rock questions
factory rock import ROCK_GID --file C:\private\snapshot.txt
factory rock answer ROCK_GID QUESTION_ID --text "operator decision"
factory rock pause ROCK_GID
factory rock resume ROCK_GID
factory rock retry ROCK_GID FAILED_EVENT_ID
factory answer TASK_ID --text "operator answer to the worker"
```

For live operator questions, show context/options/recommendation and wait for the
operator. Never run an operator-answer command on the operator's behalf. An answer
does not approve a merge gate or publication. `factory rock pause` controls the
ROCK; Factory `pause` still controls task launches and publication.

`rock-cycle.ps1 -DryRun` reports direct storage without state writes. A scheduled
invocation in direct mode only inspects inputs: unchanged schedules create no
event and call no model. Native task events arrive without polling Asana. The former Asana `/pause`
comments do not control this local mode; migrate that control explicitly.

For rollback, pause the ROCK and drain/hold its direct tasks first. Keep the
project binding available while a direct worker is waiting for its answer. Then
disable future direct scheduling. Retain all ROCK/project state and snapshots.
Legacy Ready polling is retired; do not route unfinished direct work through
autopilot pickup without reconciling task ownership. No runtime deletion or automatic migration is involved.

## Verification and rollout

`tests/rock-direct.tests.ps1` covers persistence, stable identity, ownership,
watchers, result validation, native intake, answer correlation, pause, human-only
questions, crash replay, escalation and bounded failure. Existing Asana tests
remain relevant for the disabled/legacy mode. A real model/browser integration
requires separate validation beyond these offline checks.

Recommended rollout: import the first goal's sources; pilot direct questions on
one task; verify its ordinary review/GO/merge gate; then enable direct dispatch
and the second goal's watchers. Keep meaningful human-visible updates on the
board through the browser using the agreed projection policy. Metrics that
currently derive cycle time
from TAKEN/DONE comments need an explicit local-event source before those metrics
can describe direct tasks accurately.

## Cross-factory prerequisites and browser receipts

An owned binding may list prerequisites in other repositories. Each reference
must point to a known owned task; self edges, duplicates and cycles are rejected.
Supported stages are `done`, `development` and `production` (publication, not
deployment). Optional commit and run pins narrow the evidence. Missing or
corrupt evidence blocks launch. The native ledger and retained completed archive
supply the evidence, which is checked at dispatch, intake and worker reservation.

Browser comments target only the owning epic and carry a stable marker. Status
projections target only configured owned tasks. A claim has a nonce and lease;
the consumer checks human holds before writing and reads back the rendered
result, target and nonce. An uncertain earlier post requires inspection before
retry. Published receipts are idempotent. Internal questions, answers and
technical receipts stay local.

`factory rock pause/resume` without a GID controls the shared coordinator; with
a GID it controls one goal. These commands preserve Factory pause and activity.

## Factory agreement and coordinator publication

A report proposal captures the participating factories' task, run, attempt,
commit, publication and pause evidence. Each factory orchestrator reviews the
exact revision and facts hash. Changed evidence or corrected text invalidates
prior approvals. A joint digest requires all participating factories. A paused
factory cannot release publication.

After approval, the native job drains a bounded publication batch. The Claude
adapter uses its authorized Asana tools with guarded target, text, field and
pagination checks. Actual readback supplies the receipt. Uncertain writes stay
blocked for inspection and are not automatically repeated. A Codex-only adapter
would require separate implementation and acceptance.

## Ordinary Asana add completion

An ordinary Asana `factory add` keeps its local worker transport. Native `done`
with a matching published commit and closed session creates a
`source-completion` edge for the factory orchestrator. It verifies the source,
respects human holds, completes the card and records actual readback with
`factory source confirm TASK_ID --file RECEIPT`. ROCK-owned sources stay under
the coordinator. The receipt binds source identity, run, attempt and commit;
stale or unpublished results cannot close a source.

## Import existing working ROCKs without restarting them

`factory rock migrate --file MANIFEST` imports the current requirements, complete
decision history and task references of the configured existing ROCKs. It does
not decompose them again. The manifest has version 1, `goals` with exact `rockId`
and UTF-8 `files` arrays, and `completedTasks` with native taskId/repository/commit
plus the observed source boolean `completed:true`.

Native validation matches each completed source against the current owned
ledger/archive entry and exact commit before mutation. Under the shared runner
mutex it records historical completion/dependency inputs as delivery baselines,
preserves old snapshots and human questions, and queues just one reconciliation
event per goal. Baselines make no new acceptance, deployment or consent claim.
The current sources are exposed in `memory.migration.currentSources`; prior
narrow pilot checkpoints remain historical. Identical migration is idempotent.
No factory activity/pause, worker, task attempt or commit is changed by import.

A bootstrap reads each configured epic, its related tasks and the complete epic
comment pagination through the already-authorized ROCK connection. Migration
keeps existing shared watchers and cross-repository prerequisites, and keeps a
task observational while a human prerequisite is unresolved. New execution must
follow genuine work, not a fabricated pilot task.

`tests/rock-migration.tests.ps1` verifies the public CLI, historical baseline,
one event per goal, preserved sources/human hold, repeat import and unchanged
application state. The existing direct/coordinator suites remain applicable.

Real planning requests expose multiline readable source views for every goal,
plus a readable exact-commit code view. Originals remain hashed and unchanged.
Lines above 1500 characters carry explicit continuation markers, avoiding silent
truncation by a model's Read tool. Materializing a view is not a source refresh
and does not create an event, consent, verification or publication.

A migration creates no new task, question or public report by itself, and it
launches no application worker. Neither a native done nor an Asana update proves
a deployment service's deployed SHA or time; verify that separately.

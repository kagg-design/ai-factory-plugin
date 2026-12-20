# Factory event log

Each factory (project runtime) keeps one append-only NDJSON stream of task
events. It is the read contract for the console, metrics and structured
questions. It has no dependency on Asana or the Factory field.

```text
<projectData>/events/factory-events.ndjson          active segment
<projectData>/events/factory-events.000001.ndjson   oldest rotated segment
<projectData>/events/factory-events.000002.ndjson   ...
```

Implementation: `scripts/factory-events.ps1`, dot-sourced by
`scripts/factory-common.ps1`.

## Where events come from

Every ledger writer goes through `Write-FactoryJsonAtomic`. Under the project
mutex, before it serializes `state.json`, it compares the previous ledger on
disk with the new one, derives the events, numbers them and stores the new
counter in the ledger. After the replacement it appends the events, still
under the mutex. The log follows the ledger commit order, a refused write
emits nothing, and no transition script emits events itself.

The comparison is cheap for unchanged tasks: one fingerprint per task covers
every field derivation reads (status, attempts, session ID and state,
question record, answer, approval, in-session wait and reply, worker result).
Only tasks whose fingerprint changed are diffed, so the scheduler's per-tick
write that changes nothing costs a string comparison per task.

One ledger commit can produce several events. They are appended in one write,
in this order per task: session ended, session started, question asked,
question answered, GO, status transition.

## Schema, version 1

Every line is one JSON object:

| Field | Meaning |
|---|---|
| `schemaVersion` | `1`. It increases for any incompatible change; consumers ignore unknown fields. |
| `seq` | Per-project number, one higher than the previous ledger event. See below. |
| `eventId` | GUID, unique per event. Readers deduplicate by it. |
| `ts` | UTC ISO-8601 time of the commit, for example `2026-12-17T15:10:00.1234567Z`. |
| `projectId` | The project key, the name of `<projectData>`. |
| `taskId` | The ledger task ID. |
| `attempt` | The task's `attempts` value after the commit. |
| `type` | See below. |
| `fromStatus`, `toStatus` | Only on `task.*` events. `fromStatus` is `null` for a new task or a baseline; `toStatus` is `null` for `task.removed`. |
| `actor` | `factory`, `orchestrator`, `worker` or `operator`. |
| `sessionId` | The worker session ID when the task has a recorded session. |
| `data` | Small object with type-specific identifiers. |

Event types:

| Type | When | `data` |
|---|---|---|
| `task.<status>` | The task's `status` changed, or a task was added. Covers `queued`, `starting`, `planning`, `awaiting-input`, `running`, `awaiting-review`, `approved`, `integrating`, `production`, `done`, `failed`, `held`, `blocked` and any other status. | `{}` |
| `task.baseline` | Once per task that already existed when the ledger got its counter. `toStatus` is its status at that point. | `{}` |
| `task.removed` | A task declared in `-RemovedTaskIds` is absent from the new ledger. An open worker session ends first. | `{}` |
| `question.asked` | The task's open question (below) changed to a new ID. Always attributed to the worker. | `channel`, `questionId`, `requiresHuman` |
| `question.answered` | An answer arrived while a question was open: `answer-task.ps1` recorded `answeredAt`, or the reconciler consumed an operator's in-session reply. Never written without an open question. | `questionId` of that question, `via` (`answer` or `session`), `answerHash` (SHA-256 of an `answer-task` answer) |
| `go` | A new `approval.approvedAt` was recorded. | `mode` (`manual` or `automatic`), `approvalMode`, `commit` |
| `worker-session.started` | A new `backgroundSession.id` was recorded, or a closed session was resumed under its ID. | `runtime`, `backgroundId`, `resumed` when resumed |
| `worker-session.ended` | An open session reached `done`, `stopped` or `failed`, its record was cleared or replaced, or its task was removed. | `runtime`, `backgroundId`, `state` (`released` when cleared, `removed` with the task) |

Autopilot intake (`docs/ASANA-INTEGRATION.md`) adds `intake.picked-up`,
`intake.skipped`, `intake.unrouted`, `intake.conflict` and `intake.failed`,
written with `Write-FactoryEvents` outside a ledger commit, without `seq`,
actor `factory`. `taskId` is the Asana ticket GID. `data` holds `source`
(`asana`), `ticket`, `route` (`product`, `header` or empty), `product`,
`repo`, `reason`, `detail` and `factories`. Reasons: `type`, `section`,
`assigned-elsewhere`, `creator-not-allowed` and `header-routing-off` for a
skip; `no-product`, `ambiguous-product` and `unknown-product`, prefixed
`invalid-header-` when the ticket's `Repo:` header names no registered
factory, and `header-target-not-enabled` for unrouted; `several-factories`,
`picked-up-elsewhere` and `lost-race` (with `detail` naming the winning
factory id) for a conflict; `empty-title`, `title-too-long`, `brief-too-long`,
`repo-mismatch` and `enqueue-retries-exhausted` for a terminal failure. The
event ID derives from the project and the decision, and a writer never appends
an ID already in the log (read once per poll process), so a retry or restart
repeats no intake event.

Question records (`docs/dev/FACTORY-QUESTION-RECORDS.md`) add
`question-record.asked`, `question-record.updated`,
`question-record.answered` and `question-record.withdrawn`. They are written
with `Write-FactoryEvents` outside a ledger commit, carry no `seq`, and do not
change the ledger's own question events.

Events never contain briefs, question or answer text, review text,
transcripts, transcript paths, tokens or other secrets. Add a field to `data`
only if it is an identifier or a state, and increase `schemaVersion` for any
incompatible change.

### Questions

A task waits on at most one open question, with a stable ID, in this order:

1. a pending question record (`asanaQuestion`): channel `asana` or `rock`,
   ID its `storyGid`;
2. a blocked worker result not answered since it was recorded: channel
   `factory`, ID `result:<resultRecordedAt>`;
3. an unvalidated worker message the task waits on in its session
   (`inSessionWaiting.kind = message`, status `awaiting-input` or `held`),
   not answered since: channel `session`, ID
   `session:<sessionId>:<capturedAt>`.

A recorded plan, an invalid marker or a bare `awaiting-input` is no question.
Because `question.asked` is written only when the open question's ID changes,
a hold, a release or a re-entry into waiting repeats nothing. A question
record cleared while its blocked result still waits continues the same
question.

### Sequence numbers and baselines

`seq` comes from the ledger's top-level `eventSequence`. The writer reserves
the numbers in the same atomic replacement as the change, so a ledger event
lost to a lock timeout, an I/O error or a killed process is a missing number
in the log. Consumers detect gaps by comparing consecutive `seq` values, and
the newest event against `eventSequence` in `state.json`.

The first commit to a ledger without `eventSequence`, a factory upgraded
from before the event log or a rebuilt ledger, writes one `task.baseline` per
existing task before its own events. Its numbering continues after the
highest `seq` already in the log. Events written by `Write-FactoryEvents`
directly, outside a ledger commit, carry no `seq`.

A counter that is present but malformed (`null`, a string that is not a
non-negative integer, an object, a negative number) never fails the ledger
write. It is treated as lost: a warning goes to `scheduler.stderr.log`, the
numbering continues after the highest `seq` at the end of the log, and the
repaired number is stored. No baselines are written for it, because the
ledger was counted before. A numeric string such as `"42"` is read as 42.

Restoring `state.json` from `state.json.previous.bak` moves the counter back
by the events of the discarded write, while those events stay in the log.
Every commit that numbers events, or finds no valid counter, reads the `seq`
of the newest complete line at the end of the log (the last 64 KiB of the
active file, else of the newest segment) and continues after the higher of
that and the counter. So no `seq` is reused and the sequence stays strictly
increasing. Until the next numbered commit, `eventSequence` can be lower
than the newest `seq`; that is not a gap. Replay follows the discarded
write's events for its tasks until their next transition.

## Actor

Each entry point pins its actor with `Set-FactoryEventActor`. The pin lives in
the script's own scope, so a script run with `&` keeps its own, and unless
`-ScriptOnly` it also sets `CLAUDE_FACTORY_EVENT_ACTOR` for child processes.

| Entry point | Actor |
|---|---|
| `factory-scheduler.ps1 -Action run` or `tick`, and its children | `factory` |
| `integrate-task.ps1`, `integrate-pr-task.ps1` | `factory` |
| `factory-cli.ps1` | `orchestrator` under `CLAUDE_FACTORY_ORCHESTRATOR`, otherwise `operator` |
| `start-factory.ps1` (`factory start`, `restart`) | its caller's actor (script only) |
| `asana-question.ps1` | `worker` (script only) |
| `rock-direct-cycle.ps1`, and the ROCK launcher a worker wakes | `orchestrator` |
| `answer-task.ps1 -FromRock` | `orchestrator`, or `operator` with `-RockOperator` (script only) |
| `resume-codex-worker.ps1` | `operator` (script only); the Codex child keeps the worker environment |
| Claude background workers | `worker`, pinned through `--settings` because the daemon supplies their environment |
| Codex workers | `worker`, from `New-FactoryWorkerEnvironment` |

Long-lived children that are another actor start through
`Invoke-FactoryWithoutEventActor`, so they never inherit the actor of the
process that launched them: `start-factory.ps1` clears
`CLAUDE_FACTORY_EVENT_ACTOR` before it starts the orchestrator and the
scheduler, `Start-FactoryCodexSharedServer` before the shared Codex
app-server, and `Start-FactoryIncidentService` before the incident runner.
An orchestrator then resolves `orchestrator` from
`CLAUDE_FACTORY_ORCHESTRATOR`, and the scheduler pins `factory` itself.

Without a pin, `CLAUDE_FACTORY_EVENT_ACTOR` names the actor when set to one of
the four values; otherwise a process with `CLAUDE_FACTORY_TASK_ID` is a
worker, one with `CLAUDE_FACTORY_ORCHESTRATOR` is the orchestrator, and
anything else is the operator. Some events fix their actor: an automatic GO
(`approval.source = auto-go`) is the orchestrator's, `question.asked` is the
worker's, and an in-session reply with `origin = operator` is the operator's
answer.

## Writing

`Write-FactoryEvents -ProjectData <dir> -Events <objects>`:

- takes a short named mutex per log directory. The default wait is 1 second;
  at the ledger commit point, inside the project mutex, it is 200 ms;
- rotates the active file to the next numbered segment when the append would
  exceed the limit;
- terminates a partial line left by an interrupted writer, then appends all
  events of the call in one write;
- never throws. On any failure it writes `WARNING:` to stderr, appends an
  `event-log-write-failed` record to `<projectData>/scheduler.stderr.log` and
  returns `$false`. The ledger transition has already been committed; its
  events are lost, which shows as a `seq` gap, and later commits are logged
  normally. A failure to derive events leaves the counter unchanged.

Rotation size: `CLAUDE_FACTORY_EVENT_LOG_MAX_BYTES`, default 8 MiB. Segments
are never deleted by the factory.

## Reading

`Read-FactoryEvents -ProjectData <dir> [-TaskId <id>] [-Detailed]` returns
events in append order: rotated segments by number, then the active file. It
opens files with `ReadWrite` and `Delete` sharing, so it never blocks appends
or rotation, and it takes no lock. It skips a partial last line and any line
that is not valid JSON, and deduplicates by `eventId`.

A complete result is the whole log at one moment. Rotated segments are
immutable, so each is read once; the active file counts only when no
rotation happened while it was read, otherwise the new segments are read and
the active file again. If rotations keep racing the scan for 50 passes, the
segments read so far are returned: a consistent prefix, marked incomplete.
Segments are numbered from 1 without gaps, so a skipped or vanished number,
including a missing first segment, also makes the result incomplete; it is
then not a prefix, because the events after the gap are still returned.
`-Detailed` returns `{ events, complete, passes, skipped }`; the plain call
returns the events and writes a warning when incomplete. `skipped` counts the
lines left out of the result: `invalid`, a complete line that is not JSON or
has no `eventId`, or the unterminated last line of a rotated segment, which is
never written again; and `partial`, an unterminated last line of the active
file, which is usually a write still in progress. Duplicates of an `eventId`
are not counted.

`Get-FactoryReplayedTaskStatuses -Events <events>` folds events, baselines
included, into the last status per task. Replaying a whole log yields the
task statuses of the ledger.

## Tests

- `tests/factory-event-log.tests.ps1`: concurrent writers in separate
  processes; readers racing writers and rotations, where every read must be
  a gap-free prefix per writer; rotation order and size; a missing segment;
  an open reader during appends and rotation; truncated and unreadable lines
  and their counts; write failure and lock timeout.
- `tests/factory-event-ledger.tests.ps1`: no diff for unchanged tasks; a held
  log lock costs the ledger commit at most the short wait; plans and invalid
  markers ask nothing; message, blocked-result and ROCK questions are asked
  once across holds and paired with their answers, including an in-session
  reply; resumed and removed sessions; sequence gaps; baselines; malformed,
  null and string counters; a counter restored from the recovery copy.
- `tests/factory-event-actor.tests.ps1`: the shared Codex app-server and the
  incident runner start without the actor of the CLI or the scheduler that
  launched them. `tests/claude-orchestrator-lifecycle.tests.ps1` checks the
  same for the orchestrator `factory start` launches.
- `tests/factory-event-replay.tests.ps1`: two task runs through the real
  scripts (enqueue, CLI hold, release, scheduler tick, worker Stop hook,
  reconcile, answer, record-review, manual and automatic GO, integrate),
  each step under a misleading inherited actor, replayed against the ledger
  after every step; event fields, actors, sessions, questions, sequence,
  absence of task content, and a transition with an unwritable log.
- `tests/rock-direct.tests.ps1`: the actors of a worker's ROCK question, a
  ROCK answer and operator answers.

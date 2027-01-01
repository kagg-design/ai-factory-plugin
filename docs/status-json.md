# Machine-readable factory status

`factory status --json` prints one JSON document for the current project.
`factory status --json --all` prints one document for every factory on this
machine. Scripts and dashboards can read it without parsing the text tree.

## Guarantees

- **Read-only.** The command runs no session reconciliation, initializes no
  project and writes no file. It takes no project state, scheduler or test-lease
  lock. It also skips the scheduler mutex probe that `factory scheduler status`
  uses. A held lock never delays it, and a running scheduler never waits for it.
- **Same classification as `factory status`.** Each task's stage, label, group,
  reason and next action come from the functions that render the text status.
  The project activity, capacity and attention counts come from
  `Get-CliStatusSummary`, which the text status also uses. Waiting reasons,
  operator items and orchestrator items come from the same attention events
  (`Get-FactoryOperatorActionEvents` and the CI events) as the text
  `human decisions` and `AI actions` counts, so the numbers agree.
- **Saved state, not reconciled state.** Because it never reconciles, the
  document shows the state as last written. `freshness` says when that was and
  whether a live scheduler keeps it current. On the same saved state, the JSON
  agrees with `factory status -NoReconcile`. A plain `factory status` first
  reconciles worker sessions and marks a dead scheduler as failed, so it can
  show a newer state.
- **Fault-tolerant.** A project with a missing or corrupt `state.json` or
  `config.json` becomes an entry with `ok: false` and an `error`. The rest of the
  document is still produced.
- **Local only.** Projects come from the `projects/` directory of the runtime
  homes on this machine. Nothing is fetched from a remote service.
- **No secrets.** The document contains paths, task identities, titles, states
  and the status reasons that the text status already shows. It contains no
  environment values, tokens or configuration secrets.

## Discovery

The runtime homes are searched in the order that `project-context.ps1` prefers
them:

1. `CLAUDE_FACTORY_HOME` when it is set, otherwise `%LOCALAPPDATA%\ClaudeFactory`.
2. The legacy `runtime/` directory of the plugin checkout, also when
   `CLAUDE_FACTORY_HOME` is set: factories started before it was set may still
   live there.

Every directory under `<home>/projects/` is one factory. Hidden directories
(names that start with `.`), such as maintenance copies, are skipped. A project
key found in two homes is reported once, from the first home, and the later copy
is listed in `machine.shadowedProjects`.

A project's repository path is the first candidate whose project key equals the
directory name. The candidates are `repositoryRoot` in the orchestrator session
files, the recorded task worktrees, and the repository next to the
`.claude-factory-worktrees/<key>` container. If no candidate matches,
`repositoryPath` is `null`, and the name comes from the project key.

## Titles

`title` is the name to show for a factory. It follows the session-name alias
rule: `orchestrator.name` of the project's `config.json` when it is a string
other than the old default `Claude Factory Orchestrator`; otherwise the
repository folder name; otherwise `name`. The configured name is published as
one line: control characters, line breaks, the line and paragraph separators
(U+2028, U+2029) and the bidirectional embeddings, overrides and isolates
(U+202A-U+202E, U+2066-U+2069) become spaces, runs of spaces collapse, the ends
are trimmed and it is cut to at most 64 characters. A name that is empty after
that or has no letter, digit, symbol or punctuation left (for example only
U+200B or U+FEFF), and a missing or unreadable `config.json`, give the fallback
title. `name` and `projectId` keep their
meaning, so readers that do not know `title` are unaffected.

## Old factory records

A readable project whose repository path cannot be determined, or whose
repository folder no longer exists, is an old factory record: `orphaned` is
`true` and `orphanReason` is `repository-unknown` or `repository-missing`. It
stays in the document, with all its fields, so tools can still see it. A stopped
or dead scheduler, or an old state, never makes a record orphaned. A project
with `ok: false` is never marked: its state could not be checked, so it stays a
visible error, even when its repository is unknown: an entry is marked only
after its whole read succeeds. The status only reports this; it never removes a
record. To remove one, use `factory purge record <projectId>` (README, "Safe
cleanup"): it previews first, refuses a record with a live process, needs
`-AllCopies` when `machine.shadowedProjects` lists a copy of the same ID,
`-Force` when any copy's state was written within the last 7 days (whatever its
`orphanReason`: a repository on an unplugged drive reads as missing) or, once it
is older, when any copy has `recordedActive: true`, and
`-IncludePluginRuntime` for a copy in a home that `machine.pluginRuntimeHomes`
lists.

## Schema version 1

`schemaVersion` changes only when a field is removed or renamed, or when its
meaning changes. New fields can appear in the same version, so readers should
ignore fields they do not know.

### Document

| Field | Type | Meaning |
| --- | --- | --- |
| `schemaVersion` | integer | `1`. |
| `generatedAt` | string | UTC ISO 8601 time with `Z`. |
| `scope` | string | `all` for `--all`, otherwise `project`. |
| `machine` | object | Machine-level data, below. |
| `projects` | array | One project entry per factory, by home and then `projectId`. |

### `machine`

| Field | Type | Meaning |
| --- | --- | --- |
| `pluginVersion` | string or null | Version from `MANIFEST.json`. |
| `runtimeHomes` | array of strings | Runtime homes that were searched. |
| `pluginRuntimeHomes` | array of strings | The runtime homes that lie in a plugin checkout (its `runtime/` folder), which the plugin repository protects. |
| `shadowedProjects` | array | `projectId`, `runtimeHome` and `shadowedBy` (the home that won) of each duplicate project key, with `orphanReason` (`repository-unknown`, `repository-missing` or `null`, also when it cannot be read) and `stateWrittenAt` (UTC ISO 8601, `null` without a `state.json`) of that copy, and its `recordedActive` as in the project entry (`null` when it cannot be read). |
| `projectCount` | integer | Number of project entries, including errors. |
| `errorCount` | integer | Entries with `ok: false`. |
| `orphanedCount` | integer | Entries with `orphaned: true`. They are also counted in the other machine fields. |
| `runningCount`, `idleCount` | integer | Readable projects by `state`. |
| `activeWorkers` | integer | Sum of `capacity.activeWorkers`. |
| `operatorItems`, `orchestratorItems` | integer | Sums of the projects' items. |

### Project entry

Every entry has `projectId` (the runtime directory name), `name`, `title`
(see [Titles](#titles)), `repositoryPath` (string or null), `runtimeHome`,
`configRepo` (the `repo` of its `config.json` as one line, or null when it is
empty, missing or unreadable),
`orphaned` (boolean), `orphanReason` (`repository-unknown`,
`repository-missing` or null; see [Old factory records](#old-factory-records)),
`recordedActive` (for an orphaned entry, whether its ledger still records a task
or session as active; otherwise null), `ok` and `error`. When `ok` is `false`,
`error.message` explains the failure and no other fields are present.
A readable project also has these fields:

| Field | Type | Meaning |
| --- | --- | --- |
| `state` | string | `running` while a worker session holds a coding slot, also when the factory is paused; otherwise `idle`. |
| `activity` | string | The text header word: `working`, `idle` or `paused`. |
| `active`, `paused` | boolean | Saved factory switches. |
| `scheduler` | object | Scheduler health, below. |
| `freshness` | object | Age of the saved state, below. |
| `capacity` | object | `limit` (configured `codingConcurrency`), `activeWorkers`, `available`. |
| `counts` | object | `unfinished`, `nativeRunnable`, `blocked`, `aiActions`, `humanDecisions`, `operatorItems`, `orchestratorItems`. |
| `boardIntake` | object | The text status's `board intake` lines as data. `notice` (string or null): no working board intake, or an autopilot setting that refuses pickup. `failedPickups`: `count` of autopilot pickups that ended as `intake.failed` and were not added by hand since, `claimed` (how many of them have a board marker and nothing queued) and `latestTicketIds` (at most three Asana ticket ids, newest first; never ticket text). |
| `tasks` | array | Every unfinished task (status other than `done`). |
| `finishedTasks` | array | The newest 50 finished tasks, newest first: the done tasks of the ledger and the rows of the completed archive (`archive/completed-tasks.jsonl`, tasks cleaned up or rejected). Each has `taskId`, `title` (one line of at most 220 characters), `status` (`done` or `rejected`) and `finishedAt` (UTC time or null). A ledger task wins over an archive row of the same ID. An unreadable archive leaves the ledger's tasks. |
| `operatorItems` | array | Attention events the operator decides, below. |
| `orchestratorItems` | array | Attention events the AI orchestrator handles, below. |

`counts.operatorItems` equals `counts.humanDecisions`, and
`counts.orchestratorItems` equals `counts.aiActions`: the text status header
shows the same two numbers.

### `scheduler`

| Field | Type | Meaning |
| --- | --- | --- |
| `recordedStatus` | string | Saved status: `running`, `busy`, `failed` or `stopped`. It is not proof of a live process; see `health`. |
| `health` | string | `healthy`, `failing`, `stale`, `dead` or `stopped`, below. |
| `alive` | boolean | The recorded PID runs with the recorded start time. |
| `pid` | integer or null | Recorded process ID. |
| `activity` | string | `idle`, `reconciling`, `integrating`, `launching` or `opening-pr`. |
| `lastTickAt`, `heartbeatAt` | string or null | UTC times. The heartbeat includes the scheduler heartbeat file of the same process. |
| `heartbeatAgeSeconds` | integer or null | Age of `heartbeatAt`. |
| `staleAfterSeconds` | integer | The larger of 120 and four tick intervals. |
| `lastError` | string or null | Last recorded tick error. |
| `failureCount` | integer | Consecutive failed ticks. |
| `actionRequired` | boolean | Runnable work while the factory is paused or the scheduler is not alive. |
| `summary` | string | The scheduler phrase of the text status header. When `health` is `dead`, it reads `native dead (...)` instead of a saved running or sleeping phrase; when `stale`, it adds the heartbeat age. |

`health` is derived as follows:

- `healthy`: alive, the heartbeat is fresh, and ticks do not fail persistently.
- `failing`: alive with persistent tick failures, the `PROBLEMS` row of the text
  status.
- `stale`: alive, but the heartbeat is missing or older than `staleAfterSeconds`.
- `dead`: not alive, and the saved status is not `stopped`. The process ended
  without a clean stop.
- `stopped`: not alive, and the saved status is `stopped`.

### `freshness`

| Field | Type | Meaning |
| --- | --- | --- |
| `stateWrittenAt` | string | UTC time `state.json` was last written. |
| `stateAgeSeconds` | integer | Time since then. |
| `reconciled` | boolean | Always `false`: this command never reconciles. |
| `keptCurrent` | boolean | `true` only when the scheduler is `healthy`. A live scheduler reconciles active sessions on every tick and the rest at least every five minutes. When `false`, the saved state can lag behind its sessions; `factory status` reconciles it. |

### Task

| Field | Type | Meaning |
| --- | --- | --- |
| `taskId`, `title` | string | Task identity. |
| `status` | string | Saved lifecycle status, for example `awaiting-review`. |
| `stage` | string | Effective status of the text status, for example `my-call`, `awaiting-approval`, `review-pending`, `merge-gate` or `session-blocked`. |
| `label` | string | The row label of the text status, for example `GO`, `MY CALL` or `SYNC`. |
| `group` | string | The text status group: `Needs your action`, `Working`, `Waiting`, `Problems` or `Other`. |
| `stateText` | string | The text status `State:` phrase. |
| `createdAt`, `updatedAt` | string or null | Saved UTC times. |
| `ageSeconds` | integer or null | Time since `createdAt`. |
| `stageAgeSeconds` | integer or null | Time since `updatedAt`. |
| `waitingOn` | string | What the task waits on, below. |
| `owner` | string | Who acts next: `operator`, `orchestrator`, `factory`, `worker`, `ci` or `none`. |
| `attention` | string or null | Kind of the attention event that set `waitingOn`, for example `my-call` or `worker-session-blocked`. |
| `prerequisites` | object or null | ROCK launch check of a queued ROCK task, below; `null` for other tasks. |
| `reason` | string or null | The text status reason, limited to 4096 characters. |
| `nextAction` | string or null | The text status `Next in orchestrator` command. |

When the task has an attention event, `waitingOn` comes from its kind and
`owner` from its audience: `operator` for a human decision, `orchestrator` for
an AI action. An operator event wins over an orchestrator event, and both over
a CI event. Without an event, the stage decides and `owner` is never `operator`.

| `waitingOn` | Attention kinds, or stage without an event |
| --- | --- |
| `question` | `asana-question`, `awaiting-input`; a ROCK question that its coordinator answers (`owner` `orchestrator`). |
| `review` | `awaiting-review` (no reviewer yet, orchestrator), `review-failed`, `review-blocked`, `review-changes-required` (operator). |
| `automatic-review` | Stage `review-pending`: the configured AI reviewer runs it (`owner` `factory`). |
| `go` | `awaiting-approval` (operator), `auto-go` (orchestrator, under the persisted auto-go policy). |
| `my-call` | `my-call`. |
| `merge-gate` | `merge-gate`. |
| `blocked` | `blocked`, `worker-session-blocked`, `permission-prompt-exhausted`, `stalled-launch`, `prompt-stall`. A permission prompt is the operator's, as is a `prompt-stall` (a live session that has not reached its worker prompt); other blocks go to the orchestrator first. |
| `failed` | `failed` (orchestrator), `pr-failed` (operator). |
| `handoff` | `local-ready`, `pr-ready`: the operator or team owns the retained branch or PR. |
| `sync` | `sync-required`; stage `syncing`. |
| `held`, `rejected` | `worker-stopped`; stages `held` and `rejected` (`owner` `none`: parked until someone resumes it). |
| `cleanup` | `cleanup-interrupted`. |
| `integration` | `pr-opening`; stages `approved`, `integrating`, `production`, `cleaning`. |
| `ci` | `publication-ci`, `ci-monitor`; stage `pr-checks`. |
| `worker` | Stages `starting`, `planning`, `running` and `review-session-active` (a finishing worker session). |
| `prerequisite` | Queued, and the ROCK launch check is not ready. |
| `capacity` | Queued while every coding slot is taken. |
| `scheduler` | Queued while the factory is paused or inactive, or the scheduler is not alive or is about to launch it. |
| `none` | Nothing above applies. |

A queued task checks `scheduler` first, then `prerequisite`, then `capacity`.

### `prerequisites`

The same `Test-FactoryRockTaskLaunchPrerequisites` check that the scheduler
runs before a launch. It reads ROCK configuration, memory and the prerequisite
ledgers, and writes nothing.

| Field | Type | Meaning |
| --- | --- | --- |
| `checked` | boolean | The check ran. |
| `ready` | boolean or null | Its result; `null` when it did not run. |
| `skipped` | string or null | `repository-unresolved` when `repositoryPath` is `null`, or `check-unavailable` when ROCK support could not load. A skipped check never reports `prerequisite`. |
| `blockers` | array of strings | Unmet prerequisites as the check reports them. |

### Operator and orchestrator items

`operatorItems` lists every event behind the text `human decisions` count, and
`orchestratorItems` every event behind `AI actions`, in the same order. Project
events, such as a stopped scheduler or attention consumer, have no `taskId`.

| Field | Type | Meaning |
| --- | --- | --- |
| `type` | string | The `waitingOn` value of its kind, for example `question`, `review`, `go`, `my-call`, `merge-gate`, `blocked`, `failed` or `handoff`. Another kind keeps its own name, for example `scheduler`. |
| `kind` | string | The attention event kind. |
| `taskId` | string or null | Task identity, or `null` for a project event. |
| `title` | string | Task title or event subject. |
| `stage`, `label` | string or null | As in the task, when it is unfinished. |
| `since` | string or null | When the event began. |
| `reason` | string or null | The event reason, limited to 4096 characters. |
| `command` | string or null | The command the event suggests. |

## Example

```json
{
  "schemaVersion": 1,
  "generatedAt": "2026-12-17T15:25:22.1033541Z",
  "scope": "all",
  "machine": { "pluginVersion": "4.0.0", "runtimeHomes": ["C:\\FactoryRuntime", "C:\\src\\ai-factory-plugin\\runtime"],
    "pluginRuntimeHomes": ["C:\\src\\ai-factory-plugin\\runtime"], "shadowedProjects": [], "projectCount": 2, "errorCount": 1, "orphanedCount": 0, "runningCount": 0, "idleCount": 1,
    "activeWorkers": 0, "operatorItems": 1, "orchestratorItems": 0 },
  "projects": [
    { "projectId": "example-0a1b2c3d", "name": "example", "title": "Example", "repositoryPath": "C:\\src\\example",
      "runtimeHome": "C:\\FactoryRuntime", "orphaned": false, "orphanReason": null, "ok": true, "error": null,
      "state": "idle", "activity": "idle", "active": true, "paused": false,
      "scheduler": { "recordedStatus": "running", "health": "healthy", "alive": true, "pid": 4242, "activity": "idle",
        "lastTickAt": "2026-12-17T15:25:20Z", "heartbeatAt": "2026-12-17T15:25:20Z", "heartbeatAgeSeconds": 2,
        "staleAfterSeconds": 120, "lastError": null, "failureCount": 0, "actionRequired": false,
        "summary": "native sleeping; waiting for human decision (1) (PID 4242)" },
      "freshness": { "stateWrittenAt": "2026-12-17T15:25:20.4410000Z", "stateAgeSeconds": 2, "reconciled": false, "keptCurrent": true },
      "capacity": { "limit": 3, "activeWorkers": 0, "available": 3 },
      "counts": { "unfinished": 1, "nativeRunnable": 0, "blocked": 0, "aiActions": 0, "humanDecisions": 1,
        "operatorItems": 1, "orchestratorItems": 0 },
      "tasks": [ { "taskId": "42", "title": "Add export", "status": "awaiting-review", "stage": "awaiting-approval",
        "label": "GO", "group": "Needs your action", "stateText": "approved review is waiting for your go decision",
        "createdAt": "2026-12-17T13:00:00Z", "updatedAt": "2026-12-17T15:00:00Z", "ageSeconds": 8722,
        "stageAgeSeconds": 1522, "waitingOn": "go", "owner": "operator", "attention": "awaiting-approval",
        "prerequisites": null, "reason": null, "nextAction": "factory go 42" } ],
      "operatorItems": [ { "type": "go", "kind": "awaiting-approval", "taskId": "42", "title": "Add export",
        "stage": "awaiting-approval", "label": "GO", "since": "2026-12-17T15:00:00Z",
        "reason": "The current commit has an approved review and is waiting for the operator's go decision.",
        "command": "factory go 42" } ],
      "orchestratorItems": [] },
    { "projectId": "broken-0badf00d", "name": "broken", "title": "broken", "repositoryPath": null,
      "runtimeHome": "C:\\FactoryRuntime", "orphaned": false, "orphanReason": null, "ok": false,
      "error": { "message": "state.json is missing." } }
  ]
}
```

The regression test is `tests/factory-status-json.tests.ps1`.

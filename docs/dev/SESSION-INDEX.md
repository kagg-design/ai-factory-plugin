# Session index

Factory records, for every task attempt, which orchestrator and worker
sessions belong to it and where their transcripts are on this machine. The
index stores paths only. Transcripts stay where each engine wrote them and are
never copied, moved, rewritten or sent anywhere.

## Storage

One file per task in the project's private data directory:

```text
<projectData>/session-index/<task-artifact-name>.json
<projectData>/session-index/backfill.json
```

`<task-artifact-name>` is the same safe name the task's other artifacts use.
Every write goes through `Write-FactoryJsonAtomic` under a dedicated
`<projectKey>.session-index` mutex. The index lock never takes the task
ledger lock, so a writer that holds the ledger lock cannot deadlock.

```json
{
  "version": 1,
  "taskId": "T-42",
  "updatedAt": "2026-12-17T15:30:20.5678609Z",
  "entries": [
    {
      "taskId": "T-42",
      "attempt": 1,
      "role": "worker",
      "engine": "claude",
      "sessionId": "<session-uuid>",
      "transcriptPath": "D:\\claude-home\\projects\\D--worktrees-worker-t-42-a1\\<session-uuid>.jsonl",
      "startedAt": "2026-12-01T10:05:01.0000000Z",
      "endedAt": "2026-12-01T11:00:00.0000000Z",
      "backgroundId": "bg1",
      "source": "launch"
    }
  ]
}
```

| Field | Meaning |
| --- | --- |
| `taskId`, `attempt` | Task and its attempt number (`attempts` in the ledger). `attempt` is `null` only for a backfilled session whose attempt no record proves. |
| `role` | `orchestrator`, `worker` or `reviewer`. Reviewers are one-shot model calls without a transcript today, so no reviewer entries are written yet. |
| `engine` | `claude`, `codex` or `gemini` (the Google runtime). |
| `sessionId` | Claude conversation UUID, Codex thread ID or Google session ID. It can be `null` until reconciliation learns it. |
| `transcriptPath` | Absolute transcript path, or `null` when the engine's own store is searched at read time. Only paths under the Factory sessions folder, the Claude projects folder (`<CLAUDE_CONFIG_DIR or ~/.claude>/projects`) or `CODEX_HOME` (`~/.codex` by default) are recorded. |
| `startedAt`, `endedAt` | UTC round-trip timestamps. `endedAt` is `null` while the session or attempt is open. |
| `backgroundId` | Claude background ID or the Codex process ID label. It matches a launch entry before its `sessionId` is known. |
| `source` | Where the entry came from: `launch`, `reconcile`, `resume`, `runner`, `orchestrator-start` or `backfill`. |

A resumed session that writes a new transcript file, such as a Codex commit size
correction, gets a further entry with the same `sessionId`. The previous entry
of that session is closed. The earliest known `startedAt` and the first
recorded `endedAt` are kept; a resumed Claude or Codex session reopens its
entry.

## Write points

| Point | What is recorded |
| --- | --- |
| `start-worker-session.ps1` | After the session is recorded in the ledger: closes earlier attempts, records the worker and links the current orchestrator. The first attempt's orchestrator window starts at task creation. `worker-launch.ps1` only starts the Claude process. Its caller records the launch, because only the caller knows the task and attempt. |
| `reconcile-worker-sessions.ps1` | After each pass, outside the ledger lock: fills in session IDs and transcript paths, records ends and closes finished (`done`/`rejected`) tasks once. Each full pass also runs one bounded backfill chunk until the backfill is complete. |
| `resume-codex-worker.ps1` | The interactive resume of the same Codex thread. |
| `google-worker-runner.ps1` | The runner log as the Google worker transcript, its start and its end. |
| `orchestrator-session.ps1`, `start-factory.ps1`, `codex-orchestrator.ps1`, `google-orchestrator.ps1` | A started, attached, respawned or resumed orchestrator is linked to the current attempt of every open task. A different orchestrator session closes the previous orchestrator entry. |

Index failures are written to standard error and never fail a launch, resume or
reconciliation.

## Backfill

Tasks that ran before the index existed are backfilled in bounded chunks. Each
full reconciliation handles at most 25 tasks or about 2 seconds of work, in
task ID order, so `factory status` and scheduler ticks are never blocked by a
large project. `backfill.json` records the progress after every task:

```json
{ "version": 2, "startedAt": "...", "cursor": "T-41", "tasks": 41, "entries": 96, "warnings": [], "completedAt": null }
```

`cursor` is the last finished task ID. An interrupted chunk resumes after it;
the index writes are idempotent, so a repeated task changes nothing.
`completedAt` is set once every task is done, and the backfill then stops.
`Invoke-FactorySessionIndexBackfill -Force` starts over.

The backfill reads only Factory's own records:

- worker event history (`events/<task>/history/*.json`): session IDs, transcript
  paths and the first and last capture time of each session;
- Google worker requests (`sessions/<task>-a<N>-google.json`), which name the
  attempt and the runner log;
- Codex transcript names (`<task>-a<N>-codex.jsonl`), which name the attempt;
- the task's current recorded session and launch time;
- orchestrator rotation records and the current orchestrator identity.

A link is recorded only when these records prove it:

- A Claude worker session gets an attempt when it is the task's recorded
  session, first appeared after the current attempt was launched, belongs to a
  task with one attempt, or ended before the launch of a second attempt.
  Otherwise its `attempt` stays `null` and it gets no orchestrator link.
- An orchestrator session is active from its rotation record's `activatedAt`
  to the next rotation of the same runtime. The current session is active from
  its activation, or from its identity record when no rotation opened it. The
  session before the first rotation has no known start and is never linked.
  An orchestrator is linked to an attempt when such an interval overlaps the
  attempt.

## Reading

`Get-FactoryTaskConversation -Context $context -TaskId <id> [-Offset 0] [-Limit 500]`
(in `scripts/session-transcripts.ps1`) and the read-only CLI command return the
same JSON:

```powershell
factory sessions <task-id> [--limit 500] [--offset 0]
```

The command does not reconcile. Run `factory status` first to index sessions
that started since the last reconciliation.

```json
{
  "taskId": "T-9",
  "generatedAt": "2026-12-17T15:26:32.8129392Z",
  "indexed": true,
  "sessions": [
    { "role": "worker", "engine": "claude", "attempt": 1, "sessionId": "c1", "status": "ok",
      "transcriptPath": "...", "messageCount": 4, "partialLastLine": false, "skippedLines": 0,
      "outsideWindow": 0, "untimed": 0 }
  ],
  "missing": [
    { "sessionId": "c2", "role": "worker", "attempt": 2,
      "transcriptPath": "...", "reason": "Transcript file is missing." }
  ],
  "unscoped": [
    { "sessionId": "0123456789abcdef0123456789abcdef", "role": "orchestrator", "attempt": 2, "transcriptPath": "...",
      "reason": "Google orchestrator turns have no timestamps and cannot be limited to this attempt." }
  ],
  "paging": { "offset": 0, "limit": 500, "returned": 4, "total": 4, "nextOffset": null },
  "messages": [
    { "anchor": "c1:0:2", "sessionRole": "worker", "engine": "claude", "attempt": 1, "sessionId": "c1",
      "role": "assistant", "timestamp": "2026-12-01T10:00:05.000Z", "text": "Checking the tree",
      "tools": [ { "name": "Bash", "input": "git status --short", "outputLength": 15 } ] }
  ]
}
```

- `role` is the speaker: `user`, `assistant` or `system`. `sessionRole` is the
  session's role in the task.
- `anchor` is `<sessionId>:<segment>:<line>`. `segment` is the number, among
  entries of the same session in index order, of the first entry that reads the
  transcript. `line` is the 1-based transcript line. A Codex rollout uses the
  segment `rollout`. Append-only transcripts therefore keep their anchors
  across reads, and a transcript shared by several attempts gives each turn one
  anchor.
- Tool steps are summarized: the tool name, a single-line input summary of at
  most 160 characters, and the length of its output. Output itself is never
  returned. A turn that only returns tool results is folded into its step.
  Thinking and reasoning blocks are omitted.
- Messages are merged across sessions by timestamp, while each transcript keeps
  its own order. A worker message without a timestamp uses the previous
  timestamp of its session, or the session start.
- The output is one page of the merged conversation: `-Limit` messages
  (1-5000, default 500; the CLI's `--limit` accepts 1-1000) from `-Offset`
  (`--offset`). `paging.total` counts all messages and
  `paging.nextOffset` names the next page, or is `null` on the last one.

Each session has a `status`:

| Status | Meaning |
| --- | --- |
| `ok` | The transcript was read. |
| `superseded` | Another worker entry already reads the same transcript, such as a Codex rollout that holds every turn of a thread. |
| `missing` | No path is recorded or discoverable, or the file does not exist. Listed in `missing`. |
| `rejected` | The recorded path is outside the Factory sessions folder, the Claude projects folder and `CODEX_HOME`. The file is not opened. Listed in `missing`. |
| `unreadable` | Opening or reading failed. Listed in `missing` with the error. |
| `unscoped` | A Google orchestrator conversation. Its turns have no timestamps, so they cannot be assigned to an attempt and are not returned. Listed in `unscoped`. |

### Orchestrator windows

An orchestrator serves many tasks. Each orchestrator entry keeps only the turns
inside its own `startedAt`..`endedAt` window, and a turn belongs to the first
attempt whose window holds it. When several attempts share one transcript, such
as one Codex orchestrator thread, the file is still read once.
`outsideWindow` counts the turns of that transcript outside every window of the
task, and `untimed` counts turns without any timestamp, which are not returned.

### Large and running transcripts

Each transcript is opened once per read, with shared access so a running
session can keep appending, and streamed line by line. Only the compact
messages are kept, never the whole file or tool output. For an orchestrator
transcript, lines outside every window are skipped after reading only their
top-level timestamp: as text when the `"timestamp":"` key occurs once in the
line, otherwise by parsing the line. Each line is handled in one loop without a
function call per line, so a transcript with a hundred thousand lines outside
the task's windows is read in seconds. A final line without a newline is a running write. In a
JSONL transcript it is parsed if it is already complete JSON, and otherwise
skipped and reported as `partialLastLine`; in a runner log it is skipped and
reported. Other malformed lines are counted in `skippedLines`.

### Transcript formats

| Engine | Source | Parsing |
| --- | --- | --- |
| Claude | Claude project JSONL. When no path is recorded, `<CLAUDE_CONFIG_DIR or ~/.claude>/projects/*/<sessionId>.jsonl`. | `user` and `assistant` lines; `text`, `tool_use` and `tool_result` blocks. Meta and summary lines are skipped. |
| Codex | `codex exec --json` events written by Factory, or the native rollout `<CODEX_HOME or ~/.codex>/sessions/**/rollout-*-<threadId>.jsonl`. | Exec: `agent_message` and tool items such as `command_execution`, joined by item ID. Rollout: `message`, `function_call` and `*_output` items, joined by call ID. When a rollout exists it holds every turn of the thread, including interactive resumes. |
| Gemini | Google worker runner log `sessions/<task>-a<N>-google.log`; Google orchestrator `sessions/google-orchestrator-<id>.json`. | Runner log: each line is a `system` message. The worker result itself remains a worker event. The orchestrator conversation is reported as `unscoped` and not parsed. |

The reader opens transcripts and lists the Claude and Codex session folders by
name. It does not open environment or credential files. It adds no redaction
beyond what each engine already applies, so treat the output as being as
private as the transcripts.

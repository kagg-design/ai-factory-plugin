# Factory question records

Orchestrators, workers and the ROCK coordinator publish operator questions
as structured records instead of free chat text. A record lists numbered
questions, each with a proposed answer, so the operator answers Yes, No or
Other. The console inbox reads them with `factory question list --json`.

Implementation: `scripts/factory-questions.ps1` (library) and
`scripts/question-record.ps1` (PowerShell entry point). Tests:
`tests/question-records.tests.ps1`, `tests/question-answer.tests.ps1`,
`tests/question-cli.tests.ps1` and the question record block of
`tests/rock-direct.tests.ps1`.

## Store

Each factory keeps one store in its private runtime directory:

```text
<projectData>/questions/records.json
```

Writers hold the project mutex and replace the file with
`Write-FactoryJsonAtomic`, so concurrent publishers never lose or corrupt a
record. Readers take no lock. A store with another `schemaVersion` is refused
and left unchanged.

## Schema, version 1

```json
{
  "schemaVersion": 1,
  "records": [
    {
      "id": "qr-1f0c9a2b3c4d5e6f",
      "projectId": "repository-8bbcf69d",
      "taskId": "9000000000000001",
      "storyGid": "rock:5d1c...",
      "attempt": 1,
      "sessionId": "1f2e3d4c",
      "source": "worker",
      "requiresHuman": true,
      "context": "Cache layer",
      "createdAt": "2026-12-19T10:00:00.0000000Z",
      "updatedAt": "2026-12-19T10:05:00.0000000Z",
      "status": "open",
      "questions": [
        { "number": 1, "id": "q-9a8b7c6d5e4f3a2b", "text": "Use Redis?", "proposedAnswer": "Yes, Redis 7",
          "answeredBefore": true,
          "previousAnswer": { "recordId": "qr-0a1b2c3d4e5f6a7b", "attempt": 0, "answeredAt": "2026-12-18T09:00:00.0000000Z", "choice": "yes", "text": "" } },
        { "number": 2, "id": "q-0b1c2d3e4f5a6b7c", "text": "ROCK coordinator: Confirm the TTL.", "proposedAnswer": "Option A, the worker's suggested default.",
          "rockId": "100", "rockQuestionId": "<64 hex>/ask-ttl", "rockQuestionIds": ["<64 hex>/ask-ttl"] }
      ],
      "answer": null,
      "closedAt": null,
      "closeReason": null
    }
  ]
}
```

| Field | Meaning |
|---|---|
| `id` | `qr-` and 16 hex characters of SHA-256 over task ID, `storyGid` and attempt. One record per task, native question and attempt. |
| `projectId` | The factory's project key, the name of `<projectData>`. |
| `taskId`, `attempt` | The ledger task and its `attempts` value when the record was created. |
| `sessionId` | The worker session of the task when the record was created, or empty. The record's events carry it. |
| `requiresHuman` | The pending ROCK question's `requiresHuman`, for the console. Only `answer-task.ps1` enforces who may answer. |
| `storyGid` | The native question the worker waits on: the `storyGid` of a direct ROCK question (`asanaQuestion.channel = rock`), or empty for a local blocked result. |
| `source` | Who first published it: `worker`, `orchestrator` or `rock-coordinator`. |
| `context` | Short context, at most 2000 characters. |
| `status` | `open`, `answered` or `withdrawn`. |
| `questions` | Ordered, numbered from 1. `id` is `q-` and 16 hex characters of SHA-256 over the task ID and the normalized question key. `text` and `proposedAnswer` are required, at most 2000 characters each. `rockId` and `rockQuestionId` name the latest coordinator escalation a question came from, `rockQuestionIds` every escalation merged into it; only the coordinator path sets them. `answeredBefore` and `previousAnswer` (`recordId`, `attempt`, `answeredAt`, `choice`, `text`) mark a question answered in an earlier record of the task. |
| `answer` | After an answer: `answeredAt`, `actor` (`operator`), `note`, `answerHash` (the SHA-256 that `answer-task.ps1` recorded) and `questions` with `number`, `id`, `choice` (`yes`, `no`, `other`) and `text`. |
| `closedAt`, `closeReason` | When and why the record closed: `answered`; `superseded` by a newer record of the task; `answered-elsewhere` when another route (`factory answer`, `factory rock answer`, a ROCK coordinator answer) answered the task and moved it to a later attempt; `task-done`, `task-rejected` or `task-removed` when the task finished, was rejected or left the ledger; or the reason given to withdraw. |

Consumers ignore unknown fields; `schemaVersion` increases for any
incompatible change. Text that looks like a credential (private keys, GitHub,
OpenAI-style, Slack, AWS or Asana tokens) is refused, and so is text with a
character a reader would not see: Unicode controls (Cc), format characters (Cf,
such as zero-width, bidirectional, soft hyphen, word joiner and the Unicode
Tags U+E0000-E007F), line and paragraph separators (Zl, Zp), private use
(Co), unassigned (Cn) and lone surrogates. Context, question text and
proposed answer may keep tab, CR and LF; an answer and its note are one line.
Records never hold
secrets; events hold only identifiers.

## Stable IDs and merging

The question key is an explicit `key` supplied by the publisher, otherwise the
question text. It is normalized to lower case with single spaces and no
trailing punctuation, so `Use Redis?` and `use  redis` are one question.

Publishing questions for a task:

1. A record already answered for the same task, native question and
   attempt is never reopened: publishing to it returns `already-answered`.
   A new native question (another `storyGid` or attempt) always gets its
   record. A question answered in an earlier record of the task is asked
   again there, with `answeredBefore`, `previousAnswer`, and the earlier
   answer as its proposal: the proposal it accepted for `yes`, `No to the
   earlier proposal: ...` for `no`, the operator's text for `other`.
2. An open record with the same ID (same task, native question and attempt)
   is updated in place: a known question gets the new text and proposed
   answer, a new one is appended with the next number, a non-empty context
   replaces the old one. An identical republish changes nothing
   (`unchanged`).
3. Otherwise a new record is created and any other open record of the task is
   withdrawn as `superseded`, because the task no longer waits on it.

A record that is already answered is never reopened. A legacy Asana-channel
question (`asanaQuestion.channel = asana`) gets no record: it stays in Asana.
A task that is `done` or `rejected` gets no new record.

## Closing without a record answer

- `answer-task.ps1`, after its ledger write and best effort, withdraws the
  task's open records of earlier attempts as `answered-elsewhere`. It skips
  this when the answer comes from `factory question answer`, which closes
  its own record as `answered`.
- Each scheduler tick withdraws open records whose task is `done`
  (`task-done`), `rejected` (`task-rejected`) or gone from the ledger
  (`task-removed`, also a discarded task). It reads the store and
  `state.json` without the lock and takes the project lock only when some
  open record's task has left the queue, so records that still wait cost a
  tick no lock.

## Who publishes

| Path | Source | Notes |
|---|---|---|
| `asana-question.ps1` for a direct ROCK task | `worker` | After the ROCK question is saved. `-ProposedAnswer` is the recommendation; without it, the suggested default option. `-QuestionKey` is the optional key. Text over 2000 characters is shortened and ends with `…`. Repeating the same question merges. A failed publish only warns: ROCK delivery does not depend on the record. |
| ROCK coordinator `escalate` action of an owned worker Question event | `rock-coordinator` | Merges into the record of that question as `ROCK coordinator: <text>`, proposing the worker's suggested default. A repeat escalation with the same text joins `rockQuestionIds`. Skipped when the task no longer waits on that question. |
| `factory question publish --file` | `orchestrator`, or `worker` from the file | For orchestrators, for example on a local blocked task. From a worker shell (`CLAUDE_FACTORY_TASK_ID` set) the source is always `worker`, and a `taskId` other than that task, or none, is refused. `rock-coordinator` is refused. |

Records never leave the factory. They are never posted to Asana, to the
ticket's reporter or to any other person.

## Answer contract

```pwsh
factory question answer qr-1f0c9a2b3c4d5e6f --q1 yes --q2 other:"Use 300 seconds" --note "Yes, except item 2"
```

- Every question is answered: `yes` or `no` to its proposed answer, or
  `other:TEXT` with non-empty text. Unknown, repeated or missing question
  numbers are refused. `--note` is an optional overall note.
- Stale answers are refused: the record is not open, the task is gone, its
  attempt changed, it is in Asana mode, it has a commit, its worker is not
  blocked (`workerResult.status = blocked`, task `blocked`, `held` or
  `awaiting-input`), or it no longer waits on the record's question (another
  `storyGid`, or for a local record, a question record appeared or the
  blocked result was already answered).
- The answer is rendered as text (each question, its proposal, the choice and
  the note) and delivered through `answer-task.ps1`, the existing native
  answer path, with operator attribution: `-FromRock -RockOperator` for a
  ROCK question, otherwise the local path under the `operator` actor. The
  native path keeps its own checks; requiresHuman and ROCK ownership rules
  are unchanged. A worker shell (`CLAUDE_FACTORY_TASK_ID` set) cannot
  answer: the answer would be attributed to the operator. An orchestrator
  relays the operator's answer. `answer-task.ps1 -ExpectedAttempt` rechecks the attempt
  under the project mutex, so of two concurrent answers to one attempt only
  the first reaches the worker.
- The record closes as `answered` only after the native path accepted the
  answer, and drops out of the open list. Escalations it covered are marked
  answered in ROCK memory, after the checks
  `Resolve-FactoryRockAnswerCorrelation` makes: the source event belongs to
  the owning ROCK (`payload.owner`), its `rockId` is the pending question's,
  the escalate action is in its results and receipts, and it is this task's
  question. The operator decision is recorded once, under the answer's ROCK
  action ID `operator:question-record:<recordId>`, which
  `Sync-FactoryRockTaskEvents` does not add again. If the process dies between
  delivery and close, the record stays open and lists as not answerable;
  withdraw it.

An answer approves nothing else: GO and merge gates need their own approval.

## Events

Record transitions are appended with the event log API
(`docs/dev/FACTORY-EVENT-LOG.md`). They are written outside a ledger commit,
so they carry no `seq`, and they never contain question, context or answer
text.

| Type | When | Actor | `data` |
|---|---|---|---|
| `question-record.asked` | A record was created. | the publisher (`worker` for a worker question, `orchestrator` for the coordinator or an orchestrator CLI) | `recordId`, `source`, `storyGid`, `questionIds` |
| `question-record.updated` | A republish merged into the open record. | the publisher | same, `questionIds` of the changed or added questions |
| `question-record.answered` | The native path accepted an answer. | `operator` | same, plus `answerHash` |
| `question-record.withdrawn` | Withdrawn by hand, superseded, answered elsewhere, or closed for a finished task. | the caller; `factory` for the scheduler | same; an automatic close adds `closeReason` |

`taskId`, `attempt` and `sessionId` are those of the record's asking attempt
(its `attempt` and `sessionId`), also for a withdrawal in a later attempt. The
ledger's own `question.asked` and `question.answered` events are unchanged.

## CLI

```pwsh
factory question list [--json] [--all]
factory question publish --file RECORD_JSON
factory question answer RECORD_ID --q1 yes|no|other:TEXT ... [--note TEXT]
factory question withdraw RECORD_ID --reason TEXT
```

`list` is read-only: it does not initialize the project, reconcile or lock.
It shows open records, or all with `--all`, each with `answerable` and, when
not answerable, `blocker`. `--json` prints
`{ schemaVersion: 1, projectId, generatedAt, records }`.

`publish --file` reads `{ taskId, source, context, questions: [{ key, text,
proposedAnswer }] }`. Other fields, such as `storyGid`, `rockId` or
`rockQuestionId`, are ignored: the record takes the task's pending ROCK
question, if any. It prints `{ status, recordId, questionIds }`.

The PowerShell entry point takes the same actions, with `-File` or inline
values for `publish` and the answer tokens as an array:

```pwsh
& scripts/question-record.ps1 -Repository REPO -Action publish -TaskId ID -Source orchestrator -QuestionContext TEXT -QuestionsJson '[{"text":"Use Redis?","proposedAnswer":"Yes"}]'
& scripts/question-record.ps1 -Repository REPO -Action answer -RecordId qr-1f0c9a2b3c4d5e6f -Answer @('--q1', 'yes', '--note', 'TEXT')
```

`factory status --json` is unchanged; it does not list question records.

# Factory metrics

Weekly measures of each factory, computed only from its event log through the
read contract `Read-FactoryEvents -Detailed`
([FACTORY-EVENT-LOG.md](FACTORY-EVENT-LOG.md)). Nothing is read from Asana:
no Factory field, task, story or comment. The same code serves both readers:

| Reader | Entry |
| --- | --- |
| Console page `#/metrics` and `#/metrics/<projectId>` | `GET /api/metrics`, `GET /api/factories/<projectId>/metrics` ([CONSOLE.md](CONSOLE.md)) |
| Command line | `factory-metrics.ps1 -Repository <repo> [-Since] [-Until] [-Weeks] [-Post] [-DryRun]` |

Implementation: `scripts/factory-event-metrics.ps1`
(`Get-FactoryEventMetricsReport`), called by the console read bridge
(`scripts/console-bridge.ps1`, operation `metrics`) and by
`factory-metrics.ps1`. The console takes the list of factories and the
ledger statuses for the replay check from `factory status --json` v1;
`factory-metrics.ps1` reports the factory of its repository and reads
`state.json` only for the replay check.

## Weeks

Weeks are UTC, from Monday 00:00 to the next Monday 00:00. A report lists 1 to
26 weeks (default 8), oldest first; the last one holds the report time and is
marked `current`. A task counts in the week of its last move to `done`, unless
it left `done` again. Failures count in the week they happened.

## Measures

| Measure | Definition |
| --- | --- |
| Tasks done | Tasks whose last move to `done` falls in the week. A task already `done` in its `task.baseline` was finished before the log and never counts. |
| Creation to done | From the earliest event the log has for the task, normally `task.queued`, to done. No event carries the ticket's own creation time, so the report names `creation: first-event`. A task whose history starts with `task.baseline` has no known creation and is left out (`excluded`). |
| Pickup to done | From the first `worker-session.started` or the first move to `starting`, `planning` or `running`. Left out when a baseline shows the task already past `queued`. |
| Waiting for the operator | The sum of the intervals the task waited on a human, by kind: `question`, a question that requires a human or that the operator answered, from `question.asked` until `question.answered`, a newer question, or a move to a status other than `awaiting-input`, `held` or `blocked`; `input`, `awaiting-input` while no question for the orchestrator is open; `held`; `go`, `awaiting-review` that ended with a manual `go` or a transition by the operator. The intervals never overlap, so nothing is counted twice. Questions the orchestrator answers and automatic GOs are no operator wait. |
| Done without operator input | Done tasks with no human question, operator answer, awaiting input, hold or manual GO, as a count, the tasks considered (`of`) and the share. |
| Failures | Moves to `failed` in the week (`events`) and the tasks they belong to. |
| Escaped defects | `not-recorded`: the event log has no escaped-defect signal. The value is never estimated. |

Time measures are medians, with the share within 24 h, so that they compare
with the baseline. `count` is the number of tasks measured and `excluded` the
done tasks left out. Waits are measured only for tasks whose whole history is
in the log.

**Awaiting GO and MY CALL.** The log records no event when a review is
recorded, so the `go` kind runs from the move to `awaiting-review` and also
contains the time the AI review took, and MY CALL cannot be told apart from a
plain GO. A `review.recorded` ledger event would separate them; it is not part
of the event log schema today.

The total pools the tasks of every factory, so its medians are medians of
tasks, never medians of medians.

## Baseline

Fixed reference values, shown with every report and never recomputed:

| Group | Tickets | Median creation to completion | Within 24 h |
| --- | --- | --- | --- |
| Whole board | 71 | 4.2 h | 80% |
| Largest factory alone | 64 | 4.2 h | 78% |

Source: Asana board timestamps (task created and completed), 2026-11-16 to
2026-12-13. The baseline came from Asana timestamps and cannot separate
waiting from work. The largest factory is named only by its share of the
board, because product names stay out of the public files.

## Gaps

Every reason the log may lack events is a gap with a time range (`from`,
`to`; `null` is unbounded). Each week lists the IDs of the gaps that can
affect it (`weeks[].gaps`): a gap whose range overlaps the week, or overlaps
the lifetime (first event to done) of a task done in that week, since a task
counts in the week it was done even when the events it lost fall earlier.
The page shows them below that week's measures, and `factory-metrics.ps1`
applies the same rule to its window. The measures are still computed: a gap is shown, never hidden and
never filled in.

| Kind | When | Range |
| --- | --- | --- |
| `incomplete-read` | `complete: false`: a rotated segment is missing or rotations raced the read. | all weeks |
| `unreadable-lines` | `skipped.invalid`: complete lines that are not JSON or have no `eventId`, and the unterminated last line of a rotated segment. | all weeks |
| `partial-line` | `skipped.partial`: an unterminated last line of the active file, usually a write in progress. | newest event to now |
| `untimed-events` | Events without a readable `ts`. | all weeks |
| `missing-seq`, `out-of-order` | Consecutive `seq` values skip numbers, or do not increase. | the events around the gap |
| `replay-mismatch` | `Get-FactoryReplayedTaskStatuses` differs from the ledger status, or replays a task as unfinished that the ledger does not list as unfinished. A task with an event newer than the ledger read (`ledgerAt`: when the console's status read began, or when `factory-metrics.ps1` read `state.json`, before the log) is not checked, because it may have moved in between. | the task's last event to now |
| `clock-skew` | A task is done at a time before its creation or pickup. That duration is left out (`excluded`), never counted as a negative time within 24 h. | done time to the later of creation and pickup |
| `unreadable-factory` | The status document could not read the factory, or its log could not be read. Its measures are `null`. | all weeks |

## Report

`Get-FactoryEventMetricsReport` returns, as JSON:

```json
{ "schemaVersion": 1, "generatedAt": "...Z", "timeZone": "UTC", "weekStart": "Monday", "weeks": 8,
  "definitions": { "creation": "first-event", "creationLabel": "...", "operatorWait": "...", "...": "..." },
  "baseline": { "source": "...", "period": { "start": "2026-11-16", "end": "2026-12-13" }, "groups": [ ... ], "note": "..." },
  "factories": [ { "projectId": "...", "name": "...", "error": null,
                   "read": { "complete": true, "passes": 1, "events": 124, "skipped": { "invalid": 0, "partial": 0 } },
                   "gaps": [ { "id": "g1", "kind": "missing-seq", "from": "...", "to": "...", "message": "...", "afterSeq": 9, "beforeSeq": 11, "missing": 1 } ],
                   "weeks": [ { "start": "...", "end": "...", "current": false, "gaps": ["g1"], "measures": { ... } } ] } ],
  "total": { "factories": 1, "gaps": [ { "id": "<projectId>/g1", "projectId": "...", "...": "..." } ], "weeks": [ ... ] } }
```

`measures` holds `tasksDone`; `creationToDone`, `pickupToDone` and
`operatorWait` with `count`, `excluded`, `medianHours` and `within24h`
(`operatorWait` adds `totalHours` and `byKind`); `doneWithoutOperatorInput`
with `count`, `of`, `excluded` and `share`; `failures` with `events` and
`tasks`; and `escapedDefects` with `status: "not-recorded"` and `value: null`.

## factory-metrics.ps1

Prints a `[factory-metrics]` summary of the `-Since`/`-Until` window (default
the last seven days) and of the last `-Weeks` weeks, with the baseline and the
gaps. Without `-DryRun` it writes `metrics/event-log/latest.md` and
`latest.json` under the factory's private state directory and creates
`weekly.csv`. `-Post` appends the window's row to `weekly.csv` and posts the
summary as one comment to `metricsTaskGid` when the factory config sets one.
`-DryRun` only prints, also with `-Post`. The older Asana-based files under
`metrics/<repo>/` are left as they are; `metricsSeeds` and
`metricsReporterNames` are no longer read, and `scripts/metrics-common.ps1`,
which computed the Asana-based report, is removed.

## Tests

`tests/factory-event-metrics.tests.ps1`: per-task facts and the weekly report
over an NDJSON fixture read through `Read-FactoryEvents`, with operator waits
of every kind, a task done without operator input, a question the
orchestrator answers, failures, a Sunday-to-Monday task, baselines, a
reopened task, a lost `seq`, a replay mismatch, unreadable and partial lines,
a missing segment and an unreadable factory; and `factory-metrics.ps1` on the
same fixture (DryRun writes nothing, `-Post` appends one row per run, the
help text). `console/test/metrics.test.js` covers the API and
`console/test/sources.test.js` the bridge operation on a real log.

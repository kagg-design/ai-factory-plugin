# Local console

`factory console` runs a small local web service that shows every factory on
this machine and updates the page live. It shows what the factory commands
report, holds no factory lock, writes no factory state itself and is not
needed by any factory or scheduler. Stopping it, or a crash, changes nothing
for them. A paired browser can use the [launcher](#starting-factories-and-opening-chats),
answer questions, run GO or reject from the [inbox](#inbox) and remove an old
factory record locally. See [Writes and pairing](#writes-and-pairing).

It has the service, its API and live stream, the factories overview,
the factory screen with its tasks by state, the metrics page, the
conversation page with search, the inbox, and the gap, error and
disconnection banners. The service accepts direct requests from this machine,
and, when the owner sets it up, requests from their own phone through
`tailscale serve`: see [CONSOLE-PHONE.md](CONSOLE-PHONE.md).
To install or update it on your own machine in one step, follow
[CONSOLE-INSTALL.md](CONSOLE-INSTALL.md).

## Starting factories and opening chats

The Windows tray icon belongs to the running console. Double-click it to
open the overview. **Pair and open browser** runs `factory console pair --open`
on your computer. Pairing expires at console restart. The icon can take up to
two seconds to disappear on shutdown. Set `CLAUDE_FACTORY_CONSOLE_NO_TRAY=1`
before starting the console for a windowless installation.

**Live** means the page is receiving updates. **Paired** beside **My factories**
means this browser profile can use the controls. The tray opens the default
browser. To pair a different profile, run `factory console pair` in your own
PowerShell window and paste the fresh link into that profile's address bar
within two minutes. A read-only control opens instructions and sends no
action. After pairing, click the action again.

The cards appear while the console checks sessions. You can already add
a favorite during the check. Startup and chat availability depend on the
session results.

A card has one button for the whole factory: a blue **Start** while the
factory is not running, a red **Stop** while it is. A dot with a word beside
the title says the same on every device: green **Running**, grey **Stopped**,
or amber **Paused** for a running factory whose queue is paused. A stopped
factory with a paused queue also shows **queue paused**. Running factories
come first, then the others, each group by title.

A factory is running while its native scheduler is alive, also with no work.
When the project settings disable the scheduler, it is running while its
provider is ready. Claude's background process stops by itself when idle; the
factory keeps running, and **Start Claude** stays available. With the
scheduler stopped and Claude still connected, the factory is not running, and
**Stop Claude** stays available.

On the paired computer, **Start** prepares the selected provider in the
background and starts the scheduler when the project enables it with
`nativeScheduler.startWithOrchestrator`. Without that setting, use **Start
scheduler**. **Start favorites** does the same for each favorite that is not
running. Without that setting it leaves out a favorite whose provider is
already ready, as another **Start** would change nothing. The tray item and
sign-in also start favorites this way, but do not skip the ones that already
run. An explicit queue pause stays in
effect. During an action the button is disabled and reads **Starting...** or
**Stopping...** until the status shows the result, for at most 45 seconds
after the action finished. That covers a status read already under way, the
20-second gap before the next one and that read itself
([What changes are polled](#what-changes-are-polled)).

The overview shows the provider, terminal and scheduler independently.
The worker count can be zero while the conversation is available.

- **Claude** starts or reuses the saved background session. Closing the
  terminal detaches the client. **Stop Claude** disconnects the session and
  preserves history. The scheduler continues independently.
- **Codex** uses a saved thread on the shared app-server. Stopping an active
  turn checks both thread ID and repository. It keeps the thread and the
  shared server available for other factories.
- **Gemini** prepares a local conversation on demand. It sends no prompt at
  startup and needs no resident model process. Use the terminal to type.
- **Open terminal** opens a named tab in the **Factory** Windows Terminal
  window. It needs `wt.exe` on PATH. It can start the provider if needed
  and leaves the scheduler unchanged. An attached terminal is never duplicated.
- **Start scheduler**, **Stop scheduler** and **Restart scheduler** operate
  only on this project's native scheduler. They preserve the queue pause.
- **Stop** asks for confirmation, stops the scheduler first and
  stops the project's provider activity. It leaves tasks and history in
  place. Active workers are allowed to finish. If any remain, the page
  reports a partial stop: the scheduler is stopped and the provider stays
  connected. Stop the provider separately after they finish.
  Close an attached Codex or Gemini terminal first. With the scheduler
  disabled and no active provider work there is nothing to stop, and the
  button is disabled.

Like `factory start`, a new background session or terminal checks the repository and worktree
container when `ide.phpstormWorktreeProject` is enabled. If PhpStorm is running,
it opens existing projects with a missing window. PhpStorm may ask where to
open each project. Choose **New Window** to keep the current project open.
Opening a chat alone does not run this startup check.

Use **Refresh sessions** after external changes. Open a terminal for
provider startup diagnostics.

**Start at sign-in** is off by default. Check it on each favorite to launch
that project when the logon task starts the console. Removing the star also
cancels automatic launch. An ordinary console restart or update does not
launch the selection. Closing the browser leaves the factory running.

On either paired device, **Wake and open chat** asks Claude to respawn the
saved background session and verifies the repository, session and running
process before opening its Remote Control link. **Open chat** rechecks a
running session too. A link alone does not confirm reachability. If the
process is unknown or history cannot be verified, inspect `factory status`
in the repository. See [Claude Remote Control](FACTORY-OPERATIONS.md#reach-a-claude-orchestrator-from-your-phone)
for pinning and connection checks. **Connect Codex** uses a saved shared
thread and reports the server's Remote status. Open that thread in Codex.
Gemini requires a local terminal. A chat action sends no prompt, starts no
queue and cannot authorize publication. A pending launch or rotation needs
local resolution. A phone cannot open Windows Terminal or change preferences.
The computer must be awake and the phone [paired over Tailscale](CONSOLE-PHONE.md).

## Requirements

- Node.js 20.11 or newer on `PATH` (`node --version`), or its path in
  `CLAUDE_FACTORY_NODE`. The service uses only Node's built-in modules, so
  running it needs no `npm install`.
- PowerShell 7.6, as for the rest of Factory. PHP is not needed.
- The built interface ships in `console/dist`. Building it again is only
  needed after changing `console/ui`.

## Commands

```powershell
factory console setup [--port N] [--json]
factory console start [--port N] [--json]
factory console stop [--json]
factory console status [--json]
factory console install [--port N]
factory console uninstall
factory console pair [--open|--phone] [--json]
factory console tailscale [set <owner-login> <host>|command|rotate|clear] [--json]
```

| Command | Behavior |
| --- | --- |
| `setup` | Installs or updates in one step ([CONSOLE-INSTALL.md](CONSOLE-INSTALL.md)): checks Node, the shipped files (from `MANIFEST.json`) and the port, refuses to run elevated, and changes nothing when one fails; runs `install` unless the same task is registered, and only warns when a task registered elevated refuses the update; starts the console or restarts it when its files, folder, port or `tailscale.json` changed, and prints the phone steps without the secret. |
| `start` | Starts the service detached and waits until it answers its health check. When it already runs, it reports that and changes nothing; a different `--port` is refused until you stop it. A stale record is removed first. |
| `stop` | Asks the service to shut down with its token, waits up to 10 seconds, then ends that one process. When nothing runs, it reports that; a stale record is removed. |
| `status` | `running` or `stopped`, the PID, the port, the URL, the start time and whether autostart is installed. `--json` prints the same as one document. |
| `install` | Registers the logon task below; run it again to change the port. |
| `uninstall` | Removes the logon task. A running console keeps running until `stop`. |
| `pair` | Prints a one-time link that pairs a browser for answers, GO and reject; `--open` also opens it in the default browser, `--json` prints `{ url, target, expiresAt, ttlSeconds, opened }`. The link works once, within 2 minutes. `--phone` prints a link for your phone instead, valid for 10 minutes ([CONSOLE-PHONE.md](CONSOLE-PHONE.md#answers-from-the-phone)). Refused in an agent shell (`CLAUDE_FACTORY_TASK_ID`, `CLAUDE_FACTORY_ORCHESTRATOR` or `CLAUDECODE` set) and when the console is not running. |
| `tailscale` | Phone access: the owner login, the ts.net name and the path secret, and the `tailscale serve` command to run ([CONSOLE-PHONE.md](CONSOLE-PHONE.md)). |

The default port is **47800**. `CLAUDE_FACTORY_CONSOLE_PORT` changes the
default, and `--port` overrides both. After `setup`, the port in `setup.json`
overrides `CLAUDE_FACTORY_CONSOLE_PORT` for later setup runs; `setup --port N`
changes it. The port must be 1024 to 65535. The
service always listens on `127.0.0.1`; there is no option to bind another
address.

`status --json` prints:

```json
{ "schemaVersion": 1, "state": "running", "pid": 4242, "port": 47800,
  "url": "http://127.0.0.1:47800/", "startedAt": "2026-12-19T20:10:55.9338454Z",
  "healthy": true, "stale": false, "logPath": "...\\console\\console.log",
  "tailscale": { "configured": true, "invalid": false, "ownerLogin": "you@example.test",
    "host": "<machine>.<tailnet>.ts.net", "url": "https://<machine>.<tailnet>.ts.net/",
    "live": { "configured": true, "blocked": null, "serving": true, "funnel": false } },
  "autostart": { "installed": true, "taskName": "AI Factory Console", "state": "Ready" } }
```

`healthy` is `false` while the process runs but does not answer. `stale` is
`true` when a record names a process that is gone or is another program.
`tailscale.live` is what the running console reports; `blocked` names why
proxied requests are refused, or is `null` when phone access works. The text
status prints `Tailscale:`, `Funnel:` and `Phone access:` lines.

### Files

The console keeps its own files in `<runtime home>/console`, next to the
`projects` directory and never inside it (`CLAUDE_FACTORY_CONSOLE_HOME`
overrides the directory):

| File | Content |
| --- | --- |
| `console.json` | PID, process start time, port, instance ID and the shutdown token of the running service. Readable by the current Windows account only, as the token asks for pairing codes; the console does not start when that cannot be applied. |
| `console.log` | The service log, rotated at 1 MiB to `console.log.1`. Startup failures are written here too. |
| `launchers.json` | Favorite project IDs and individual sign-in choices. The file contains no commands, conversation links or tokens. |
| `tailscale.json` | Phone access: owner login, ts.net name and path secret. Readable by the current Windows account only; kept across restarts. |
| `setup.json` | Written by `setup`: the folder, the port and a hash of `console/server`, `console/dist`, `scripts/` (the read bridges dot-source them) and `MANIFEST.json` it started, so a re-run knows whether to restart. A missing or malformed file counts as absent. Uninstall leaves it; delete it by hand. No secret. |

The service keeps pairing codes, paired sessions and write tokens only in its
memory and writes none of them to these files or anywhere else. A paired
browser does keep its own write token on disk: in its `localStorage` for the
console's address, in the browser profile, until the site data is cleared or
the console refuses it ([Writes and pairing](#writes-and-pairing)).

A PID counts only while a `node` process with the recorded start time runs,
so a reused PID is never taken for the console and never ended. `start` and
`stop` run under a per-directory named mutex; a start or stop that was killed
while holding it leaves an abandoned mutex, which the next caller takes over.

## Architecture

```text
browser ──HTTP/SSE──▶ console/server (Node, 127.0.0.1 only)
                         ├─ factory status --json --all           (pwsh child)
                         ├─ factory status -Repository <repo>     (pwsh child, reconcile)
                         ├─ factory sessions <task> --limit/--offset
                         ├─ scripts/console-bridge.ps1            (long-lived pwsh: live reads)
                         │     ├─ Read-FactoryEvents -Detailed [-TaskId]
                         │     ├─ Get-FactoryReplayedTaskStatuses
                         │     └─ probe: file metadata of state.json and the event log
                         └─ scripts/console-bridge.ps1            (second long-lived pwsh: metrics)
                               └─ Get-FactoryEventMetricsReport over each factory's kept read
```

| Path | Role |
| --- | --- |
| `scripts/console-control.ps1` | `start`, `stop`, `status` and the command parser. |
| `scripts/console-autostart.ps1`, `scripts/console-logon.vbs` | The logon task. |
| `scripts/console-launch.ps1`, `console/server/launchers.js` | Session discovery, favorite settings, duplicate prevention, terminal launch and chat wake. |
| `scripts/console-tray.ps1` | Windows notification icon and local menu. |
| `scripts/console-bridge.ps1` | The read bridge: one JSON request per line on stdin, one answer per line on stdout. The console runs two, one for metrics. |
| `console/server/main.js` | Entry point. |
| `console/server/app.js` | HTTP routes, static files, security headers. |
| `console/server/identity.js` | The request identity hook, the direct loopback resolver and which identities may write. |
| `console/server/tailscale.js`, `tailscale-state.js`, `tailscale-proof.js` | Phone access: the resolver, the Tailscale state monitor and the per-connection proof. |
| `console/server/pairing.js` | Pairing codes and paired sessions, in memory. |
| `console/server/actions.js`, `console/server/answers.js` | The two writes and their checks. |
| `console/server/read-model.js` | Caches, change polling and the `status` and `events` notifications. |
| `console/server/conversation-store.js` | Whole conversations in memory for search and message links. |
| `console/server/contracts.js` | Schema check, sequence gaps and session problems. |
| `console/server/sources.js` | The child processes and the bridge client. |
| `console/server/sse.js` | The event stream and its replay buffer. |
| `console/ui` | React sources, Tailwind configuration and the design tokens. |
| `console/dist` | The built interface that ships with the plugin. |

### What changes are polled

`factory status --json --all` takes several seconds on a machine with a dozen
factories, so it does not run on a timer. While at least one page holds the
event stream open, the service asks the bridge every 2 seconds for file
metadata: the size and write time of each factory's `state.json` and event
log files, and the directory names under each runtime home's `projects`. The
bridge never opens those files for this. The service then runs:

- `factory status --json --all` when a `state.json` changed or a factory
  appeared or disappeared, but no sooner than 20 seconds after the previous
  read finished, so busy factories do not keep a pwsh process running; and
  in any case 60 seconds after the last read, which keeps the scheduler
  health and ages current. A change seen during the wait is not lost: the
  read runs once the 20 seconds have passed;
- `Read-FactoryEvents` for a factory whose event log files changed. These
  reads do not wait for a status read that is due in the same round, so a new
  event reaches an open page within one probe interval plus the read itself
  (about 2 to 3 seconds), also while the status read is held back.

With no page open, nothing is polled: an API request reads the status when
the cached one is older than 60 seconds. `CLAUDE_FACTORY_CONSOLE_PROBE_MS`,
`CLAUDE_FACTORY_CONSOLE_STATUS_MIN_MS` and
`CLAUDE_FACTORY_CONSOLE_STATUS_FLOOR_MS` change the three intervals (each at
least 250 ms).

### Child processes

Each read is a `pwsh -NoProfile -NonInteractive` child of the service, started
without a window. Its environment drops `CLAUDE_FACTORY_TASK_ID`,
`CLAUDE_FACTORY_ORCHESTRATOR`, `CLAUDE_FACTORY_EVENT_ACTOR` and the console
token, so the factory CLI acts for the operator and never for a worker or an
orchestrator the console was started from. A status, sessions or
reconciliation read that takes over 2 minutes is ended.

Every value from a request reaches the factory CLI as one `-Name:value`
argument (`-Target:<task-id>`, `-Repository:<path>`), which `pwsh -File`
binds as that parameter's value even when it starts with `-`. Before that,
the API accepts only task IDs in the forms Factory stores, matching
`^(?:(?:local|incident|github|asana):)?[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`: a
source ID such as `9221713007953041`, or the name of a native adapter, one
colon and the adapter's ID, such as `local:20260913-153041-6d37f6b0` or
`incident:<id>`. Anything else is
refused with 400 (`task-id`) on every route and write, and nothing is started
for a task the factory does not know.

The writes and the free text in them follow the same rule. A record ID must
match `^qr-[0-9a-f]{16}$`, an answer choice is `yes`, `no` or `other`, and the
text of an Other answer, the overall note and a reject reason are one line of
1-2000 characters with no character from the Unicode classes Cc, Cf, Zl, Zp,
Co or Cn and no lone surrogate, so no zero-width, bidirectional, soft-hyphen,
word-joiner or Unicode Tag character can hide text from the operator; the
form drops them as they are typed and the factory CLI refuses the same
classes. Because `pwsh -File` would bind
a text argument that starts with a dash (also an en or em dash) as a parameter
name, such as `-Repository:X`, each text argument gets one leading space,
which the factory CLI trims; `factory reject` hands the reason on to
`reject-task.ps1` as one `-Reason:<reason>` argument. A write is never killed
on its 5-minute timeout, since it may already have reached the worker: the
route answers 202 `{ running: true, message }`, the item stays locked (a second
request gets 409 `in-progress`) until the process exits, and the console then
reads that factory's questions and status again. A write settles one second
after its process exits even when a child it started detached still holds the
output pipes.

## Read contracts

In addition to the session listing, the console reads the following factory data.
The visible overview checks sessions every 30 seconds. One Claude listing
serves all its cards. Codex Remote is checked once per runtime home.

1. **Machine status**: `factory status --json --all`, schema version 1
   ([status-json.md](../status-json.md)). A document whose `schemaVersion` is
   not `1`, or that is not an object with a `projects` array, is an error: the
   API returns `error.kind = "status-schema"` or `"status-invalid"` and no
   document, and the page shows a red banner instead of guessing what the
   fields mean. A failed read keeps the last good document with
   `stale: true`, and the page says so.
   - A factory is named by its `title` (the orchestrator alias, else the
     repository folder name); `projectId` stays in every URL. A document
     without `title` falls back to `name`, then `projectId`.
   - An entry with `orphaned: true` is an old factory record without a
     repository ([status-json.md](../status-json.md#old-factory-records)).
     `/api/factories` still passes it on in the document, but the service
     never probes its files, reads its event log or questions, or measures
     it, and the interface leaves it out of the overview, the machine
     figures, the inbox and the metrics. A stopped or dead scheduler, or an
     old state, hides nothing. A document without the field marks none.
2. **Event log**: `Read-FactoryEvents -Detailed`, with `-TaskId` for one task,
   and `Get-FactoryReplayedTaskStatuses`
   ([FACTORY-EVENT-LOG.md](FACTORY-EVENT-LOG.md)). The factory's data directory
   is `<runtimeHome>/projects/<projectId>` from the status document.
   - `complete: false` (a missing segment, or rotations that raced the read)
     is shown as an incomplete read; the events after the gap are still shown.
   - Consecutive `seq` values of the whole project log are compared. A missing
     run, a log that starts above 1 and a `seq` that is not higher than the one
     before are each a gap entry. Events without `seq` are not counted.
   - A task's page shows the gaps of the whole log that fall inside the task's
     own `seq` range: a lost event can belong to any task.
   - Metrics: a second bridge, so a slow metrics read never holds up the
     probe and the event reads, reads each factory's whole log and computes
     the weekly report with `Get-FactoryEventMetricsReport`
     ([FACTORY-METRICS.md](FACTORY-METRICS.md)). It keeps each factory's read
     and reads the log again only when its fingerprint (the one the probe
     takes) has changed. It always computes 26 weeks, and a request gets the
     last `weeks` of them. The status document only names the factories and
     gives the ledger statuses of unfinished tasks for the replay check.
3. **Sessions**: `factory status -Repository <repo>` first, because
   `factory sessions` does not reconcile, then
   `factory sessions -Target:<task-id> --limit N --offset N -Repository:<repo>`
   ([SESSION-INDEX.md](SESSION-INDEX.md)). The reconciliation runs at most once
   per factory every 15 seconds, counted from its end; concurrent readers of
   one factory wait for the same reconciliation instead of starting their
   own. Only tasks listed in the status document (unfinished tasks) have a
   conversation route. Every session the reader could not return in
   full is a problem entry: `missing`, `rejected`, `unreadable`, `unscoped`,
   `partial-last-line` (a running transcript) and `not-indexed` (a task
   without an index). A factory without a known repository path cannot be
   read and is reported as `repository-unresolved`. Turns that are not
   returned without a session problem are notices: `untimed` (turns without a
   timestamp), `skipped-lines` (malformed lines) and `no-reviewer-entries`
   (reviews have no transcript, so the index has no reviewer entry).

### Whole conversations

Search and message links need a task's whole conversation, not one page. The
service reads it through the same contract: the shared reconciliation, then
`factory sessions` pages of 1000 messages from offset 0 until `nextOffset` is
`null`, at most 10,000 messages, so 10 pages (`truncated` beyond). The result
stays in memory only, for 30 seconds, within 32 MiB in all; the least
recently used conversation goes first, and one larger than 32 MiB is not
kept. Nothing is written to disk. Whole reads run one at a time for the whole
console, and concurrent readers of one task share one read, so a search over
many tasks never starts many pwsh processes; a message link's read goes ahead
of queued search reads.

A search runs as one job per factory, or per task for a task's search: it
reconciles once, reads each task once and holds what it read until it is done
and for 30 seconds after, whatever the cache lifetime, so a search whose reads
together take longer than that still completes. A request waits at most 4
seconds; reads still running then go on in the job, the answer lists their
tasks as `pending`, and the page asks again, waiting longer each time (2 s
growing to 15 s, about two minutes in all). A repeat, another query or a
task's search during the job reuses it without reconciling or reading again.
At most eight jobs are kept. A factory without tasks is not reconciled.

A link's page is cut from the whole read it was found in, and later scroll
pages that a fresh whole read holds come from memory; a page at or past its
end is read live, so new messages appear. The last page (`tail=1`) costs one
`factory sessions` run when the conversation fits in one 1000-message page
(that read is kept as the whole read) and two otherwise.

4. **Question records**: `factory question list --json -Repository:<repo>`,
   schema version 1, per factory with a known repository path
   ([FACTORY-QUESTION-RECORDS.md](FACTORY-QUESTION-RECORDS.md)). A list with
   another `schemaVersion`, or whose `projectId` is not the factory it was read
   for, is a problem entry (`questions-schema`, `questions-ownership`) and none
   of its records is shown. A record whose own `projectId` differs is never
   shown either. A factory's list is read again after any of its
   `question-record.*`, `question.*`, `task.*` or `go` events, after its own
   status entry changed (ages and heartbeat times do not count) and at least
   every 60 seconds while the inbox is open, but no sooner than 10 seconds
   after its previous read: inside that interval the last list is served and
   one read runs when it ends. After an answer, the list read for the reply
   becomes the current one. At most two question list or inspect reads run at
   a time across all factories.
5. **GO and MY CALL details**: `factory inspect -Target:<task-id> -NoReconcile
   -Repository:<repo>`, the existing read-only text view, once per shown
   version of the task, shared by concurrent readers. Its `Plan summary`,
   `Plan approach`, `Review`, `Review summary`, `My Call` and `Review risk`
   lines are shown. The factory
   records no rollback plan today; a `Rollback` line would be shown if it
   appeared.

## HTTP API

All routes answer JSON with `Cache-Control: no-store`. Errors have the form
`{ "error": { "kind": "...", "message": "..." } }`.

| Route | Answer |
| --- | --- |
| `GET /api/health` | `ok`, `instanceId`, `pid`, `port`, `host`, `startedAt`, `version`, `tailscale` (phone access state, never the secret). |
| `GET /api/launchers` | Project ID, provider, process and Remote states, terminal ownership, action availability and favorite settings. No chat URLs. |
| `POST /api/factories/<projectId>/launch` | Paired writes only. The body contains just `action`. The computer may send `start`, `stop`, `terminal`, `provider-start`, `provider-stop`, `scheduler-start`, `scheduler-stop`, `scheduler-restart`, `favorite`, `unfavorite`, `automatic` or `manual`. Both devices may send `chat`. The server rechecks the project and accepts no shell commands or folder names. |
| `GET /api/factories` | `{ fetchedAt, stale, error, document, lastEvents }`: the status document of every factory, or `null` with an error. `lastEvents` maps the `projectId` of each factory whose event log the service has already read to its newest event, or `null` for an empty log; this request reads no event log itself. |
| `GET /api/factories/<projectId>` | `{ status, project, events, history }`. `events` has `complete`, `passes`, `gaps`, `error`, `count`, `lastSeq`, `readAt`, `replayedStatuses` and the 50 most recent events. `history` has one entry per task of the event log, newest activity first, at most 100: `taskId`, `status` (replayed from its `task.*` events, `removed` after `task.removed`), `lastType`, `firstAt`, `lastAt`, `lastSeq`, `count`. 404 when the factory is not in the status document. |
| `GET /api/factories/<projectId>/tasks/<taskId>/events` | `events`, `complete`, `passes`, `error`, `replayedStatus`, `projectComplete`, `projectGaps`, `gapsInTaskRange`. |
| `GET /api/factories/<projectId>/tasks/<taskId>/conversation?offset=0&limit=100` | `{ conversation, anchor, problems, notices, reconcile, error }`. `conversation` is the `factory sessions` document; `limit` is 1-1000 and `offset` 0-2147483647. 404 when the factory does not know the task: it opens any task of the status document, one of its `finishedTasks` or a task its event log names, so the conversation of a finished task opens too. Instead of `offset`, at most one of: `anchor=<anchor>` (1-300 characters), `session=<sessionId>[&at=<time>]` (an event's session: its last message at or before the time, else its first; `at` is ISO 8601 with seconds and a zone, such as `2026-12-01T10:00:00Z`) or `tail=1` (the last page). With `anchor` or `session` the answer is the page that holds the message, aligned to `limit`, and `anchor` is `{ anchor or session/at, found, message }`; a message that is not found opens the first page. When the whole conversation cannot be read, the first page is read instead and `anchor` also has `error`. |
| `GET /api/factories/<projectId>/search?q=<text>[&taskId=<id>][&offset=0][&limit=20]` | `{ query, taskId, results, paging, tasks, complete, error }`. `q` is 1-200 characters, matched as literal text, case-insensitively, in message text and tool step summaries; it is never a pattern. Without `taskId`, every unfinished task the status document lists and its 10 most recently finished tasks (`finishedTasks`) are searched; with it, any task the factory knows. `limit` is 1-100 and `offset` 0-100000. Each result has `taskId`, `sessionId`, `anchor`, `role`, `sessionRole`, `timestamp`, `field` (`text` or `tool`) and a one-line `snippet` of about 120 characters around the match. `tasks` names every task searched, with its `title`, `finished` (true for a finished task), `state` (`searched`, `pending` or `error`), message count, `truncated` and match count. 404 for an unknown factory or a `taskId` it does not know. |
| `GET /api/metrics?weeks=8` | `{ status, scope: "all", projectId: null, report, error }`: the weekly report of every factory in the status document and their total ([FACTORY-METRICS.md](FACTORY-METRICS.md)). `weeks` is 1-26. `report` is `null` with `error.kind = "metrics-read"` when the bridge failed, and `null` without an error when the status document itself is unusable (see `status.error`). |
| `GET /api/factories/<projectId>/metrics?weeks=8` | The same for one factory (`scope: "factory"`). 404 when the factory is not in the status document. |
| `GET /api/inbox` | `{ generatedAt, status, groups, problems, counts }`, below. |
| `GET /api/factories/<projectId>/questions/<recordId>/anchor` | `{ taskId, anchor, error }`: the conversation anchor where the open record's question arose, or `null`. 404 for a record that is not open in that factory. |
| `GET /api/factories/<projectId>/tasks/<taskId>/decision` | `{ version, details, error }` with `planSummary`, `planApproach`, `review`, `reviewSummary`, `myCall`, `risks` and `rollback` of a task waiting for GO or MY CALL; 404 for any other task. |
| `POST /api/factories/<projectId>/questions/<recordId>/answer` | Answers an open record; see [Inbox](#inbox). Paired page only. |
| `POST /api/factories/<projectId>/tasks/<taskId>/decision` | GO or reject for a task waiting for GO or MY CALL. Paired page only. |
| `GET /api/factories/<projectId>/tasks/<taskId>/details` | `{ version, details, error }` with `state`, `reason`, `branch`, `commit`, `worktree`, `review`, `reviewSummary` and `reviewFailed` from `factory inspect -NoReconcile`, read once per status of the task; 404 for a task the factory does not know. |
| `POST /api/factories/<projectId>/remove-record` | `{ folder, copies?, force?, pluginRuntimeFolders? }`: runs `factory purge record <projectId> -ExpectedFolder <folder>... [-AllCopies] [-Force] [-IncludePluginRuntime] -Yes --json`, one `-ExpectedFolder` per folder, for an old factory record (`orphaned: true`) after reading the status again. `folder` must be its runtime folder and `copies` every folder of its ID (its own, then each copy in `machine.shadowedProjects`) exactly as the overview showed them; with more than one the command runs with `-AllCopies` (409 `changed` otherwise, 409 `not-orphaned` for any other factory). When any copy was written within 7 days (its `stateWrittenAt`, whatever the orphan reason) it needs `force: true`, sent only after the confirmation showed that warning (409 `recent`), and runs with `-Force`. Every copy in a home of `machine.pluginRuntimeHomes` must be named in `pluginRuntimeFolders`, sent only after a second confirmation named those folders (409 `plugin-runtime`), and runs with `-IncludePluginRuntime`. A record with a task or session still recorded as active (`recordedActive` of the entry or a copy) is removed only from PowerShell (409 `recorded-active`). The command itself refuses a record with a live process or a folder set that changed (409 `cli`). Paired page on this computer only: 403 `local-only` for the phone. |
| `POST /api/console/pairing` | Used by `factory console pair`: `{ code, expiresAt, ttlSeconds, url }`. Needs the `X-Console-Token` header from `console.json` and refuses a request with `Origin` or `Sec-Fetch-Site`. |
| `POST /api/console/pair` | `{ code }` from the console page: sets the paired cookie and returns `{ paired, writeToken, instanceId }`, the only answer that carries the write token; 403 `pairing` for a used, expired, replaced or unknown code. |
| `POST /api/console/session` | `{ paired, instanceId }` when the paired cookie and its `X-Console-Write-Token` still pair the page; 401 `unpaired` or 403 `token` otherwise. Never returns the token. |
| `GET /api/stream` | The event stream, below. |
| `POST /api/console/shutdown` | Used by `factory console stop`; needs the `X-Console-Token` header from `console.json`. |

No route serves the write token over a GET.

A task ID outside the pattern in [Child processes](#child-processes) is
refused with 400 (`error.kind = "task-id"`) on the task routes and as the
search `taskId`, a record ID outside `qr-` and 16 hexadecimal characters with
400 (`record-id`). For an old factory record (`orphaned: true`),
`GET /api/factories/<projectId>` answers `{ status, project, orphaned: true,
events: null, history: [] }` without reading its log. Every route below it
(task events, conversation, decision details, question anchor, search and
metrics) is a 404 with `error.kind = "orphaned"` that says it is an old
record, and reads, reconciles or inspects nothing; both writes refuse it with
409 `orphaned`. Other invalid parameters are 400 with `error.kind` `paging`,
`query` or `target`. A refused request starts no child process. On the
metrics routes, a factory ID that does not match
`^[A-Za-z0-9][A-Za-z0-9._-]*$` (at most 200 characters) is refused with 400
(`project-id`), and a `weeks` value that is not a whole number from 1 to 26
with 400 (`weeks`), before anything is read. Concurrent metrics requests share
one bridge read, whatever their `weeks`; a result is reused until a factory's
event log or the status document changes or 60 seconds pass, and a failed
read is not reused.

Any other method is refused with 405. Every write calls an existing factory
CLI command and nothing else.

## Inbox

`#/inbox` lists every open question record and every task the status document
marks as waiting for GO or MY CALL (`waitingOn` `go` or `my-call`), across the
factories of this machine. `#/inbox?task=<projectId>/<taskId>` shows one task.
Entries are grouped by task; each group lists its records newest first, and
groups are ordered by their newest record or decision. A record shows the
factory, the task, its context, the numbered questions with their proposed
answers, and `answeredBefore` with the earlier answer when present. A group
names its factory by the status title. A factory whose questions cannot be
read, including one without a repository path, is listed as a problem; an old
factory record (`orphaned: true`) is neither listed nor a problem.

Every other operator item of the status document (`operatorItems`: a review,
a blocked or failed task, a merge gate, a handoff, a question without an open
record, or a factory's own item without a task, such as an orchestrator
attention item) is listed read-only in its task's group, or in the factory's
group (`taskId: null`, key `<projectId>/`), with its type, reason and command,
so everything the status counts as waiting on the operator is shown. A GO or
MY CALL item is shown as its decision and a question item as its open records.
`counts` is `{ records, questions, decisions, other, waiting }`: `waiting` is
`records + decisions + other`, exactly the entries listed, and the header's
Inbox badge shows it.

- **Answers.** Each question takes Yes, No or Other with text, and the record
  takes an optional overall note. Nothing is preselected: the console never
  fills in a proposed answer, and a `requiresHuman` record is marked as needing
  the operator's own answer. The page sends the answer to
  `POST .../questions/<recordId>/answer` with
  `{ answers: [{ number, choice, text? }], note?, expectedVersion }`, where
  `expectedVersion` is the record's `updatedAt` as shown. The service reads
  the factory's records again with `--all` and refuses an unknown record (404),
  a record of another factory (403, `ownership`), a record that is not open
  (409, `record-closed`), a missing, repeated or unknown question number, a
  bad choice or text (400), a record changed since it was shown (409,
  `changed`) and one that is not answerable now (409, `not-answerable`, with
  its blocker). It then runs
  `factory question answer <recordId> --qN yes|no|other:TEXT ... [--note TEXT]
  -Repository:<repo>`, which delivers the answer through `answer-task.ps1` with
  operator attribution, and returns `{ result, record }`: the CLI's JSON and
  the record read again. A refusal by the CLI, such as a stale answer, is a
  409 with its message; a CLI that outlives the 5-minute wait is a 202
  "still running" ([Child processes](#child-processes)). Text with control,
  format (zero-width, bidirectional, soft hyphen, Unicode Tags), separator,
  private-use or unassigned characters is refused. When a record
  changes while it is shown, the page asks the operator to read it again and
  keeps only the answers to questions whose text and proposal did not change.
- **GO and MY CALL.** A decision shows the status reason and the plan, review,
  My Call reason and risks from `factory inspect`. GO runs `factory go
  <taskId>`; Reject runs `factory reject <taskId> -Keep [reason]`, which keeps
  the worktree and branch. Both ask for a confirmation first and send the
  shown `expectedVersion` (`<stage>@<updatedAt>`); the service reads the
  status again and refuses a task that no longer waits (409, `not-waiting`) or
  changed (409, `changed`). Discarding a task's artifacts stays in the factory
  CLI. A factory without a repository path shows the decision read-only with a
  "decide in the factory" notice.
- **Conversation links.** Each question links to
  `#/factory/<projectId>/task/<taskId>/conversation?anchor=<anchor>&from=<encoded inbox route>`.
  The anchor is the last message of the record's asking attempt (and session,
  when recorded) at or before the record was created; without one the link
  has no anchor and opens at the latest message.
- **Live updates.** The page reloads the inbox on every `questions` message
  of the stream and when a `status` message changes the tasks waiting for GO
  or MY CALL; other status pushes do not reload it.
- **An answer is only an answer.** Sending answers runs `factory question
  answer` and nothing else: it records the operator's answer exactly as that
  command does in a terminal. It never runs GO, approves a review, passes a
  merge gate or decides MY CALL, also for a task that waits for GO; those stay
  the separate GO and Reject buttons below, or the factory CLI.
- **Pairing.** A browser that is not paired sees the inbox read-only, with a
  notice to run `factory console pair` (`--phone` for the phone); Send, GO
  and Reject stay disabled. Answers from the phone need the phone's own
  pairing: the Tailscale identity alone writes nothing
  ([Writes and pairing](#writes-and-pairing)).
- Questions stay with the operator: the console never posts them to Asana, a
  ticket's reporter or anyone else, and it answers only records of factories
  in this machine's status document.

## Live updates

`GET /api/stream` is a server-sent event stream. Messages:

| Event | Data |
| --- | --- |
| `hello` | `instanceId` of this service run and `lastId`. Sent on every connection, without an ID. |
| `status` | The `/api/factories` snapshot without `lastEvents`, when anything but ages and heartbeat times changed, or the error changed. |
| `events` | `{ projectId, events, readState, baseline, lastEvent }`: the events that are new since the last read of that factory's log, its read state and its newest event (`null` for an empty log). The first read of a log is a `baseline` with no events. |
| `questions` | `{ projectId }`: a question record of that factory was asked, merged, answered or withdrawn, or one of its tasks moved; the inbox reloads. |
| `resync` | The client must reload `/api/factories`. |

Every `status` and `events` message has the ID `<instanceId>-<n>`, and the
last 500 stay in a replay buffer. The browser's `EventSource` reconnects by
itself (the stream sends `retry: 3000`) with `Last-Event-ID`; the service then
sends the messages after that ID. An ID from an earlier service run, older than
the buffer or unknown gets one `resync` instead. A comment line every 15
seconds keeps the connection open.

## Request identity and security

- The service listens on `127.0.0.1` only. `createConsoleApp` and the
  configuration refuse any other host, and the service checks the address it
  actually bound.
- Every request passes through the resolvers in `console/server/identity.js`.
  Today one resolver accepts a direct request from `127.0.0.1` whose `Host`
  header is `127.0.0.1:<port>` or `localhost:<port>`. Another `Host` (DNS
  rebinding) and any request with a proxy header (`Tailscale-User-*`,
  `Forwarded`, `X-Forwarded-*`, `X-Real-IP`) are refused with 403.
- A page on another site can still make the browser send a request with this
  console's `Host` (an image, a form, a `no-cors` fetch). The loopback
  resolver therefore refuses a request whose `Sec-Fetch-Site` is present and
  not `same-origin` or `none`, or whose `Origin` is present and not exactly
  `http://127.0.0.1:<port>` or `http://localhost:<port>`. A link to the
  console on another site is refused too; open it from the address bar or a
  bookmark. Clients outside a browser, such as `factory console stop`, send
  neither header.
- **Loopback is not authentication.** Any local account or process on this
  machine can reach `127.0.0.1:<port>` and read factory status and transcript
  text through the API. The shutdown route needs the shutdown token.
- **Writes** need a paired browser page; see
  [Writes and pairing](#writes-and-pairing).
- **Phone access.** With `tailscale.json` present, a resolver before the
  loopback one accepts a request proxied by `tailscale serve` only with the
  path secret, a `Tailscale-User-Login` equal to the configured owner, the
  ts.net `Host` and `Origin`, no Funnel, a requester other than this machine,
  and a TCP connection owned by the Tailscale service process; everything
  else with a Tailscale header is refused. The checks, their cost and their
  limits are in [CONSOLE-PHONE.md](CONSOLE-PHONE.md). That identity has no
  more rights than the local one: the shutdown route accepts local requests
  only. The console never enables Funnel and contains no Cloudflare or DNS
  code.
- Pages are served with a strict Content Security Policy (`'self'` only), no
  framing and no referrer. The page loads nothing from other hosts: no fonts,
  no scripts and no telemetry. The service makes no network call other than
  answering local requests; with phone access it also runs `tailscale`,
  `sc.exe` and `netstat.exe` as described there.
- The shutdown token is random per start, kept in `console.json` and passed to
  the service in its environment, never on its command line. Children of the
  service do not inherit it.

### Writes and pairing

An answer, a GO and a reject are written as the operator, so the console
accepts them only from a browser page the operator paired explicitly:

1. `factory console pair` (refused in an agent shell, below) reads
   the shutdown token from `console.json` and asks
   `POST /api/console/pairing` for a code: 128 random bits, valid for 2
   minutes, one at a time (a new code replaces an unused one). It prints
   `http://127.0.0.1:<port>/#/pair?code=<code>`. `factory console pair
   --phone` asks for a phone code instead, with the body
   `{ "target": "phone" }`, valid for 10 minutes, and prints
   `https://<host>/#/pair?code=<code>` (see
   [CONSOLE-PHONE.md](CONSOLE-PHONE.md#answers-from-the-phone)). Only a direct
   local request with the shutdown token gets a code; a request through
   `tailscale serve` is refused with 403 `identity`, so a phone can never
   start a pairing.
2. The page at that link removes the code from the address bar and history
   and posts it once to `POST /api/console/pair`. The service spends the code
   on the first correct try, also when it has expired, and answers with a
   cookie `factory_console_<port>=<64 hex>; HttpOnly; SameSite=Strict; Path=/`
   (with `; Secure` for the phone, whose page is HTTPS) and a separate write
   token. A laptop code is spent only by a direct `127.0.0.1` page and a phone
   code only by the owner's page through `tailscale serve`. This answer is the
   only one that ever carries the write token. A used, expired, replaced,
   unknown or other-device code is refused with 403 `pairing`.
3. **Where the token is kept.** The page stores the write token, with the
   console's instance ID, in the browser's `localStorage` for the console's
   origin, under the key `factory-console-pairing`. That is on disk, in the
   browser profile (on the laptop for `http://127.0.0.1:<port>`, on the phone
   for `https://<host>`), and it stays there after the browser closes; a page
   on another port or site cannot read it. The service writes neither the
   token nor the session to disk. To remove the token, clear the site data of
   the console's address in the browser's settings (in Chrome or Edge: Site
   settings, the address, Delete data; on a phone, iOS Safari or Android Chrome,
   see [CONSOLE-PHONE.md](CONSOLE-PHONE.md#answers-from-the-phone), which also
   says what to do with a lost phone); the console also drops a token it no
   longer accepts, and a token outlives no console restart.
4. Every write then needs, in this order: an identity that may write
   (`canWrite` in `identity.js`: `local`, and with phone access the configured
   Tailscale owner), the console's own `Origin` for that identity
   (`http://127.0.0.1:<port>` or `http://localhost:<port>` locally,
   `https://<host>` from the phone)
   with `Sec-Fetch-Site: same-origin` (403 `browser-required` without them),
   the paired cookie (401 `unpaired`), its write token in
   `X-Console-Write-Token` (403 `token`; a double submit of the cookie's
   session), `Content-Type: application/json` (415) and a body of at most
   16 KiB, with or without `Content-Length` (413). Nothing is read from the
   body and no command runs before these checks pass.
5. After a reload the page checks the token it kept with
   `POST /api/console/session`, which passes the same checks as a write and
   answers `{ paired, instanceId }` without the token. When the token is
   missing, refused or from another console start, the page removes it from
   `localStorage`, but only while it is still the token that was refused: a
   newer pairing that another tab stored meanwhile is kept and checked. The
   page then shows the inbox read-only with the hint to run
   `factory console pair`, as for a browser that was never paired. No route
   gives out the token for the cookie alone.
6. A paired session ends after 72 hours without a request it authorized (the
   cookie and its token), and 14 days after pairing in any case; an ended
   session reads as unpaired (401 `unpaired`). Codes, sessions (at most 16,
   looked up by the SHA-256 of the cookie, bound to the identity that paired
   them: a laptop session never works from the phone, nor the reverse) and
   the service's copy of the write tokens exist only in its memory: a restart
   unpairs every browser. Only the browser's copy of the token is on disk
   (step 3).

**Threat model.** The console guards against other web pages and against
local programs that merely reach the port. A page on another site cannot
send a write (Origin, Sec-Fetch-Site, SameSite=Strict, the preflight forced
by the JSON content type and the custom header), and cannot read the token.
Cookies are scoped to a host, not to a port: the browser also sends the
paired cookie to every other server on `127.0.0.1`, such as an app that
`factory preview` serves at `http://127.0.0.1:<appPort>` or any other local
development server the operator opens in the same browser. Such a server
holds the cookie and can forge `Origin` and `Sec-Fetch-Site`, so the cookie
alone is not enough: no route returns the write token for it, every write
also needs the token, and the token lives only in the console origin's
storage, which a page on another port cannot read.
A local program, such as `curl` or a worker shell following instructions in a
ticket, gets no token from any open route, has no paired cookie, and is
refused for sending no browser headers, so the console gives it no trivial
write path. `factory console pair` refuses to run in an agent shell, so that
an agent cannot pair a browser and have its GO recorded as the operator's:
when `CLAUDE_FACTORY_TASK_ID` (a Claude or Codex worker session),
`CLAUDE_FACTORY_ORCHESTRATOR` (an orchestrator started by `factory start`:
Claude, Codex or Google) or `CLAUDECODE` (any Claude Code session) is set, it
asks for no code, prints no link and tells the operator to run it in their
own PowerShell terminal. Factory has no other marker of a Codex shell. These
three markers guard against accidental or naive pairing, such as an agent
following instructions in a ticket; they do not stop a determined process of
the same Windows user, which can unset them.
This matters because the console's own children drop `CLAUDE_FACTORY_TASK_ID`
(they act for the operator), so the CLI's worker guard cannot stop a write
that reaches them. Processes of the same Windows user are
still powerful: one that reads `console.json`, forges the browser headers on
purpose, unsets `CLAUDE_FACTORY_TASK_ID` or simply runs `factory go` itself
can act as the operator, and the console cannot tell it from the operator.
A program of the same Windows user can also read the token the laptop
browser stored in its profile.

**From the phone.** The owner's phone writes with the same proof as the
laptop: the paired cookie, its write token and the page's Origin. Its pairing
comes only from `factory console pair --phone`, which prints the link in the
owner's own terminal and is refused in agent shells; a phone request can
neither ask for a code nor spend a laptop code, and a phone without a pairing
stays read-only. The Tailscale proof only says a request came from the owner
through `tailscale serve`; it is not enough to write. That matters because
another Windows account on the laptop may be able to have the Tailscale
service open the proof connection for it (the local API's `dial`, see
[CONSOLE-PHONE.md](CONSOLE-PHONE.md#limits)): without the phone's write token
such a request still writes nothing.

## Interface

The page is phone-first and uses the design system's tokens, base components
and phone layout, adapted from the in-house product app: the colour tokens in
`console/ui/src/styles/app.css` for light and dark, the Tailwind configuration
that names them, and the base buttons, status badge and count bubble in
`console/ui/src/components/base.jsx`. Where the app and the design system
artifact differ, the app wins. The theme follows the system unless chosen in
the header, and is set before the first paint.

- **Header**: the name, the Metrics and Inbox links (the inbox with the
  waiting count of the factories the overview shows), the live connection
  state and the theme switch. The browser tab title names the screen, the
  factory by its title and a conversation's task (`pageTitle` in
  `console/ui/src/factories.js`).
- **Factory names**: everywhere a factory is named (cards, factory screen,
  metrics, inbox groups and the conversation header) the page shows its
  status `title`, with the folder `name` beside it in smaller text when the
  two differ, such as "Payments · billing-service". Inbox groups and problems
  carry it as `factoryName`, metrics factories as `name`. The conversation's
  back link names the title alone. URLs keep the `projectId`.
- **Overview** (`#/`): one card per factory in two groups with their counts,
  **Running (N)** and **Not running (N)**, each by title, then folder name,
  ignoring case, then ID (`byTitle` in `console/ui/src/factories.js`). One
  rule, `factoryRunning` in the same file, decides the group, the indicator,
  the Start/Stop button, the **Factories running** figure and **Start
  favorites**: see [Starting factories](#starting-factories-and-opening-chats).
  It reads `scheduler.alive` of the status document and, for
  `schedulerEnabled: false`, the provider state of `/api/launchers`. Without
  a launcher row the scheduler decides; until the first session check ends, a
  factory whose scheduler is not alive reads "Checking...". The overview
  reads that route every 30 seconds while it is visible. A factory screen
  reads it once, and keeps reading only while the scheduler is disabled,
  because each read starts a PowerShell process. An unreadable
  factory is not running. Each card has the running indicator,
  the scheduler health and phrase, active workers and capacity, how much waits
  for the operator: the number of rows its factory screen's "Waiting for you"
  section shows, with the items by type (`operatorItems[].type` of the status
  document), "AI or CI": the number of rows of its factory screen's AI
  section, and the newest
  event of its log (`lastEvents` of `/api/factories`, then `lastEvent` of each
  `events` message; the overview reads no factory on its own), its type as
  words ("Task baseline") and its task by title with the ID beside it. A
  scheduler whose health is `dead` while nothing is runnable
  (`actionRequired` false and no `counts.nativeRunnable`) keeps its phrase but
  shows a grey "stopped, nothing to do" badge; red stays for a dead scheduler
  with runnable work. A factory
  that cannot be read is a red card with its error. A card opens the factory
  screen. Old factory records (`orphaned: true`) get no card and are not
  counted in the machine figures; a line below the cards says how many are left out, and a
  click on it lists each one with its title, `projectId`, runtime folder,
  runtime home, configured repo (`configRepo`), recorded repository, when its
  state was last written and the reason, so a factory taken for an old record
  by mistake can still be found, and the PowerShell commands that preview and
  remove it (`factory purge record <projectId>`, then with `-Yes`). On this
  computer's paired page each one also has a Remove button; its confirmation
  names every folder (each copy of the ID in another runtime home goes too,
  with `-AllCopies`) and, for each copy whose state was written within 7 days,
  that time and why it may still be a live factory (`-Force`); a copy in a
  plugin checkout's `runtime/` folder gets a second confirmation naming that
  folder (`-IncludePluginRuntime`); the console runs the same command through
  `POST /api/factories/<projectId>/remove-record`. A record with a task or
  session still recorded as active has no button: it says to remove it from
  PowerShell, with `-Force` in the command shown. The phone never gets it; a
  page without the button says that removal runs only in PowerShell from there.
- **Factory screen** (`#/factory/<projectId>`): status, freshness, the event
  log read state and the tasks in groups: waiting for you (with what each
  waits on), running (with stage), in progress with an AI action or CI (with
  its reason and command), done tasks whose production report or source
  completion is pending (not in progress, so neither "AI or CI" nor
  "Unfinished" counts them), failed, queued, parked (`held`, `rejected`) and the
  recently finished tasks (done, removed, and failed ones only the event log
  names), newest first. A task whose owner is the operator
  waits for you, one whose owner is `orchestrator` or `ci` is an AI action
  (blocked, a review without reviewer, PR checks). The AI section also has a
  row for every orchestrator item (`orchestratorItems`) whose task is not
  there, such as a factory item without a task or the item of a failed or
  running task, with its reason and command. A failed task the ledger still
  holds and the operator does not own is in Failed, never among the finished
  ones, with its reason (`reason`, else its item's reason or `stateText`) and
  what to do (`nextAction`, else its item's command, else `factory inspect`).
  The finished group keeps the 10 newest from the event log. Done
  tasks are not in the status document's task list, so they come from
  `history` and are named by its `finishedTasks`, which also adds finished
  tasks the event log read does not name. A task event newer than the status
  document wins: an unfinished task the status read has not caught up with is
  shown from its events and marked so, and a task finished since moves to the
  finished group without that mark. Each task
  shows its age and the time since its last change, and links to its
  conversation and, when the inbox holds something of it, to its inbox entry
  (`#/inbox?task=<projectId>/<taskId>`): "Questions (N)" with its open
  questions, else "Decision in the inbox" or "In the inbox"; a task with
  nothing there, such as a running one, has no inbox link. "Waiting for you"
  has a row for every operator item: an item whose task is not listed there,
  or a factory item without a task, is a row of its own with its reason and
  command, and "Waiting on you" counts those rows. Its conversation
  (`#/factory/<projectId>/task/<taskId>/conversation`) opens at the latest
  message. A click on a task card expands it: its details (state, reason,
  next command, and from `factory inspect -NoReconcile` through
  `/api/factories/<projectId>/tasks/<taskId>/details` its commit, branch,
  worktree and review verdict, read once per status of the task and only for
  a task the factory knows), then its event history by event label and local
  time with the gaps of the log inside its range; an event with a session
  links to the conversation at that session. Above the groups, a search covers the conversations of the
  unfinished tasks and the 10 most recently finished ones, and lists the tasks
  it searched. Its Metrics button opens the factory's
  weeks. A direct link to an old factory record, or to the conversation of
  one of its tasks, shows only a notice that it is an old record without a
  repository, with the reason, and a link back to the overview, instead of a
  factory or task screen; nothing of it is read.
- **Conversation** (`screens/conversation.jsx`, `Conversation.jsx`):
  `#/factory/<projectId>/task/<taskId>/conversation?anchor=<anchor>&from=<route>`.
  The messages of every session of the task in order, each with its speaker
  (`orchestrator`, `worker`, `user`, `operator` for a person writing to an
  orchestrator, `tool` for a turn that only ran tools, `system`), its UTC
  time shown in local time and its session. Long text and tool steps start
  collapsed; a tool step shows its input summary and output length, because
  the index never returns tool output. Without `anchor` the page opens at the
  latest message; `session=<id>&at=<time>` opens it at an event's session.
  Earlier and later pages load as the reader scrolls. A found anchor is
  scrolled to and highlighted; an unknown one shows a notice and the page
  opens at the start. A search box searches the whole conversation, not only
  the loaded pages. Session problems and notices are banners. Text the agent
  runtime injects into a user turn (`<system-reminder>`,
  `<tools-used-before-summary>`, a local command's caveat and output) is
  shown collapsed as injected system text, open when a search link points at
  that message, and a turn of nothing else is labelled `system`, never
  orchestrator, operator or user. A slash command the operator typed
  (`command-name` and `command-args`) is shown as their text, for example
  `/factory go 123`, labelled `operator`. An assistant turn that quotes such
  tags is shown as written. A conversation that
  cannot be read shows its error, says so in its header and offers no paging.
- **Back link**: `from` is used only when it is an in-app hash route: it
  starts with `#/` and has no `//`, backslash, white space or control
  character, so it can name no scheme or host and is no open redirect.
  Otherwise the back link goes to the task's factory screen. The inbox links
  to a question's message with `anchor` and `from=#/inbox...`; these
  parameter names are a contract (`paths.conversation` and `safeFrom` in
  `console/ui/src/routes.js`).
- **Metrics** (`#/metrics`, `Metrics.jsx`): the read time in local time, the fixed board baseline with its
  source and period, then the current UTC week in total and per factory:
  tasks done, creation and pickup to done, the operator wait by kind, the share
  done without operator input, failures and escaped defects (`not recorded`).
  Each factory opens its weeks (`#/metrics/<projectId>`). The gaps that can
  affect a week are listed right below its measures. The page does not update
  live; Refresh reads again. The header links to it.
- **Live**: every `events` message for the open factory refetches its screen
  and its open task, each one request at a time, so an older answer never
  overwrites a newer one. When the browser gives up on the stream, the page
  opens it again after 3 seconds, doubling up to 30, and reloads the snapshot.
  While the stream is down a banner says the page may be out of date and when
  the last update arrived; the header shows Reconnecting.
- **Routes**: each screen is a module in `console/ui/src/screens` that
  exports `route = { name, pattern, component }`, collected by `main.jsx`, so
  a new screen adds a file and edits no other screen's line. Patterns are
  literal segments and `:name` parameters; literal segments win. Two screens
  with one pattern, or with patterns that differ only in parameter names
  (`/factory/:a` and `/factory/:b`), make `buildTable` throw when the page
  loads, so the console shows nothing until one is renamed; the build does
  not check it. A hash no screen has shows a short notice. `paths` in
  `console/ui/src/routes.js` builds the links, also to the inbox screen
  (`screens/inbox.jsx`); `paths.metrics(projectId)` opens one factory's metrics
  (`screens/factory-metrics.jsx`) and `paths.conversation(projectId, taskId,
  { anchor, session, at, from })` a conversation.
- **Inbox** (`screens/inbox.jsx`, `Inbox.jsx`, `QuestionRecord.jsx`,
  `DecisionCard.jsx`): see [Inbox](#inbox). Answer buttons are at least 44 pixels high.
- **Gap banner** (`GapBanner.jsx`): every unknown schema, stale status,
  incomplete event read, `seq` gap and session problem is listed, never
  collapsed into a number.

## Autostart

`factory console install` registers the Task Scheduler task
**AI Factory Console** for the current user:

- trigger: at logon of that user;
- principal: the user, interactive logon, `RunLevel Limited`: it never runs
  elevated;
- action: `wscript.exe //B scripts\console-logon.vbs <pwsh> <factory.ps1> <port>`,
  which runs `factory console start --port <port>` without a window and
  returns its exit code;
- settings: start when available, one instance, battery allowed, 5-minute
  limit for the start command itself (the service keeps running after it).

Registering a task for your own account needs no elevation. If Windows answers
"Access is denied", run `factory console install` once from an elevated
PowerShell; the task still runs with the limited token. That command is the
only one that may run elevated: never run `factory console setup` elevated
(it refuses). A task registered elevated may refuse later updates from a
normal session; setup then warns and still starts the console.
`factory console uninstall` removes the task. `factory console status` shows
whether it is installed.

## Building the interface

```powershell
cd console
npm ci
npm run build
npm test
```

`npm run build` writes `console/dist` with fixed names (`index.html`,
`theme.js`, `assets/console.js`, `assets/console.css`, `LICENSES.md`), so the
paths in `MANIFEST.json` and `maintenance/public-files.txt` never change.
Commit the result. The build:

- minifies without license comments and writes the notices of the bundled
  packages to `dist/LICENSES.md`;
- writes the name of the horizontal-rule element with an escape, because the
  public mirror's text policy refuses that word; the browser reads the same
  name;
- fails when a built file contains non-ASCII text, a URL host other than the
  XML namespaces and React's error page, or a match of the mirror's deny-list.

Every dependency is a pinned development dependency in
`console/package-lock.json`; the service itself has none. After changing a
dependency, run `npm run lock`: it updates the lock file and removes the
funding links npm records there, which the public mirror's URL review refuses.
The build fails while the lock file holds any host but the npm registry.

## Tests

- `console/test/*.test.js` (`npm test`, Node's built-in runner): the
  `127.0.0.1`-only bind, Host, cross-site `Origin`/`Sec-Fetch-Site` and proxy
  refusals and the identity hook; phone access (a missing, foreign or forged
  login, a wrong `Host`, a cross-site `Origin`, Funnel, a request from this
  machine, the owner with proof, and direct loopback unchanged), the serve
  configuration reader and the per-connection proof; task IDs that could bind as a parameter and
  unknown tasks, which start no child process; the minimum interval between
  change-driven status reads, one shared reconciliation per factory and a
  child killed on timeout; the API
  over fixture status JSON, including an unknown schema and a failed read;
  event logs with gaps, reordering and incomplete reads; session pages with
  missing, rejected, unreadable, unscoped, partial-line and unindexed cases;
  the index notices; search validation, bounds, literal matching across every
  page and task, pending and failed reads, unknown factories and tasks and
  cross-site refusal; a factory search whose reads outlast the cache lifetime,
  which must complete with one read per task and one reconciliation; anchors
  across pages, moved anchors, event sessions, a failed whole read and the
  last page; pages served from a whole read without more `factory sessions`
  runs; the conversation store's paging, age and size bounds and its urgent
  reads;
  the read bridge against a real log with a missing segment and a partial line,
  also through the metrics operation, which keeps an unchanged log's read and
  reads a changed one again; probes and event reads answered while a slow
  metrics read runs in its own bridge; the metrics routes (`metrics.test.js`):
  `weeks` and factory ID validation, unknown factories, GET-only and the
  identity refusals, the shared and refreshed read, weeks sliced from one
  26-week read, a failed read;
  server-sent delivery, change-driven polling, reconnect replay and resync;
  a new task event reaching a subscriber within 5 seconds at the shipped
  intervals while the status read is held back; event reads that do not wait
  for a slow status read; task summaries from the event log; the task groups
  and the waiting-for-operator counts against `test/fixtures/status-v1.json`;
  factory titles and folder names, the running rule for every scheduler and
  provider state, the Start/Stop button, the two groups and their order, the
  old record left out of the overview
  (and listed on demand), the machine figures, the inbox, the probes, event
  and question reads and the metrics, every task route and write of it
  refused, its direct link and its notice, the server and interface rules in
  step, and the tab titles (`factories.test.js`, `api.test.js`,
  `inbox.test.js`, `inbox-api.test.js`, `metrics.test.js`);
  the route table with the conversation route and its `from` back link
  check; the inbox grouping and order, a foreign or closed record, a repeated
  question merged into its open record shown once, the anchor and inspect
  parsing; per-factory question invalidation, at most two reads at a time and
  the minimum interval per factory; every answer refusal (no Origin or
  Sec-Fetch-Site, no or unknown paired cookie, missing or wrong token,
  cross-site, content type, size with and without `Content-Length`, JSON,
  record ID, project, record, ownership, closed, numbers, choice, text with
  controls or invisible formatting characters, changed, not answerable), none
  of which runs a command; pairing (an unpaired local client gets no token and
  cannot write, a client with only the paired cookie and forged browser
  headers gets no token and cannot answer or GO, a used, expired, replaced or
  wrong code is refused, the cookie flags, a paired page answers, GOs and
  rejects and keeps working after a reload, a cookie from another console
  start is unknown, a session ends after 72 idle hours and after 14 days with
  an injected clock); a write that outlives its timeout reported as running
  with its item locked; the answers kept after a changed record is read
  again; an answer to a task waiting for GO that runs only `factory question
  answer` and leaves the task waiting; a stored pairing kept when an older
  token is refused (`pairing-store.test.js`); phone writes
  (`phone-writes.test.js`: an unpaired phone stays read-only, a phone cannot
  ask for a code or spend a laptop code, a phone code pairs only the phone, with
  a Secure cookie, on the stripped path, and its session never works from the
  laptop); the CLI argument arrays, run without a shell, against a mocked CLI.
- `tests/console.tests.ps1` (run by `tests/run-tests.ps1`): start, stop and
  status idempotency, the loopback listener, the token kept out of status,
  `factory console pair` against the real service (no open GET serves a token,
  the code is not on disk, the page pairs once, a used code is refused,
  `factory console pair` is refused with each agent-shell variable and prints
  no link or code, `--phone` prints a ts.net link without the path secret
  and needs phone access), dead and reused PIDs, a corrupt record, an abandoned lock,
  a busy port, argument errors, `factory console tailscale` and the phone
  access status, the logon task with the Task Scheduler mocked, and the Node
  tests.
- `tests/console-inbox.tests.ps1`: a fixture factory's record answered through
  the endpoint with the real factory CLI (`console/test/inbox-e2e.js`): the
  script pairs and sends the requests the paired page would send, with Node's
  `fetch`; the answer reaches `answer-task.ps1` verbatim, the record closes as
  answered by the operator and the task resumes. It also rejects two tasks
  with reasons that start with a dash and an en dash, as the console runs
  `factory reject -Keep`.
- `tests/console-install.tests.ps1`: `setup` with the Task Scheduler mocked:
  a missing or too-old Node, missing files, an elevated session and a busy
  port change nothing; a fresh install with zero factories; re-runs that keep
  the matching task and `console.json` and `tailscale.json` byte for byte;
  restarts for another folder, a changed bridge script, another port,
  `tailscale.json` changed or removed and a missing or malformed
  `setup.json`; an elevated task that refuses the update; no secret or token
  in the output; and the CLI usage.
- No test runs a browser: the React interface (pairing page, read-only state,
  answer and decision forms) is checked by building it, not by an automated
  browser test.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `start` says Node.js is required | Install Node.js 20.11 or newer, or set `CLAUDE_FACTORY_NODE`. |
| `The console exited during startup ... Port is already in use` | Another program holds the port. Pick another with `--port` or `CLAUDE_FACTORY_CONSOLE_PORT`. |
| `status` shows `(not answering)` | See `console.log`; `factory console stop` ends the process, then start again. |
| A stale record is reported | The service ended without `stop` (a crash or a reboot). The next `start` or `stop` removes it. |
| The page shows "Factory status cannot be shown" | `factory status --json --all` returned an unknown schema version or failed: the console and the plugin are from different versions, or the command fails; run it in a terminal. |
| Event gaps or an incomplete read | The factory lost events or a segment is missing; see [FACTORY-EVENT-LOG.md](FACTORY-EVENT-LOG.md). The console only reports them. |
| Sessions are missing or rejected | See [SESSION-INDEX.md](SESSION-INDEX.md); the reasons are those of `factory sessions`. |
| The inbox says "Read-only until this browser is paired" | Run `factory console pair` in your own PowerShell terminal (not in a worker, orchestrator or Claude Code shell) and open the printed link in this browser within 2 minutes; for the phone, run `factory console pair --phone` on the laptop, in your own PowerShell terminal, and open its link on the phone within 10 minutes. A console restart unpairs every browser, and a pairing ends after 72 hours without a write or reload and after 14 days in any case. |
| "The pairing link is used, expired, unknown or meant for another device" | Each link works once, within 2 minutes (10 for `--phone`), only the newest one works, and a `--phone` link works only on the phone. Run `factory console pair` again. |
| A write answers "Still running" | The factory command took over 5 minutes and still runs; the inbox updates when it ends. Do not send it again; check the task with `factory inspect`. |
| `Request refused (cross-site)` or `(origin)` | The page was opened from a link on another site, or another page called the API. Open `http://127.0.0.1:<port>/` from the address bar or a bookmark. |
| The phone gets `Request refused (...)` | See the table in [CONSOLE-PHONE.md](CONSOLE-PHONE.md#troubleshooting). |
| A task's conversation answers 404 | Only tasks in the status document (unfinished tasks) have a conversation route; read a finished task with `factory sessions <task-id>`. |
| The page is not live | The header shows Reconnecting while the stream is down; the browser retries every 3 seconds and replays what it missed. |
| The console does not start at logon | `factory console status` shows whether autostart is installed; Task Scheduler shows the last run result of AI Factory Console. |

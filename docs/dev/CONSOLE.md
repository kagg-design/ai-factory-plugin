# Local console

`factory console` runs a small local web service that shows every factory on
this machine and updates the page live. It is a reader: it shows what the
factory commands report, holds no factory lock, writes no factory state and is
not needed by any factory or scheduler. Stopping it, or a crash, changes
nothing for them.

It has the service, its read API and live stream, the factories overview,
the factory screen with its tasks by state, the metrics page, the
conversation page with search, and the gap, error and disconnection banners.
Answers, GO and the inbox are separate work. The service accepts direct
requests from this machine, and, when the owner sets it up, requests from
their own phone through `tailscale serve`: see [CONSOLE-PHONE.md](CONSOLE-PHONE.md).
To install or update it on your own machine in one step, follow
[CONSOLE-INSTALL.md](CONSOLE-INSTALL.md).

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
| `console.json` | PID, process start time, port, instance ID and the shutdown token of the running service. |
| `console.log` | The service log, rotated at 1 MiB to `console.log.1`. Startup failures are written here too. |
| `tailscale.json` | Phone access: owner login, ts.net name and path secret. Readable by the current Windows account only; kept across restarts. |
| `setup.json` | Written by `setup`: the folder, the port and a hash of `console/server`, `console/dist`, `scripts/` (the read bridges dot-source them) and `MANIFEST.json` it started, so a re-run knows whether to restart. A missing or malformed file counts as absent. Uninstall leaves it; delete it by hand. No secret. |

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
| `scripts/console-bridge.ps1` | The read bridge: one JSON request per line on stdin, one answer per line on stdout. The console runs two, one for metrics. |
| `console/server/main.js` | Entry point. |
| `console/server/app.js` | HTTP routes, static files, security headers. |
| `console/server/identity.js` | The request identity hook and the direct loopback resolver. |
| `console/server/tailscale.js`, `tailscale-state.js`, `tailscale-proof.js` | Phone access: the resolver, the Tailscale state monitor and the per-connection proof. |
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
the API accepts only task IDs matching `^[A-Za-z0-9][A-Za-z0-9._-]*$` (at
most 128 characters) and starts nothing for a task the status document does
not list.

## Read contracts

The service reads factory data only through these, and nothing else:

1. **Machine status**: `factory status --json --all`, schema version 1
   ([status-json.md](../status-json.md)). A document whose `schemaVersion` is
   not `1`, or that is not an object with a `projects` array, is an error: the
   API returns `error.kind = "status-schema"` or `"status-invalid"` and no
   document, and the page shows a red banner instead of guessing what the
   fields mean. A failed read keeps the last good document with
   `stale: true`, and the page says so.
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

The console reads no structured question records and has no questions
endpoint; the inbox task adds them.

## HTTP API

All routes answer JSON with `Cache-Control: no-store`. Errors have the form
`{ "error": { "kind": "...", "message": "..." } }`.

| Route | Answer |
| --- | --- |
| `GET /api/health` | `ok`, `instanceId`, `pid`, `port`, `host`, `startedAt`, `version`, `tailscale` (phone access state, never the secret). |
| `GET /api/factories` | `{ fetchedAt, stale, error, document, lastEvents }`: the status document of every factory, or `null` with an error. `lastEvents` maps the `projectId` of each factory whose event log the service has already read to its newest event, or `null` for an empty log; this request reads no event log itself. |
| `GET /api/factories/<projectId>` | `{ status, project, events, history }`. `events` has `complete`, `passes`, `gaps`, `error`, `count`, `lastSeq`, `readAt`, `replayedStatuses` and the 50 most recent events. `history` has one entry per task of the event log, newest activity first, at most 100: `taskId`, `status` (replayed from its `task.*` events, `removed` after `task.removed`), `lastType`, `firstAt`, `lastAt`, `lastSeq`, `count`. 404 when the factory is not in the status document. |
| `GET /api/factories/<projectId>/tasks/<taskId>/events` | `events`, `complete`, `passes`, `error`, `replayedStatus`, `projectComplete`, `projectGaps`, `gapsInTaskRange`. |
| `GET /api/factories/<projectId>/tasks/<taskId>/conversation?offset=0&limit=100` | `{ conversation, anchor, problems, notices, reconcile, error }`. `conversation` is the `factory sessions` document; `limit` is 1-1000 and `offset` 0-2147483647. 404 when the task is not in the status document. Instead of `offset`, at most one of: `anchor=<anchor>` (1-300 characters), `session=<sessionId>[&at=<time>]` (an event's session: its last message at or before the time, else its first; `at` is ISO 8601 with seconds and a zone, such as `2026-12-01T10:00:00Z`) or `tail=1` (the last page). With `anchor` or `session` the answer is the page that holds the message, aligned to `limit`, and `anchor` is `{ anchor or session/at, found, message }`; a message that is not found opens the first page. When the whole conversation cannot be read, the first page is read instead and `anchor` also has `error`. |
| `GET /api/factories/<projectId>/search?q=<text>[&taskId=<id>][&offset=0][&limit=20]` | `{ query, taskId, results, paging, tasks, complete, error }`. `q` is 1-200 characters, matched as literal text, case-insensitively, in message text and tool step summaries; it is never a pattern. Without `taskId`, every task the status document lists is searched. `limit` is 1-100 and `offset` 0-100000. Each result has `taskId`, `sessionId`, `anchor`, `role`, `sessionRole`, `timestamp`, `field` (`text` or `tool`) and a one-line `snippet` of about 120 characters around the match. `tasks` gives each task's `state` (`searched`, `pending` or `error`), message count, `truncated` and match count. 404 for an unknown factory or a `taskId` it does not list. |
| `GET /api/metrics?weeks=8` | `{ status, scope: "all", projectId: null, report, error }`: the weekly report of every factory in the status document and their total ([FACTORY-METRICS.md](FACTORY-METRICS.md)). `weeks` is 1-26. `report` is `null` with `error.kind = "metrics-read"` when the bridge failed, and `null` without an error when the status document itself is unusable (see `status.error`). |
| `GET /api/factories/<projectId>/metrics?weeks=8` | The same for one factory (`scope: "factory"`). 404 when the factory is not in the status document. |
| `GET /api/stream` | The event stream, below. |
| `POST /api/console/shutdown` | Used by `factory console stop`; needs the `X-Console-Token` header from `console.json`. |

A task ID outside the pattern in [Child processes](#child-processes) is
refused with 400 (`error.kind = "task-id"`) on both task routes and as the
search `taskId`. Other invalid parameters are 400 with `error.kind` `paging`,
`query` or `target`. A refused request starts no child process. On the
metrics routes, a factory ID that does not match
`^[A-Za-z0-9][A-Za-z0-9._-]*$` (at most 200 characters) is refused with 400
(`project-id`), and a `weeks` value that is not a whole number from 1 to 26
with 400 (`weeks`), before anything is read. Concurrent metrics requests share
one bridge read, whatever their `weeks`; a result is reused until a factory's
event log or the status document changes or 60 seconds pass, and a failed
read is not reused.

The API is read-only: any other method is refused with 405. Future actions
must call existing factory CLI commands and nothing else; answers, GO and inbox
actions are not part of this version.

## Live updates

`GET /api/stream` is a server-sent event stream. Messages:

| Event | Data |
| --- | --- |
| `hello` | `instanceId` of this service run and `lastId`. Sent on every connection, without an ID. |
| `status` | The `/api/factories` snapshot without `lastEvents`, when anything but ages and heartbeat times changed, or the error changed. |
| `events` | `{ projectId, events, readState, baseline, lastEvent }`: the events that are new since the last read of that factory's log, its read state and its newest event (`null` for an empty log). The first read of a log is a `baseline` with no events. |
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
  text through the API. Only the shutdown route needs the token.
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
  the service in its environment, never on its command line.

## Interface

The page is phone-first and uses the design system's tokens, base components
and phone layout, adapted from the in-house product app: the colour tokens in
`console/ui/src/styles/app.css` for light and dark, the Tailwind configuration
that names them, and the base buttons, status badge and count bubble in
`console/ui/src/components/base.jsx`. Where the app and the design system
artifact differ, the app wins. The theme follows the system unless chosen in
the header, and is set before the first paint.

- **Header**: the name, the live connection state and the theme switch.
- **Overview** (`#/`): one card per factory with `running` or `idle`, paused,
  the scheduler health and phrase, active workers and capacity, the count of
  items waiting for the operator with their types (`counts.operatorItems` and
  `operatorItems[].type` of the status document), AI actions and the newest
  event of its log (`lastEvents` of `/api/factories`, then `lastEvent` of each
  `events` message; the overview reads no factory on its own). A factory
  that cannot be read is a red card with its error. A card opens the factory
  screen.
- **Factory screen** (`#/factory/<projectId>`): status, freshness, the event
  log read state and the tasks in groups: waiting for you (with what each
  waits on), running (with stage), in progress with an AI action or CI (with
  its reason), queued, parked (`held`, `rejected`) and the recent done,
  removed and failed tasks, newest first. A task whose owner is the operator
  waits for you, one whose owner is `orchestrator` or `ci` is an AI action
  (blocked, a review without reviewer, PR checks), and a failed task the
  operator does not own is finished. The finished group keeps every task the
  status document still lists and the 10 newest from the event log. Done
  tasks are not in the status document, so they come from `history`. A task
  event newer than the status document wins: a task the status read has not
  caught up with is shown from its events and marked so, and a task finished
  since moves to the finished group. Each task
  shows its age and the time since its last change, and links to its
  questions (`#/inbox?task=<projectId>/<taskId>`) and its conversation
  (`#/factory/<projectId>/task/<taskId>/conversation`), which opens at the
  latest message. Expanded, it shows its event history with the gaps of the
  log inside its range; an event with a session links to the conversation at
  that session. Above the groups, a search covers the conversations of the
  tasks the status document lists. Its Metrics button opens the factory's
  weeks.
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
  the loaded pages. Session problems and notices are banners.
- **Back link**: `from` is used only when it is an in-app hash route: it
  starts with `#/` and has no `//`, backslash, white space or control
  character, so it can name no scheme or host and is no open redirect.
  Otherwise the back link goes to the task's factory screen. The inbox links
  to a question's message with `anchor` and `from=#/inbox...`; these
  parameter names are a contract (`paths.conversation` and `safeFrom` in
  `console/ui/src/routes.js`).
- **Metrics** (`#/metrics`, `Metrics.jsx`): the fixed board baseline with its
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
  before it exists; `paths.metrics(projectId)` opens one factory's metrics
  (`screens/factory-metrics.jsx`) and `paths.conversation(projectId, taskId,
  { anchor, session, at, from })` a conversation.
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
  and the route table with the conversation route and its `from` back link
  check.
- `tests/console.tests.ps1` (run by `tests/run-tests.ps1`): start, stop and
  status idempotency, the loopback listener, the token kept out of status,
  dead and reused PIDs, a corrupt record, an abandoned lock, a busy port,
  argument errors, `factory console tailscale` and the phone access status,
  the logon task with the Task Scheduler mocked, and the Node
  tests.
- `tests/console-install.tests.ps1`: `setup` with the Task Scheduler mocked:
  a missing or too-old Node, missing files, an elevated session and a busy
  port change nothing; a fresh install with zero factories; re-runs that keep
  the matching task and `console.json` and `tailscale.json` byte for byte;
  restarts for another folder, a changed bridge script, another port,
  `tailscale.json` changed or removed and a missing or malformed
  `setup.json`; an elevated task that refuses the update; no secret or token
  in the output; and the CLI usage.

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
| `Request refused (cross-site)` or `(origin)` | The page was opened from a link on another site, or another page called the API. Open `http://127.0.0.1:<port>/` from the address bar or a bookmark. |
| The phone gets `Request refused (...)` | See the table in [CONSOLE-PHONE.md](CONSOLE-PHONE.md#troubleshooting). |
| A task's conversation answers 404 | Only tasks in the status document (unfinished tasks) have a conversation route; read a finished task with `factory sessions <task-id>`. |
| The page is not live | The header shows Reconnecting while the stream is down; the browser retries every 3 seconds and replays what it missed. |
| The console does not start at logon | `factory console status` shows whether autostart is installed; Task Scheduler shows the last run result of AI Factory Console. |

# Claude Factory Operator Guide

This guide covers day-to-day factory operation: starting the orchestrator,
reading `/factory status`, opening a task conversation, reviewing a result,
and authorizing integration.

## 1. Factory components

The factory has four distinct layers:

1. **Orchestrator** — the main Claude or Codex Factory conversation. Start it
   with `factory start` or `factory start -Agent codex`.
2. **Factory task** — a persistent queue entry created by native code. An
   Asana ID looks like `9000000000000001`, another adapter ID looks like
   `linear:ENG-123`, and an operator-created task uses `local:...`.
3. **Worker** — a separate Claude Code or Codex session for one task. Claude
   workers appear in Agent View; Codex workers have a resumable thread UUID.
4. **Native scheduler** — one hidden PowerShell process that reconciles workers,
   fills capacity, executes formally approved publication plans, publishes a
   heartbeat, and sleeps without consuming AI turns.

Queue state, session metadata, and worker results are stored independently of
the orchestrator conversation:

```text
<plugin>\runtime\projects\<project-key>\state.json
```

Closing the orchestrator or starting a fresh orchestrator conversation does
not remove tasks, worker sessions, branches, commits, or worktrees.

The launcher stores separate exact conversation UUIDs for the Claude and Codex
orchestrators in private project runtime. Normal startup resumes the selected
conversation. A per-repository mutex prevents two live orchestrators.
Codex additionally uses one persistent loopback app-server per runtime home;
all Factory Codex terminals under that home connect to it as clients.

## 2. Safe startup

In a fresh clone, run `factory init` **before** startup or commands that
create the private project context. See [project profiles](PROJECT-CONFIG.md#project-profiles).
For an existing factory continue using its saved settings. The steps below
also cover the legacy setup path.

Start the factory from the target Git repository:

```powershell
cd C:\Projects\your-app
factory start
```

Claude is the default full runtime. Select Codex for both the orchestrator and
new workers when needed:

```powershell
factory start -Agent claude
factory start -Agent codex
```

Omitting `-Agent` always selects Claude. The selection is stored in private
project `config.json` and affects only new attempts. Existing Claude and Codex
workers keep their original runtime and can coexist while they finish.

Normal Claude startup creates a fresh orchestrator with `claude --bg`, or
restarts a registered stopped orchestrator with `claude respawn`. It verifies
the native background row and conversation UUID, then runs `claude attach` in
the same terminal. An existing live background orchestrator is attached directly.
The initial bootstrap opens the interface and waits for the operator without
replaying the previous command. Factory loads the plugin, applies the permission
mode, optional model and rotation handoff, and requests Remote Control with
`--remote-control`. Check the [current bridge](#reach-a-claude-orchestrator-from-your-phone)
after starting or restarting Claude.

The last verified conversation identity is not replaced if Claude unexpectedly
forks or reports an invalid row. An uncertain launch leaves a private
`orchestrator-launch.json` receipt. A repeated normal start resolves its recorded
row without launching again; unknown or mismatched identities fail closed with
the receipt path for diagnosis. Do not delete the receipt or use `-New` to
bypass an unresolved launch. Failed terminal attachment is retried by attaching
the already-verified session, not by creating another conversation.

The Codex form creates or reuses `Factory <alias>` as an
app-backed Codex task, starts or reuses the Factory-managed app-server, enables
Remote, and attaches the terminal with `codex --remote`. Desktop, phone, the
terminal, and `factory agents` therefore address the same server-owned thread
instead of competing for its JSONL file. Phone access is ready only when the
launcher prints `Codex Remote: connected`. The first start after upgrading
replaces a saved standalone Codex orchestrator with one app-backed task;
subsequent starts validate and reuse it without duplicates.

Then check its state without waiting for AI interpretation:

```powershell
factory status
```

From inside the orchestrator conversation, direct shell mode runs the same
code:

```text
!factory status
```

In Claude, the AI-backed form is:

```text
/factory status
```

In Codex, use natural commands without `$factory`:

```text
factory status
factory new
factory review <task-id>
```

If orchestration was stopped or paused:

```powershell
factory resume
```

### Why normal startup should not use `-Continue`

Claude Code interprets `--continue` as "continue the newest conversation in
the current directory." That conversation may belong to a scheduled task,
ordinary development work, or another session rather than the factory.

Start the factory without flags for normal use; it resumes the stored
orchestrator. Set `orchestrator.name` in the private project config to a short
label such as `ExampleApp`, or run `factory start -Name ExampleApp` to save it.
Both runtimes use `Factory ExampleApp` for the orchestrator and
`ExampleApp · <task-id> · <title>` for its workers. For local tasks the ID is
the eight-character task code; Asana tasks retain their full GID. There are
no `worker` or `orchestrator` suffixes. Worker titles use the remaining space
in a 64-character display budget; the complete factory label and normal task
IDs take priority when they exceed that budget. With no explicit label,
Factory uses the repository folder name exactly, preserving its case,
punctuation and full length, with no hash suffix. For example, `acme-logger`
becomes `Factory acme-logger`. Internal project keys retain their path hashes
for separate runtime storage. The old generic configured value
`Claude Factory Orchestrator` also uses the complete folder name.

An existing live Claude conversation retains its current label until an
explicit `factory restart` from PowerShell after exiting the TUI. Restart
verifies the saved transcript, stops the old background row, removes only its
Agent View entry, and resumes the exact UUID under the configured label. A
failed UUID check prevents attachment to a copy. A saved conversation whose
process has already exited can receive the new label on its next normal
start, after the same transcript/UUID checks. Pending launches from the old
label format are recovered before attempting another launch.

Restarting the orchestrator does not rename, stop, or relaunch its workers.
Existing Claude worker rows retain their names through same-session replies;
new attempts launched through the normal task lifecycle use the new naming
format. Do not retry or interrupt working tasks just to change their labels.
The native Claude background CLI has no separate rename command; Factory does
not edit its private session registry to simulate one. Legacy names remain
supported by reconciliation and cleanup, using the exact worktree or recorded
session identity rather than treating a display name as ownership proof.

Codex orchestrator startup updates its native title through `thread/name/set`
on the verified saved thread, without starting an extra turn. For a new Codex
worker, a detached launch helper observes that process's `thread.started` event
and applies the same title through the native API. Its status is recorded next
to the attempt artifacts in `*-codex-name.json`; a failure is exposed as a
`Session name warning` in inspection and cannot stop the worker or change its
result. No existing worker conversation is renamed by a source update alone.

Claude-generated numbered names such as `Claude Factory Orchestrator (2)`
belong to the same orchestrator family only in the exact repository. A live
matching conversation takes precedence over a stale saved UUID. A stopped
numbered copy created after the saved identity is also recovered; older
history cannot override a deliberately refreshed identity. Startup removes
obsolete completed orchestrator rows from Agent View, keeping their
conversation transcripts and all unrelated sessions.

For manual recovery of a legacy conversation that predates
the stored identity, use:

```powershell
factory start -Resume
```

In the resume picker, inspect the conversation preview instead of relying only
on its name. An unrelated resumed session may previously have been renamed
`Claude Factory Orchestrator`.

The explicit legacy `-Resume` picker and `-Continue` still open an interactive
Claude session. Use ordinary `factory start`/`factory restart` for the
background-first interface described here.

Use `factory start -New` only to deliberately replace the stored
conversation. The launcher still refuses to create a new one while a matching
interactive or background orchestrator is live.

### Reach a Claude orchestrator from your phone

Run `factory status` or `factory doctor` in the project. Open the **Remote
Control URL** shown for the saved background session. After a rotation, older
entries on claude.ai may still have the same `Factory <alias>` name. Factory
leaves those remote entries alone. It checks the repository and conversation
UUID before using the background job's bridge ID for the link.

- **Process running** means the local process exists, even after a completed
  turn. Check the [Remote Control panel](https://code.claude.com/docs/en/remote-control#check-connection-status)
  with `/remote-control` in that session to verify the connection or get its
  URL and QR code if Claude has yet to expose the bridge ID.
- **Offline** means the local process stopped. Run `factory start` locally
  from the project to wake it, then check the URL again. A saved link can
  outlive the connection.
- **Unknown** means Factory could not verify the process. Inspect
  `claude agents` locally. If a launch is pending, run `factory start` to
  resolve it before choosing a remote session.

To keep remote access available while idle, leave the session attached or
select it in Agent View and press **Ctrl+T** to pin it. Claude's
[supervisor](https://code.claude.com/docs/en/agent-view#the-supervisor-process)
can stop an unpinned, unattached process after about an hour of inactivity.
Remote Control [needs the local process](https://code.claude.com/docs/en/remote-control#limitations)
even when the conversation is saved.

### Restart the orchestrator process without losing its conversation

When Claude Code reports `Update installed · Restart to update`, or when only
the orchestrator TUI needs a clean process, exit that TUI to PowerShell and run:

```powershell
factory restart
```

No Agent View ID is needed. For Claude, the command finds only live
`Claude Factory Orchestrator` rows (including numbered copies) whose canonical
working directory matches this repository, stops them, and resumes the selected
conversation with
the currently resolved Claude executable. For Codex, run it after exiting the
foreground Codex TUI and it resumes the stored thread. It does not stop or
restart the native scheduler, workers, task worktrees, or browser preview.

A registered Claude background session is restarted with native `claude
respawn`, not `--bg --resume` (which can fork that conversation). Factory first
checks that its saved transcript exists, because native respawn can replay the
original prompt when history is missing. It then waits for the original UUID:
Claude may temporarily advertise a different UUID while loading the transcript.
An unconfirmed restart retains a launch receipt; the next `factory start`
checks that same process instead of creating a replacement.

Do not run `!factory restart` inside the orchestrator being replaced: an
interactive child process cannot safely replace its own parent TUI. If the
orchestrator is still open in another terminal, exit it there first. A pending
`factory rotate` also must be cancelled or activated before a same-conversation
restart.

For a routine context-window rollover, prefer the guarded handoff command:

```text
!factory rotate
```

It creates a deterministic handoff in private project runtime and marks the
currently selected Claude or Codex orchestrator for replacement. Exit the
current TUI, then run the exact start command printed by `rotate`. The next
normal start creates a fresh conversation, supplies the handoff during
bootstrap, and clears the pending marker. It never changes task state, stops
the scheduler, removes a worker/worktree, or deletes the old resumable
conversation. `factory rotate status` inspects a pending handoff and `factory
rotate cancel` cancels it.

### Apply the quieter Codex skill-loading instructions

Codex Factory loads its skill and canonical protocol once when they are needed,
then reuses the instructions already in context. It reloads instructions when an
update is known or needed context is missing, reading only relevant sections
when possible. Routine skill-loading announcements are omitted. Required session
reconciliation and fresh state reads still run for each applicable command.
The Codex terminal can still display tool calls for necessary file reads.

An existing Codex orchestrator retains the developer instructions saved when its
thread was created. A same-conversation `factory restart` or a shared-server
restart does not replace those instructions. To apply this change once to an
older conversation, exit its TUI to PowerShell in the target repository and run:

```powershell
factory rotate
factory start -Agent codex
```

This creates a fresh orchestrator conversation with a durable handoff. Tasks,
workers, worktrees, and the previous conversation are retained. Do not restart
the scheduler or shared Codex server for this instruction update. Conversations
created after the update already use the new instructions.

## 3. Where commands belong

Run `/factory ...` commands inside Claude. Inside Codex, use `factory ...` or a
clear command such as `review <task-id>`. `$factory` is only an internal skill
identifier and is not part of the operator interface.

Deterministic operations also have a native fast path:

```text
!factory help
!factory status [state|all]
!factory inspect <task-id>
!factory chat <task-id>
!factory new [--auto] [text]
!factory new [--auto] <file> [title]
!factory add --file <task.json>
!factory go <task-id> [--direct]
!factory hold <task-id>
!factory reject <task-id> [-Yes|-Keep] [reason]
!factory cleanup <task-id>
!factory concurrency [number]
!factory rotate [status|cancel]
!factory doctor
!factory completion [status|enable]
```

Outside Claude, `factory start`, `factory restart`, `factory paths`, `factory runtime`, `factory config`, and
`factory scheduler` replace the old root-script commands. The `.ps1` files
remain internal implementations and compatibility entry points.

The `!` is direct shell mode in both TUIs. The extensionless `factory` launcher in the
plugin root translates the Bash/WSL path when necessary and delegates to the
same `factory.ps1` implementation. The plugin root must be on `PATH`, as in the
installation instructions. In an ordinary PowerShell terminal, omit `!` and
run `factory status`, for example. PowerShell provides `Tab` completion for
command names, status filters, and saved task IDs. The script supplies
completion metadata without profile setup.

If `Tab` replaces one candidate at a time instead of opening a readable menu,
the current PSReadLine binding is `TabCompleteNext`. Run:

```powershell
factory completion status
factory completion enable
```

The second command selects `MenuComplete` for the current terminal only. To
make it persistent, add the line reported by the command to `$PROFILE`
yourself; Factory never edits a PowerShell profile automatically.

Local task creation, normalized file intake, `go`, `hold`, confirmed `reject`,
safe `cleanup`, and concurrency changes are native because their execution is
deterministic. Asana-backed `start` still uses `/factory ...`, but AI only reads
and normalizes the source task; native code validates its identity,
deduplicates, adds it to state, and wakes the scheduler. Commands that require
code judgment (`sync` and `review`) also use `/factory ...`. A plain native
`factory reject <id>` is a preview when artifacts
exist. Repeat with `-Yes` or `--yes` to remove the task and its artifacts, or
use `-Keep` or `--keep` to retain artifacts in rejected state.

`factory new` is fully local and requires no Asana connection. Asana is needed
only for importing an Asana URL; connect that adapter later if a project needs
it.

In Claude, pressing `←` opens **Agent View**. Agent View is a background-session
dispatcher, not the orchestrator prompt.

- `←` moves from the current conversation to Agent View.
- `Enter` on a selected row opens that session.
- `Esc` returns to the original conversation.
- Typing a new prompt directly in Agent View creates a new background agent.

With normal Factory startup, the orchestrator is already hosted in the
background: `←` only detaches the terminal, and monitors remain running.
An older foreground-launched orchestrator may instead show
`Background this session?` and warn that its monitor would stop. Apply the new
launch path later, when the orchestrator has finished its current operation:
exit its TUI to PowerShell and run `factory restart`. Do not run `factory stop`
for this change; scheduler, task workers, worktrees, and preview stay intact.
No monitor-tool restriction or global Claude setting is required.

If `/factory status` is entered directly in Agent View, Claude may dispatch a
new agent for it. Return to the orchestrator and run the command there.

Codex does not mirror Claude's left-arrow Agent View. Run `factory agents` in a
second PowerShell window to open Codex's dashboard on the Factory shared
app-server. `factory start -Agent codex` resumes the exact stored orchestrator
thread through that server, while `factory chat <task-id>` remains the
authoritative capture-aware command for a specific worker thread.

Inspect or control the shared server explicitly:

```powershell
factory codex-server status
factory codex-server start
factory codex-server restart
factory codex-server stop
```

The server is shared across Factory projects that use the same runtime home.
Stopping or restarting it disconnects their attached Codex terminals, but it
does not stop the native scheduler, workers, tasks, or worktrees.

### Command help

The slash-command hint is deliberately short so it fits in the terminal:

```text
/factory help
```

This prints a one-screen overview grouped into adding work, opening tasks,
review decisions, and orchestration controls. For details about one command:

```text
/factory help sync
/factory help cleanup
```

Help is read-only and never executes the command it describes.

## 4. Reading `/factory status`

Native `factory status` performs live worker reconciliation (unless
`-NoReconcile` is supplied), scheduler checks, and test-lease checks on every
request. These share one PowerShell child process
and one resolved project context; no status snapshot or cross-request cache is
used. Claude's session list is queried only when a recorded Claude worker needs
it, including legacy sessions without an explicit runtime. Existing projects
skip initialization writes. Settled tasks whose worker is already terminal do
not reopen retained Codex transcripts or refresh unchanged session metadata,
so an unchanged status read does not rewrite the task ledger. This optimization
applies on the next command invocation without restarting the scheduler or TUI.

The default report is organized around operator actions, not internal state
counts. Every unfinished task is shown as a narrow card:

```text
╭─ Factory · ExampleApp
│  ○ idle · workers 0/3 · native scheduler sleeping (PID 12345)
├─ ◆ NEEDS YOUR ACTION · 2
│  ├─ REVIEW · 9000000000000002 — Reports page: summary + filters
│  │  ├─ State: ready for review
│  │  ├─ Commit: 1079d949
│  │  ├─ Session: 51962867 · done
│  │  ├─ Notice: branch is behind the current development branch
│  │  ├─ → Next: /factory sync 9000000000000002
│  │  └─ Open: /factory chat 9000000000000002
│  └─ HELD · 9000000000000003 — Duplicate report
│     ├─ State: held by operator
│     ├─ Reason: held by operator
│     ├─ Session: 3abc1234 · stopped
│     ├─ → Next: /factory inspect 9000000000000003
│     ├─ Open: /factory chat 9000000000000003
│     └─ Resume: /factory answer 9000000000000003 --text "Continue"
├─ ✓ COMPLETED · 3
│  └─ History: /factory status done
╰─ Factory enabled · no runnable tasks · native scheduler sleeping
```

Use filters when the default view is too broad:

```text
/factory status held
/factory status awaiting-review
/factory status done
/factory status all
```

`status done` is history: it shows task ID, full title, completion summary, the
corresponding `inspect` command, and either the canonical connector URL or the
local source identity. It does not present an old attach command as the main
action. The default view omits completed task rows.

The native scheduler normally remains alive and sleeps cheaply when every task
requires an operator decision. `factory scheduler status` shows its exact PID,
heartbeat, last tick, current activity/task, last error, last exit reason, and
the two log paths. Long reconciliation, launch, and publication work is shown as
`busy` with its start time while the heartbeat continues to refresh. `factory
start` and `factory resume` refuse duplicate ownership while that work is in
flight. If runnable work exists and the scheduler process is stopped or dead,
status adds a scheduler card to `NEEDS YOUR ACTION`; `doctor` reports the
failure and stderr path. A live scheduler after a failed tick remains visible
as retrying but does not request manual recovery; its next successful tick
clears `lastError`. The status card for a dead process includes the failure time
and exact recovery command. The JSONL stdout log contains one entry per tick plus process
start/exit records, while stderr records tick failures and unexpected process
loss. A state-mutex timeout while saving loop status or a heartbeat is logged as
a transient `loop-error`; that disposable bookkeeping write is skipped and the
same daemon backs off and retries instead of exiting fatally. No Claude cron job
is created.

Use `factory wait [timeout-seconds] [--cursor <revision>]` when a shell or
orchestrator should sleep until Factory needs a decision. It watches the
durable, revisioned attention journal rather than logs and
returns for input, a closed-session review, blockers, failures, abandoned
launches, or a dead scheduler with runnable work. `awaiting-review` remains
waiting while its worker session is still live. When the current commit already
has an approved review, status shows `GO` and `factory wait` does not wake the AI
orchestrator again; the human operator's `factory go <id>` decision remains.
Default waits acknowledge returned edges so repeated calls do not replay the
same failure. A stateless consumer can save the returned cursor and pass it on
its next call.

For a Codex runtime, the native scheduler forwards each new AI-actionable edge
exactly once to the saved app-backed orchestrator through the Factory-managed
shared app-server. The revision acknowledgement survives process restarts and
prevents wake loops. Human input and GO decisions are not forwarded as AI work.
Set private `orchestrator.autoGoApprovedReviews` to `true` only when explicit
automatic approval is desired; the default is `false`. See
[Automatic GO for low-risk work](#automatic-go-for-low-risk-work).
An approved review must classify `humanCall.required` explicitly. My Call and
legacy unclassified reviews remain human decisions regardless of this setting;
only an explicit `required=false` review may generate `auto-go`.
The orchestrator uses `factory go <id> --auto-go` for that event. A manual `go`
already covers merge of the approved SHA after checks; automatic `go` retains
any requested human merge gate.

In a waiting Claude worker, an input is a continuation decision only when the
runtime confirms `UserPromptSubmit.source = user`, or when the operator directly
invokes `/factory continue <answer>` in that worker chat. Claude Code 2.1.306 does
not populate that source field, so use the explicit command to retain the same
session. Its plugin-qualified form is `/factory:factory continue <answer>`.
Quoted commands in peer messages cannot invoke the command-expansion hook.

Reply events use version 2 and record the task attempt, message ID, input source
and authorization evidence. Unknown, SDK, peer and runtime inputs remain
informational; they never satisfy a waiting task's operator-decision boundary.
Legacy reply events have no such evidence and cannot resume work. Codex's
Factory-owned interactive resume wrapper records its own boundary; future
app-server delivery must not infer operator authority from a user-role item.

## 5. IDs shown in status output

One status row can contain three different identifiers:

```text
task 9000000000000001
commit 57bf282
claude attach 1a20569f
```

| Value              | Meaning                                           |
|--------------------|---------------------------------------------------|
| `9000000000000001` | Asana and factory task ID                         |
| `57bf282`          | abbreviated Git commit SHA produced by the worker |
| `1a20569f`         | short Claude background-session ID                |

A non-Asana normalized envelope uses a source-qualified factory ID such as
`linear:ENG-123`. The original adapter and source ID remain separately stored
on the task.

A task created with `factory new` uses a collision-safe ID such as
`local:20260816-142530-a1b2c3d4`. Status and inspect output identify it as a
local source without exposing the internal identity URI.

Its worker session uses the local task's random nonce as a stable short code.
It omits the timestamp and separate filesystem artifact hash, leaving more room
for the operator title. The nonce is not the Claude/Codex session ID:

```text
factory-local-a1b2c3d4-fix-profile-export
```

In Agent View, find the session name containing the full task ID:

```text
factory-9000000000000001-implement-reports-page
```

Agent View can also contain old and completed sessions that are no longer
active factory tasks.

## 6. Task statuses

| Status            | Meaning                                       | Operator action                     |
|-------------------|-----------------------------------------------|-------------------------------------|
| `queued`          | waiting for capacity                          | usually none                        |
| `starting`        | worktree and session are being created        | wait; retry if launch is abandoned  |
| `planning`        | worker is inspecting the task                 | wait for its plan                   |
| `awaiting-input`  | worker needs a reply                          | open its conversation               |
| `running`         | implementation or tests are in progress       | monitor or steer                    |
| `syncing`         | task was rebased and checks must be recorded  | rerun `/factory sync <id>`          |
| `awaiting-review` | a validated commit is ready                   | review, or explicit direct approval |
| `approved`        | the exact SHA was approved                    | scheduler begins integration        |
| `integrating`     | development merge and checks are running      | do not interfere                    |
| `production`      | production promotion is running               | wait for the result                 |
| `cleaning`        | published artifacts are being removed         | wait; rerun cleanup if interrupted  |
| `held`            | task and artifacts are retained but held      | decide later                        |
| `rejected`        | rejected with `--keep`; artifacts retained    | inspect or discard with `reject`    |
| `blocked`         | an external or technical blocker exists       | `/factory inspect <id>`             |
| `failed`          | the attempt failed                            | inspect, then `/factory retry <id>` |
| `done`            | integration, push, and verification completed | none                                |

A Claude session state shown in parentheses is a separate concept:

- `(blocked)` on an `awaiting-input` task is normally the intended wait for the
  operator. On a `starting`, `planning`, or `running` task it is displayed as
  `SESSION BLOCKED` with its age and captured wait reason;
- `(done)` means the background session finished its turn.

A task may enter `awaiting-review` before its worker process fully closes. It
remains under `WAITING` and still owns its coding slot until the session is
terminal; only then does review become an operator action.

## 7. Opening a specific task

Ask the orchestrator for connection details:

```text
/factory chat 9000000000000001
```

For a Claude worker, then:

1. press `←`;
2. find `factory-9000000000000001-...`;
3. select the row;
4. press `Enter`.

Alternatively, attach from a separate terminal:

```powershell
claude attach 1a20569f
```

If the session has stopped, `/factory chat` also prints the appropriate
`claude respawn <session-id>` command.

Do not start a nested interactive `claude attach` TUI from inside the
orchestrator. Use Agent View or a second terminal.

Codex workers do not appear in Claude Agent View. `/factory chat <id>` prints a
capture-aware PowerShell command. Run it in a second terminal: it opens the
exact Codex thread and, after the TUI exits, asks that same thread for its
current `FACTORY_PLAN` or `FACTORY_RESULT` and reconciles the JSONL output.
`codex resume --all --include-non-interactive` is useful for browsing, but raw
resume bypasses this post-chat Factory capture.

### Preview the worker application

For a UI change, launch the application from the saved worker worktree instead
of opening the normal development checkout:

```powershell
factory preview 9000000000000001
```

From the orchestrator, use the deterministic shell form:

```text
!factory preview 9000000000000001
```

Factory starts the configured Laravel and Vite commands on free loopback-only
ports, waits until both accept connections, opens the browser, and prints the
URL, worktree, PIDs, ports, and private log directory. `factory preview` shows
the current preview. `factory preview stop` stops both process trees and cleans
the matching `public/hot` file plus dependency junctions created for preview.

There is one active preview per project. Starting a different task stops the
previous preview automatically; repeating the current task reuses its live
processes. Use `factory preview <id> --no-open` to start it without opening a
browser. Closing the browser tab alone does not stop the servers.

The default preview uses the worktree's copied project environment and shared
development data. It is not connected to the isolated worker test database.
Factory stops the applicable preview before approval, confirmed rejection,
task cleanup, project purge, or `factory stop`. Tasks without an existing
worktree and tasks already approved, integrating, in production, or done are
not previewable through this command.

## 8. Interactive task flow

### Create a task from a specification file

Put the file first and an optional short task title second:

```powershell
factory new "C:\Tasks\TASK-REPORTS-UI-011.md"
factory new "C:\Tasks\TASK-REPORTS-UI-011.md" "Reports UI"
```

The first command uses `TASK-REPORTS-UI-011` as the title; the second uses
`Reports UI`. Native code takes the default title from the filename without its
extension, never from a potentially long heading inside the file. The worker
session name keeps the format `factory-local-<short-id>-<title-slug>`, with
the title portion capped at 28 characters. Use a short explicit title if the
filename is unwieldy.

The UTF-8 file contents become the task brief verbatim, including line breaks
and surrounding whitespace, with the 50,000-character intake limit.
The file is neither changed nor deleted. This is a snapshot: later edits to
the source file do not update the queued task. Relative paths resolve from the
current directory. Missing, empty or oversized files fail without adding a task.
The previous title-then-file order is rejected with a hint to put the file first.

By default the worker plans and waits for approval. Add `--auto` to start
implementation immediately; this does not skip review or integration gates.
It also does not approve [project MCP servers](PROJECT-CONFIG.md#mcp-servers-in-claude-workers):

```powershell
factory new --auto "C:\Tasks\TASK-REPORTS-UI-011.md"
```

In the orchestrator, `new "<file>" ["title"]` uses the same order. Prefix the
native command with `!factory` to avoid AI command interpretation.

### Create a task from your own text

For work that does not come from Asana or another connector, create the task
directly:

```powershell
factory new "Fix the profile export"
```

This path is entirely native: it does not call AI for intake, require a JSON
file, or ask Asana for anything. Native code assigns a `local:...` ID, writes
the complete queue entry, and wakes the scheduler. The default mode is
interactive, so the worker first proposes a plan and waits for approval.

To open a blank worker and explain the task in its conversation, run:

```powershell
factory new
```

Factory prints the exact `factory chat <local-task-id>` command. The worker is
explicitly instructed to ask what should be implemented and to wait before
editing files.

For a clear task that should begin immediately:

```powershell
factory new --auto "Remove the obsolete navigation item"
```

`--auto` requires non-empty text. It skips plan approval for implementation,
but it does not bypass the normal review and integration controls. The `local`
source adapter is reserved for this command and cannot be impersonated through
`factory add --file`.

From the orchestrator, prepend `!` to use the same native paths without an AI
command turn:

```text
!factory new "Fix the profile export"
!factory new
```

### Create a task from GitHub

Use `factory add https://github.com/example/plugin/issues/42` with an authenticated
gh client. This reads the open issue and up to 50 comments, each limited to
4,000 characters including attribution. Use a reviewed file with `factory new`
if the discussion exceeds intake limits. Check the target clone first. A
different repository requires an explicit `--force`. Repeating a link
(including a comment fragment) does not queue a second task.

A local result stops at `local-ready`. Inspect the retained worktree and
commit. With `pr-only`, Factory opens the worker PR after review, observes
checks as `pr-checks`, and reports `pr-ready` or `pr-failed`. Use `factory pr ID`
to refresh CI for the exact reviewed head. `pr-ready` can still name changed
tests whose execution is unconfirmed. If results were pending because a run was
in progress, `factory pr ID` reads them again. See
[test evidence](PROJECT-CONFIG.md#evidence-that-changed-tests-ran). For the PR
text, templates and issue links see [PR description](PROJECT-CONFIG.md#pr-description).
Both modes omit GO. Team members decide whether and how to merge. The
publication steps below describe managed PR merges and direct publication only.

### Create a task from Asana

Add a task that requires plan review:

```text
/factory start <Asana URL>
```

`add` is an explicit alias with the same behavior:

```text
/factory add <Asana URL>
/factory add --auto <Asana URL>
```

The orchestrator does not write queue state. Native preparation validates the
Asana URL and checks duplicates before the connector is called. AI reads Asana
and fills only semantic fields in a private versioned envelope. Native enqueue
then validates `resources/intake.schema.json`, repeats deduplication while
holding the state lock, atomically creates the task, and requests an
asynchronous scheduler wake. Enqueue returns the queued result without waiting
for worktree creation or worker launch.

To import a normalized envelope without AI or Asana:

```powershell
factory add --file C:\path\task.json
```

The source file is retained. A connector failure can be represented by
`sourceError`; that task is saved as `blocked` and is not launched.

The worker reads the task and relevant code without editing, emits a
`FACTORY_PLAN`, moves to `awaiting-input`, and waits in its own conversation.

Open the worker conversation and approve or revise its plan. For example:

```text
The plan is approved. Begin implementation.
```

After the worker finishes, return to the orchestrator and reconcile:

```text
/factory status
```

### Autopilot pickup from the intake board

A factory with `autopilot.enabled` picks up new intake-board tickets for its
own products by itself, within one poll interval, with no `factory add` and no
Factory field. Routing, skip rules and the off default are configured per
factory; see
[PROJECT-CONFIG.md](PROJECT-CONFIG.md#autopilot-intake) and
[ASANA-INTEGRATION.md](../ASANA-INTEGRATION.md).

Preview what the next poll would do, also while pickup is still off. A dry
run evaluates every open ticket and writes no state, ledger, event or board
comment:

```powershell
pwsh -NoProfile -File scripts\asana-poller.ps1 -Repository C:\path\to\your-app -DryRun
```

It prints `Pickup: <gid> | <title> | <url>` for each ticket it would pick up,
`Pickup when a slot frees: <gid> | ...` for one beyond the free worker slots,
`Not picked up: <gid> | <event> <reason>` for each skipped, unrouted or
conflicting one, and `Not picked up: <gid> | before the cutoff, <why>; add it
by hand if wanted` for a ticket created before pickup was enabled, while it
was off, or before `autopilot.createdAfter`. A real pickup posts one
`PICKED UP (factory): repo <repo>, factory <id>, ...` marker that says the
factory has claimed the ticket, reads the stories back (the earliest marker
wins when two factories claim at once), queues it as an automatic task (or
with the plan stop under `pickupStartMode: "interactive"`) and writes one
`intake.picked-up` event; the scheduler log shows `Picked up:`. When two
factories race, the loser's marker stays on the ticket as a second "claimed"
marker; the earliest marker is the one that counts. Skip, unrouted and
conflict decisions appear as events, readable in the console's event list for
the factory or with `Read-FactoryEvents`. A ticket keeps its decision until
its inputs change: the product is set, the ticket leaves Hold Off On (a
section move, which Asana does not count in `modified_at`), or a factory's
routing settings change, for example when you turn off one of two factories
that both claim a product. The next poll then records the new outcome. A
ticket Factory cannot queue ends with one `intake.failed` event. Failed
pickups also show in `factory status` (`board intake` line), in `factory
doctor` (`boardIntakeFailures`) and in `factory status --json`
(`boardIntake.failedPickups`) by ticket id; one that failed after its marker
is claimed on the board with nothing queued, so add it by hand or close it.
Either way it stops counting: a closed one at the next poll, which records
`closedAt` on its ledger entry and never picks it up. A ticket already added
by hand is never picked up. A paused factory does not
poll; tickets created during the pause are picked up after you unpause it.

The task then follows the usual automatic flow: review, GO and publication.
Automatic GO still needs `orchestrator.autoGoApprovedReviews` and a
`humanCall.required = false` review; a MY CALL review waits for you.
Turning `autopilot.enabled` off stops new pickups and leaves queued tasks
alone. Turning it on again picks up only tickets created from then on.

A factory with `asana.enabled` and pickup off has no board intake:
`factory status` shows a `board intake` line and `factory doctor` a
`boardIntake` warning. Factory = Ready starts nothing; enable autopilot or add
tickets by hand. Any ticket author can start an unattended run through
pickup; see the trust levers in
[PROJECT-CONFIG.md](PROJECT-CONFIG.md#autopilot-intake).

## 9. Automatic task flow

For a small, unambiguous task that should not wait for plan approval:

```text
/factory start --auto <Asana URL>
```

The worker begins implementation immediately. Human review and explicit
approval are still required before integration.

## 10. Review and approval

When the development base contains `maintenance/public_snapshot.py`, Factory
checks the exact completed worker commit before moving to `awaiting-review`.
Sync finalization and recording an approved review repeat the check. The
checker reads the public file list, deny-list and file contents from that
commit. A denial fails validation. Factory lists the affected paths, lines
and policy rule numbers without quoting the matched text. Long reports
keep the first findings. The standalone `--check-only` command stops at
the first finding and checks only paths and text.

The native task check also runs the mirror's Gitleaks scan on the public
export. It uses an absolute `GITLEAKS_BIN` path, an executable on `PATH`,
or the Windows user's WinGet installation. A finding blocks the candidate.
Factory reports the rule and location when available and omits matched text.
A broken scanner blocks validation until it can run. When no scanner is
installed, `factory inspect` shows the skipped scan for each checked stage.
These native results are separate from the worker's own tests. The public
mirror workflow always requires Gitleaks.

Factory runs the checker from the Git base. In a development checkout,
Factory uses the exact Python version in its own `maintenance/.python-version`.
It checks `python` on Windows and `python3` elsewhere, then tries the Windows
`py` launcher or a versioned `python3.x` executable. Public packages without
the version file use Python 3.11 or newer on PATH. A changed or removed checker,
missing Python, a Git error or a ten-minute timeout blocks validation and
leaves the worker result pending for reconciliation. Restore the checker
from the base and submit any checker change through a Factory incident or
manual review outside task publication. Repositories without the checker
do not require Python.

Run a code review first:

```text
/factory review 9000000000000001
```

The orchestrator checks the requirements, plan, transcript, exact diff,
reported tests, and current commit SHA. It then records a formal private review
containing the verdict, residual risks, trusted checks, current configured
branch tips, and a hash of that immutable plan. An approved review also records
whether the operator must decide (`humanCall.required`) and why. The `MY CALL`
list has one source, `resources/my-call-policy.json`, used by the reviewer
prompt, validation and tests:

- access: sign-in and SSO, roles and permissions, access removal at offboarding
- secrets, credentials and security-sensitive configuration
- money and sensitive data: billing, personnel data, which fields an API or page exposes
- irreversible data changes: migrations that change or delete data, account deletion
- changes to the Factory plugin itself
- anything the reviewer is unsure about (uncertain = high-risk)

Changes to UI, resource selection, persistence, import or export have extra
review rules. See [Reviewing UI behavior](BEHAVIOR-REVIEW.md) for the rules and
a synthetic example for evaluating a reviewer model.

The `factory-plugin` category covers Factory tasks. Incident repair
`autoInstall` follows its own incident policy and stays outside this rule.

A new `MY CALL` approval must carry `reason`, `categories`, `plan`, `risks`
and `rollback`; `resources/review.schema.json` and the validator reject it
otherwise. A low-risk approval leaves all of them empty. For the Factory plugin
repository a low-risk classification is refused. `factory status` and
`factory inspect` show the reason, plan, risks and rollback. Older records with
only a reason still display. `auto-go` never fires for My Call or a legacy
review without an explicit classification. A legacy low-risk
`{"required": false, "reason": ""}` without `categories` is still accepted,
but `record-review` prints a notice (also returned as `notice`) and the task
waits for an operator GO. If git cannot read the review base while Factory
checks whether the project is the plugin itself, it treats the project as the
plugin: no auto-GO, and status keeps working.

#### Automatic GO for low-risk work

`orchestrator.autoGoApprovedReviews` is `false` by default. Set it to the JSON
value `true` in the private config of the owning project to let the
orchestrator run `factory go <id> --auto-go` for an approved review with
`humanCall.required=false`. Other projects on the same machine are unaffected.
This change does not enable it for any live factory; that is an operator
decision.

By default, after an auto-GO task reaches production (`done`, development published and,
when configured, production published), Factory raises one `production-report`
edge for the orchestrator. `factory source reports` lists the structured report:
task, ticket, what changed, commit, PR, merge commits, verification counts and
a stable `marker`. Text is built from native state; local paths, secret-like
values and internal hosts or URLs (localhost, private addresses, local-only
domains, staging hosts) are redacted. Cleanup clears the live approval when it
marks the task done and keeps its source and commit in `completedApproval`,
which the report reads. The orchestrator posts the `text` to the exact ticket only
if the marker is absent, then records the observed comment:

```powershell
factory source report 9000000000000001 --file receipt.json
```

The receipt holds `fingerprint`, ticket `url` and `observedText`. A repeated
confirmation reports `alreadyConfirmed`; the edge never returns for the same
fingerprint. ROCK-owned tickets receive the same report as `productionReport`
in their ROCK done event, and legacy Asana-mode tasks keep their own comment.

Run `factory source asana-reports` in the project to see whether Asana
production comments are enabled. The default is on. The operator can run
`factory source asana-reports off` to set `asana.postProductionReports` to
JSON `false` and retire pending reports immediately. Each task records the
fingerprint, marker, operator decision and `declinedAt` in `productionReport`.
A declined report has no `reportedAt`. Existing posted receipts are preserved.

While off, no Asana production comment appears in `factory source reports`
or AI actions. ROCK done events omit the optional report. Source completion,
GitHub reports, review rules and `factory status done` are unchanged. Run
`factory source asana-reports on` to resume for future releases without
backfilling the disabled period. A running scheduler reads changes each tick.
After installing this feature, restart a scheduler that still runs older code.

If the result is acceptable:

```text
/factory go 9000000000000001
```

`go` approves only the exact clean worker SHA and matching formal plan hash. It
is also available directly as `factory go <id>` or `!factory go <id>`; those
forms do not invoke AI. The native scheduler always prepares and checks the
development candidate in its isolated integrator worktree. When
`productionBranch` is non-empty, it also prepares the production candidate in
the release worktree and runs both recorded check sets concurrently in separate
processes and isolated test databases under one publication-priority test-lane
lease. It then re-fetches the reviewed bases and pushes the exact tested
configured candidates sequentially, without force. When `productionBranch` is
empty, it checks and pushes development only: no production fetch, candidate,
check, audit, or push occurs. After verifying every configured remote it
performs guarded cleanup.

For repositories with a public mirror, every new development and release
merge is checked before either direct push. Managed PRs check the GitHub
test merge for the exact base and head and wait if its parents are stale.
A development PR denial returns the findings to the worker for rework
when a session is retained. A promotion denial blocks the task for inspection.

For direct plans the original approval survives up to three clean advances
per GO, including movement while checks run or a stale-ref push rejection.
The scheduler checks development and production separately. Each observed
tip must descend from the approved and previously observed tips. Factory
checks every intervening commit, including reverted edits and both sides of
renames, against the task's recorded and Git paths. It builds clean merges
and reruns the full approved integration and release checks under the same
lease. A late production advance reuses the already published development
commit and reruns both check sets without pushing development twice.

The original review, plan hash, worker SHA and operator or auto-go decision
remain unchanged. `factory inspect <task-id>` shows the branch, approved and
actual bases, intervening commits, overlap and approval decision stored in
`integration.baseAdvances`. A rewrite, overlap, conflict, exhausted limit
or failed check before push returns the task to `awaiting-review`. Inspect
the reason, sync the worker if needed and review again. A failure after
development publication blocks promotion for inspection. The Factory source
checkout still waits for unpublished local changes and fast-forwards only
after verified publication.

Development-only configuration:

```json
{
  "remote": "origin",
  "developmentBranch": "develop",
  "productionBranch": "",
  "autoPushDevelopment": true
}
```

`autoPromoteToProduction`, `productionMode`, and `releaseTestCommands` are
ignored while the production branch is empty.

PR publication is enabled per project with `publication.mode: "pr"` in private
config. Factory reads the PR's GitHub checks, requiring at least one successful
`pull_request` check and no pending, failed, or cancelled checks. An empty check
set never authorizes a merge; previously approved plans with named checks retain
their pinned gate. New tasks pin the mode at enqueue; existing tasks retain direct
publication. The approved review opens the existing worker branch PR
automatically. After `go`, the scheduler waits for PR checks and the
GitHub merge gate, merges into development, verifies the remote SHA, then
opens and verifies a promotion PR when production is configured. A failed
development check queues worker rework on the same PR. PR mode uses CI in place
of local integration and release checks. `factory pr <id>` only recovers an
interrupted opening.

A worker PR push can take up to 300 seconds. Other Git reads and GitHub requests keep
their 30-second limit. After a push timeout Factory stops the Git process and
reads the worker branch at the push URL:

| Branch at the push URL | Result |
| --- | --- |
| At the reviewed commit | Factory continues with the PR checks and does not push again. |
| Unchanged, missing or unreadable | The PR claim keeps the error and a retry time. |
| At another commit | Factory does not overwrite it. Inspect the branch before you retry. |

The scheduler waits 5 minutes before it repeats a push that timed out, then 10,
20, 40 and at most 60 minutes. Until then each tick only reads the branch, and
opens the PR if the branch is at the reviewed commit. `factory inspect <id>`
shows the retry time. `factory pr <id>` retries at once. A push that finishes or
a new reviewed commit resets the delay.

If the fetch and push URLs differ, Factory reads the branch at the push URL
before and after the push. The fetch URL is an extra guard. Factory does not push
if the branch there differs and is not at the reviewed commit.

A push that a hook rejects is a failure. `factory inspect <id>` shows the start
of the hook output. If the push leaves a child process that holds the output
open, Factory stops it and marks the output as incomplete.
`factory scheduler status` shows `opening-pr` and the task while the scheduler
opens a PR, also right after an automatic review.

For `master`, the promotion merge records its exact SHA and waits for the
GitHub commit status contexts and push workflow IDs observed on the previous
`master` SHA. This includes statuses published by deployment services and GitHub Actions push
runs without a list in Factory config. Missing results after 10 minutes,
pending results after 60 minutes, or failures leave the task blocked with its
worktree intact; already merged code must be repaired through a new PR. Only
successful verification permits cleanup and `done`. Other target branches
retain publication-only completion.
The scheduler polls every approved PR in a pass and merges at most one ready
PR. A PR awaiting CI or post-merge `master` checks does not reserve the merge
slot. CI can therefore run on several open PRs at once; each merge remains
guarded by the exact reviewed development and production base SHAs. A task
whose base moved is held for sync and a new review.

Both generated merge commits are recognizable in normal Git history. The
subject is `Merge task <task-id> into <develop|production branch>`, never an
internal integrator/release ref. The body records the title, the originally
supplied connector URL or local source identity, the short approved task SHA,
and whether production promotes development or only the task commit. The
message travels through a temporary UTF-8 without BOM file rather than native
argv, preserving non-ASCII titles and punctuation across the native boundary.
Local `factory://` identity URIs are excluded from commit messages.

The scheduler invokes the publication pipeline as a fresh child process for
each approved task. Plugin updates to that pipeline are therefore hot-loaded by
an already-running factory; the scheduler and its active task queue do not need
to be restarted. After updating `factory-scheduler.ps1` itself, run
`factory scheduler restart` in a separate PowerShell terminal for the same
repository. The orchestrator can stay open.

Every integration and release check row preserves the exact command, exit code,
status, timestamps, and `outputPath`. State retains only an ANSI-free diagnostic
tail of at most 8,192 characters; the complete ANSI-free output is stored below
the task's private `events` directory at `outputPath`. Inspect the artifact when
the bounded tail is insufficient instead of expanding `state.json`.

For a small change whose worker output is sufficient for the operator to make
the decision, skip the separate AI review explicitly:

```powershell
factory go 9000000000000001 --direct
```

Inside the orchestrator, run the native form:

```text
!factory go 9000000000000001 --direct
```

`--direct` skips only independent AI code judgment. Native validation still
requires the exact validated worker SHA, an idle clean worktree, at least one
passed worker check and no failed worker checks, a linear task commit series based on
the current configured development tip, and non-empty trusted integration and
release commands from private config or previously resolved review state. It
records `operator-direct` in the review and approval audit, hashes the same
immutable publication plan, and runs the unchanged isolated integration and
release checks before pushing.

Direct approval cannot override a `changes-required` or `blocked` review for
the same commit. It also never copies a shell command from task text or a
worker-reported test merely to make approval succeed. Configure trusted checks
or use the normal review path instead.

The status tree shows `go --direct` only when a read-only preflight finds the
task result, automatic development push, automatic production promotion, and
trusted commands ready. Invoking the command repeats that preflight before it
writes review state and reports concise blockers plus `factory config edit`.
The deeper review and integration checks still run afterward; the preflight
does not replace or weaken them.

Publication is asynchronous. Native `go` prints `factory inspect <task-id>` so
the operator has an explicit monitoring command. If a publication stage fails,
the task retains the failed stage, checks, and error for diagnosis, but the
associated immutable plan is stale. Status requires a fresh review, and
ordinary `go`, `go --direct`, and the integrator all refuse to reuse that plan.
A successfully recorded replacement review clears the active stage markers and
permits a new approval.

Other decisions:

```text
/factory hold 9000000000000001
/factory reject 9000000000000001 "Duplicate; already implemented"
/factory reject 9000000000000001 --yes
/factory reject 9000000000000001 --keep
/factory rework 9000000000000001 "Keep the old endpoint compatible"
/factory release 9000000000000001
```

`rework` stops and removes the previous worker session, preserves the branch,
worktree, validated commit, and result, clears review and approval, and queues
a new attempt. The launcher embeds the findings and retained commit in the new
prompt and clears the pending instructions only after the replacement session
is durably recorded. If the launch fails first, `factory retry <task-id>` may
requeue this exact clean worktree/commit/result/instruction combination for
redelivery. This exception is deliberately narrow: other failed tasks with a
validated commit or result cannot use generic retry. No operator paste into an
old conversation is required.

Use `release` only when the runtime no longer lists the stored session. It
refuses live sessions and publication/sync states, clears the stale identity,
and restores `awaiting-review` for matching validated artifacts, `queued` for
pending rework, `awaiting-input` for a saved plan, or `held` otherwise.

`reject` is a final discard by default. Before changing anything, the
orchestrator lists the background session, worktree, local worker branch,
commit, and private prompt/event/session metadata that will be removed. Confirm
the preview to stop the task's live processes, remove every Agent View row from
current and previous attempts, remove all other artifacts (including dirty or
unpublished work), delete the task from private state, and make it disappear
from `/factory status`.

Use `--yes` when the preview is unnecessary and the loss is already understood.
Use `--keep` only when the rejected task must remain inspectable: it marks the
task `rejected` and records the reason without deleting anything. The factory
uses `--yes`, not an ambiguous `--force`, for confirmation bypass.

### Synchronizing before review

If a direct review is already approved, check `factory inspect <task-id>`
before syncing. A clean branch advance can use the existing plan. Rebasing
changes the worker SHA and requires a new review.

Refresh the same worker worktree against the latest configured development
branch:

```text
/factory sync 9000000000000001
```

The command fetches `remote/developmentBranch`, rebases the task commit series
onto it, reruns appropriate focused tests and lint/static-analysis checks, and
records the new commit SHA before returning the task to `awaiting-review`.
There is no separate preview worktree: `factory preview <task-id>` runs the
application directly from the existing worker path returned by
`/factory inspect <task-id>`.

Synchronization requires a clean, idle task in `awaiting-review` or `held`.
The task SHA changes, so prior review and approval are cleared. Rebase conflicts
are aborted and reported without modifying the original branch. To resolve one
manually, produce a clean linear series on the recorded worker branch
whose first parent is the current configured development tip, then run the same
`/factory sync <task-id>` again. Finalization verifies the branch, ancestry,
clean tree, and the task series before adopting the new SHA. If
validation is interrupted after a successful rebase, the task remains
`syncing`, cannot be approved, and the same command resumes its checks.
If the worker PATH contains Factory's Git shim, read-only validation still runs
through that shim, but the sanctioned rebase resolves the verified real Git
executable only after task, worktree, and lease validation. A worker-issued
`git rebase` remains blocked.
The preparation marker includes the exact fetched development SHA. If that tip
moves before validation completes, another `sync` re-rebases and updates the
marker instead of returning `alreadyPrepared` for stale work.

Fetch, Git inspection/rebase, dependency alignment, and test-result validation
run outside the global state mutex. Sync uses a separate per-task operation
mutex, then reacquires the global mutex only to verify that the task has not
changed and atomically save the result. Other task and status commands therefore
remain responsive during a long synchronization.

Every operation that creates, resets, merges into, or rebases a factory
worktree aligns dependencies in that worktree before checks or worker launch.
Composer runs `composer install --no-interaction --no-progress`, including dev
dependencies; npm runs `npm ci`. CI-only projects run neither package scripts nor
Composer plugins by default. Matching locks skip installation. See
[packages for Git hooks](PROJECT-CONFIG.md#packages-for-git-hooks-in-worker-worktrees)
for custom vendor directories, links and CI-only projects. Never run a
manual batch install across worker worktrees: the native dependency helper
refuses a task with a live session, while the task-owned sync operation is the
only sanctioned live-session path.

The source branch is configured per repository:

```json
{"remote": "origin", "developmentBranch": "develop"}
```

### Cleaning up one task

After a task commit is safely present in both configured remote branches,
remove its worker artifacts from the orchestrator:

```text
/factory cleanup 9000000000000004
```

Cleanup reconciles the task, refuses active sessions and dirty worktrees,
refreshes the remote development and production branches, verifies that the
recorded commit is reachable from both, removes the worker worktree and local
worker branch, preserves the factory result metadata, marks the task `done`,
and removes every background session for the task from Claude Agent View.

Cleanup first claims the task as `cleaning` while holding the shared state lock
for one short state write. Session shutdown, preview shutdown, database drop,
remote verification, worktree removal, branch deletion, and pruning then run
without that lock. A second short lock records either `done` or a `blocked`
cleanup audit with the partial artifact result. This keeps the scheduler and
other task state transitions responsive during slow Windows directory removal.

After all Git safety checks pass, cleanup stops and verifies every live task
process before touching the worktree. This includes a terminal-looking row that
still has a PID and can hold the directory on Windows. A stop failure aborts
before artifact removal. Agent View `rm` is best effort: if one row cannot be
removed, cleanup continues, remains `done`, and returns an
`agentSessionWarning` naming the ID; remove that row manually with
`claude rm <id>`.

`claude rm` removes the Agent View index row, not the JSONL transcript. This was
verified with Claude Code 2.1.228: the transcript under `~/.claude/projects`
remained byte-present after stop and rm, so `/factory transcript` history is
preserved.

The command enables Git long-path handling and removes verified clean residue
that Windows may leave behind. It never removes an unpublished recorded
commit. This is deliberately different from `reject`: cleanup is for published
work, preserves a `done` history record, and will not discard unique changes.
Reject is for abandoned work, removes the task record, and requires an explicit
preview confirmation unless `--yes` is supplied.

Native publication treats cleanup as a separate stage. Once both remote
branches are verified, a cleanup failure cannot rewrite either publication
audit as failed. The task remains `cleaning` with `cleanup: failed`; rerun
`/factory cleanup <task-id>` to remove only the retained artifacts. If the
cleanup process is killed after artifact work but before its final state write,
status shows `CLEANUP INTERRUPTED`; the same command adopts the dead attempt and
finishes idempotently without publishing again.

## 11. Pause, stop, and recovery

Prevent new launches and integration while retaining all artifacts:

```powershell
factory pause
```

Resume orchestration:

```powershell
factory resume
```

Resume starts the scheduler if needed and writes an asynchronous wake request;
it does not run worker launch, Git, or publication inline in the command.

Stop only the scheduler process while retaining the factory's current
active/paused permission and all sessions, branches, commits, and worktrees:

```powershell
factory stop
```

The verbs are two independent pairs. Scheduler `stop`/`start` control process
liveness and never change `paused`; factory `pause`/`resume` control whether
queued workers or approved publication may run. Therefore normal `stop` then
`start` resumes the same permission state. If an operator explicitly paused the
factory, `start` preserves that pause and returns a warning naming `factory
resume`. A running scheduler plus a paused factory and runnable work is rendered
as `NEEDS YOUR ACTION`, not healthy idle.

After restarting the computer or Claude Code, run:

```text
factory start
factory status
```

If a background session stops without a valid `FACTORY_RESULT`, reconciliation
sets `held` with a machine `holdReason`. Continue the retained worktree with:

```text
/factory retry <task-id>
```

A manual hold has a different reason and is not accepted by `retry`. Retry also
accepts `starting` or `planning` when no session was ever recorded. An abandoned
launch becomes `failed` after private config `workerLaunchTimeoutSeconds` (300
seconds by default), records its start/failure timestamps, and does not consume
capacity. A failed launch may be retried even if worktree creation never
completed; other retry paths still require their retained worktree. Every retry
refuses a task that already has a validated commit/result.

A Claude session that started but recorded no first turn within the same timeout
appears as `SESSION BLOCKED` with a `prompt-stall` item. The report does not
change the task state. Attach with the command in the message: a startup dialog,
such as MCP approval, can only be answered there. The usual timeouts still apply:
a session that Claude reports as blocked moves the task to `blocked` after
`blockedSessionTimeoutMinutes`, and a session without activity for `stallHours`
is stopped and its task fails. Both errors keep the explanation. See
[MCP servers in Claude workers](PROJECT-CONFIG.md#mcp-servers-in-claude-workers).

Before stopping a Claude worker that appears stuck in `working`, inspect
`runtime/projects/<project>/events/<task-artifact-name>/latest.json` in the
private runtime. It stores the complete `lastAssistantMessage`, parsed payload,
and the `result`, `plan`, `message`, or `invalid-marker` classification.
Malformed marker errors include an escaped 200-character preview of what
followed the marker. Whitespace and an optional JSON fence are accepted. A bad
envelope leaves the task `awaiting-input` for report correction, not code
reimplementation: open `factory chat <id>` and ask for a valid report. Its
worktree and commits remain intact; no review or GO is permitted until the
normal result validation succeeds.
`claude stop <background-id>` bypasses the Stop hook, so stopping first can
prevent an already printed result from being captured.

For completed results, the commit is authoritative for `changedFiles`.
Reconciliation derives and stores the list from that validated commit. A
worker-reported list is optional diagnostics; missing and extra reported paths
are recorded in the result event but do not fail the task. HEAD/commit equality,
the expected branch, and a clean worktree remain blocking integrity checks.

To make decisions durable before relaunching a worker:

```text
/factory answer <task-id> --text "decision text"
/factory answer <task-id> --file D:\path\decisions.md
```

This writes the ignored `FACTORY-DECISIONS.md` inside the retained worktree,
stops and removes superseded task rows from Agent View, and queues one new
attempt. Their JSONL transcripts remain on disk. Repeating the same answer
refreshes the file without duplicating the pointer or attempt.
## 12. Diagnostics

```text
/factory status
/factory inspect <task-id>
/factory transcript <task-id>
/factory doctor
factory scheduler status
factory wait [timeout-seconds] [--cursor <revision>]
factory runtime [status|migrate]
```

- `status` reconciles sessions and summarizes the queue.
- `inspect` shows all normalized data for one task.
- `transcript` summarizes the worker conversation.
- `doctor` checks the selected worker CLI, PowerShell runtime and required
  cmdlets, parsed worker definition, agent-resolution cache, publication
  readiness, runtime files, locks, worktrees, scheduler, and the exclusive
  full-suite lease. Publication
  settings that intentionally disable direct release are a warning, not a
  required factory-health failure. It also reports runtime-blocked worker
  sessions and their captured wait reason. Reconciliation moves one to task
  state `blocked` after the private `blockedSessionTimeoutMinutes` threshold
  (30 minutes by default), releasing its coding slot. For PR delivery it also
  reports the [pre-push hook](PROJECT-CONFIG.md#pre-push-hook-check).
- `factory scheduler status` validates the recorded PID/start time and named
  ownership, reports busy activity and its live heartbeat, and prints the tick
  and error log paths without calling AI.
- `factory wait` blocks without AI or log tailing until an operator action is
  ready; a timeout is optional and zero/omitted means wait indefinitely. It
  excludes a reviewed task whose only remaining action is human `go`.
- `factory runtime` shows active/legacy paths, placement risk, stored size, and
  mutex diagnostics. `runtime migrate` requires the orchestrator and scheduler
  to be stopped, performs a verified copy-only migration to LocalAppData, and
  retains the source tree.

A worker session reports `agentResolution: plugin` when Claude resolved the
session-only plugin agent directly. `inline-fallback` means the launcher safely
stopped a default-template session and supplied the same `agents/worker.md`
prompt inline. `system-prompt` means both agent-resolution forms were rejected,
their stray sessions were stopped, and the launcher appended a private,
byte-identical copy of the stripped worker body to Claude's default system
prompt without `--agent`. That last path keeps model and effort CLI flags but
does not apply the agent frontmatter name, description, `maxTurns`, or tools
restriction. The active path, per-path outcomes, prompt hash, and accepted
deviations are audited. The choice is cached only for the current Claude Code
version; an older `inline-fallback` cache migrates to `system-prompt`, while a
new CLI version probes the plugin path again.

`/factory doctor` treats the resolution check as required. A cache proving that
plugin, inline, and system-prompt paths all failed makes the factory unhealthy.

If the launcher reports that a factory is already running, inspect Agent View
and other terminals first. Only one lead factory process may run for a
repository.

## 13. Candidate-specific WordPress test setup

For WordPress repositories, an isolated Git worktree does not prove that a
PHPUnit bootstrap loaded the plugin from that worktree. Configure the optional
private `isolatedTestSetup` hook to provision a WordPress root and config for
each integrator/release candidate. The hook receives `{repository}`,
`{worktree}`, `{scope}`, `{taskId}`, `{commit}`, and `{resultPath}` placeholders.

Its version-1 JSON result must report the exact candidate worktree/commit,
`wordpressRoot`, a `wordpressConfigPath` inside that root, `loadedCodePath`
inside the candidate worktree, and restricted `environment` variables used by
the actual checks. Factory rejects missing paths, a shared repository root,
code loaded outside the candidate, unsafe environment names, and an enabled
hook that produces no binding environment. The disabled default changes no
existing repository; `factory doctor` validates the configured contract.

## 14. Test database isolation

Separate worktrees still share any database named by their copied `.env` or
test-runner configuration. For a PostgreSQL project, enable isolation in the
private runtime config:

```json
{
  "testDatabaseIsolation": {
    "enabled": true,
    "provider": "postgresql",
    "databasePrefix": "project_test"
  }
}
```

The connection defaults to the ignored `.env` and its standard `DB_HOST`,
`DB_PORT`, `DB_USERNAME`, and `DB_PASSWORD` keys. The role must have `CREATEDB`.
Do not put credentials in factory config.

Worker `TASK_ID` is assigned `<prefix>_worker_<task_id>` in the ledger. Direct
child processes receive it through the configured database variable, but Claude's
shared daemon need not inherit the launch client's environment. Workers must
explicitly pin the assigned database in each test command. A retry or answer
reuses it; a hold preserves it.
`cleanup` and confirmed `reject` stop every matching task process and then drop
the exact derived database before touching the worktree. If the database cannot
be dropped, Git artifacts and task state remain available for a safe retry.

Integration and release checks are executed by the native pipeline through the
bundled wrapper. Their databases are `<prefix>_integrator` and
`<prefix>_release`, so they cannot collide with running workers. PostgreSQL 13+
is required for `DROP DATABASE ... WITH (FORCE)`.

If isolation is disabled, the wrapper runs commands normally. Full suites are
still protected by the factory's one-wide test lane, but targeted tests may run
in parallel during coding, so database isolation remains strongly recommended.

## 15. Coding concurrency and the serialized test lane

For the targeted-worker/full-`go` policy and independent background CI gate,
see [Publication CI](PUBLICATION-CI.md).

Show or change the current worker limit:

```text
/factory concurrency
/factory concurrency 5
```

The fresh-config default is `codingConcurrency: 8`. The old `concurrency` key is
a one-version migration alias only. Increasing the limit lets an already
running and unpaused scheduler start additional queued tasks. It never clears
an operator pause; use `/factory resume` separately. Decreasing the limit never
kills workers that are already running.

Those worker states consume coding capacity only when a non-terminal recorded
session exists. Sessionless `starting`/`planning` entries never hold a slot.
`awaiting-review` keeps its slot only until its worker session closes. Use
`/factory hold <task-id>` on a queued task to
exclude it before any session or worktree exists; `/factory release <task-id>`
returns that cheap hold to `queued` without unpausing the factory.

The test lane is fixed at one and cannot be raised with the concurrency
command. Targeted coding tests do not need it. Worker final sync briefly uses
it, then releases it before targeted verification on the synchronized commit.
Explicit/risk-justified worker full suites, review full suites, and native
publication require it. Publication phases
(`integration`/`release`) outrank queued `verify`/`review` requests; ties are
FIFO. `factory status` shows the holder, phase, age, and queue.

The lease file and reclaim audit are private runtime data. For direct
diagnostics:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\test-lease.ps1 `
  -Action status -Repository D:\Projects\ExampleApp
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\test-lease.ps1 `
  -Action reclaim -Repository D:\Projects\ExampleApp
```

Every acquisition requires an explicit `-OwnerPid`. Run acquire, the protected
sync or full test suite, and release in one long-lived PowerShell invocation and pass its
`$PID`. A shell that returns immediately after acquire cannot own a long-running
test sequence. The native publication pipeline already passes its durable PID.
The owner PID/start-time identity is recorded to avoid confusing reused PIDs.

Every normal holder heartbeats, and status reports both holder and heartbeat PIDs.
A dead owner and dead heartbeat are not enough for immediate reclaim: the
configured heartbeat TTL (30 minutes by default) must also expire. A live owner
always wins, and a live heartbeat keeps
the lane conservative. Timestamp parsing is invariant and culture-independent;
an unreadable timestamp remains fail-closed and is reported by `factory doctor`
instead of being reclaimed. `status` also removes dead waiter PIDs from both its
output and the persisted queue. A heartbeat process that dies or never advances
is a doctor warning, with failures in the private
`test-lease.heartbeat.log`. Reclaim writes the abandoned task and phase to
`test-lease.reclaims.jsonl`. Normal code releases from `finally`.

Worker launch builds a separate per-task environment, removing inherited
database settings and another task's prompt/identity before supplying the
assigned database and prompt. Codex starts through a hidden isolated launcher
without temporarily changing the scheduler's environment. Claude's shell hook
checks task ownership from Git/runtime before commands. An absent database
variable is allowed; a present foreign database/task ID or a mismatched ledger
database is refused. An inherited prompt pointer is not authoritative and is
ignored. Refusals print expected/actual values, their source, and guard/parent
PIDs, without claiming to know which process donated the daemon environment.

With database isolation enabled, visible `artisan test`, `phpunit` and `paratest`
commands must name the assigned database explicitly: `DB_DATABASE=<assigned>
php artisan test` in Bash, or `$env:DB_DATABASE = '<assigned>'; php artisan test`
in the same PowerShell command. Use the configured variable name. Each Bash
invocation needs its own inline assignment. PowerShell assignments must be
literal and precede the test in its enclosing block, not an unrelated conditional
branch. Pins after a test or in echoed/commented text are not evidence. Quoted
`powershell -Command` and `bash -c` commands are checked recursively. This narrow
check is not a general shell sandbox for scripts, aliases or dynamic commands.
File reads, Git history, Pint, npm lint and tsc do not need a database pin.
Do not clear foreign inherited values, silence the hook, or edit application
`.env`/PHPUnit configuration to bypass a refusal. The plugin does not restart
the machine-wide Claude daemon or change the application's configuration.

Guard regression tests run with `tests/worker-environment-guard.tests.ps1` and
use real hook subprocesses without touching live sessions or databases. The
separate `tests/worker-environment-live.tests.ps1` is operator-approved only:
it requires `-AllowDaemonRestart`, `-ConnectionRepository`, `-PhpExecutable`,
and `-PhpUnitPath` (a Laravel vendor PHPUnit installation with Dotenv). It
restarts the shared daemon and launches four short probes across two disposable
worktrees. Each runs a real PHPUnit database-identity assertion using
`SELECT current_database()`. Only newly created, uniquely named databases are
dropped afterwards; credentials stay in the existing connection file. The
temporary fixture and `report.json` are retained for audit. Prior background
sessions with verified transcripts are respawned; unsafe-to-resume sessions
remain stopped and are listed under `restorationDeferred`. This live test is
never included in the default test runner. For an approved follow-up after the
daemon has already been recycled, `-UseCurrentDaemon` runs the probes without
interrupting or restoring any existing sessions.

After native publication, cleanup verifies remote reachability, stops all exact
task sessions (including those still marked `working`), then rechecks the clean
HEAD before removing artifacts. A failure after publication stays in `cleaning`
with a failed cleanup audit and the exact `factory cleanup <id>` recovery
command. Do not repeat GO or republish to repair cleanup.

Configured integration, release, and worker commands run byte-for-byte as
written. An explicit `php artisan test` stays single-process. When trusted
commands are empty, Composer installation is inferred first; Laravel's suite is
inferred as `php artisan test --parallel --processes=N`, where `N` is half the
logical CPU count rounded up and clamped to 1–5. The explicit value appears in
logs and audits.

### Running Factory tests

For changes to the Factory plugin, run affected files locally and list the
results in the handoff with "full suite deferred to CI". These targeted checks
can run while another task owns the full-suite lane. Only take that lane for
a local full Factory suite when the task explicitly requires it. Normal sync,
integration and release checks retain their leases.

Run from the plugin root on Windows with PowerShell 7.6 or newer, Git and
the .NET Framework C# compiler for disposable CLI fixtures. For mirror tests,
install the Python version in `maintenance/.python-version`.

```powershell
pwsh -NoProfile -File tests/run-tests.ps1 -Only project-profile,open-task-pr
pwsh -NoProfile -File tests/run-tests.ps1 -Only google-orchestrator.tests.ps1
pwsh -NoProfile -File tests/run-tests.ps1 -Parallel 2
pwsh -NoProfile -File tests/run-tests.ps1 -Serial -KeepTemp
```

The default pool uses one fewer than the number of logical processors, with a
minimum of one and a maximum of four. Use `-Parallel 2` on a busy laptop.
Each file runs in a new `pwsh` with private temp paths, Git fixture settings
and `CLAUDE_FACTORY_HOME`. Inherited worker, orchestrator, event and token
variables and PATH entries containing Claude are removed. Tests needing Claude
use a disposable client. Slow files start first. The scheduler contention and
review lock tests run alone at the end because they check timing under load.

Use comma-separated names with `-Only`. Combine it with `-Serial` to reproduce
a sequence in the order given. Exclusive cases still run last. An unknown
name fails the command.
`-RuntimeOnly`, `-LedgerOnly`, `-NativeLedgerRace`, `-ArchiveOnly` and
`-ArchiveBaseline` remain available. The runtime scenarios formerly inline
in the runner are selectable as `-Only runtime`. The two live Claude probes
are reported as skipped because they require real accounts or machine state.

With at least two slots the runner splits `runtime` into three cases. Each
uses one slot from the same pool, a private repository and a separate log.
Use `-Only runtime-orchestration` for the scheduler, leases, intake and CLI,
`-Only runtime-worker` for previews, worker sessions, sync, review and cleanup,
or `-Only runtime-publication` for integration, rejection, fallback and Codex.
Use `-Serial -Only runtime` to replay the original sequence on one project.
Calling `tests/runtime.tests.ps1` directly also runs the single-project version.

The runner prints the result directory, one timed result per case and the
failed file names. It returns a nonzero exit code if any test fails. Each
case has a log alongside `summary.json` with its exit code, duration and
skip reason. Supply a new or empty `-ResultsDirectory` for a predictable
location. `-KeepTemp` retains test data outside that directory and records
the paths in the logs. The CI artifact contains only logs and the summary.

The **Factory tests** workflow runs on Windows on pull requests and pushes to
`main`. One job runs all runtime scenarios. Jobs `a` and `b` alternate the
remaining cases in duration-priority order. All three finish even when one
fails. Each job shows failure tails and uploads a `factory-test-results-<group>`
artifact with its logs and JSON summary. Reproduce one job locally with
`-CiGroup runtime`, `-CiGroup a` or `-CiGroup b`. For tracked pushes see
`factory ci` for every workflow on the published SHA, including the independent
public mirror.

## 16. Operations to avoid

- Do not enter `/factory ...` commands directly in Agent View.
- Do not use `-Continue` for normal factory startup.
- Do not manually delete worker worktrees or branches before review completes.
- Do not push or merge from a worker branch.
- Do not run `factory purge -Yes -Force` without reading its preview; it can
  remove uncommitted work.
- Never run `git clean -x`, `git clean -X`, or an equivalent ignored-file
  cleanup while active runtime is inside this plugin checkout. Inspect placement
  with `factory runtime` and migrate it offline first.
- Do not run `go` before reading `/factory review`.

## 17. Daily checklist

```text
1. Run factory start.
2. Run /factory status.
3. For awaiting-input: run /factory chat <id>, open the worker, and reply.
4. For awaiting-review: run /factory review <id>.
5. If acceptable: run /factory go <id>.
6. Run /factory status again later.
```

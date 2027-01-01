# AI Factory

Created, developed and maintained by **[Igor Gergel](https://github.com/kagg-design)** ([KAGG Design](https://kagg.eu)).

Copyright (c) 2026 Awesome Motive, Inc. Licensed under the [MIT License](LICENSE).

## Overview

AI Factory orchestrates Claude Code, Codex and Gemini. It turns normalized
tasks into a persistent development queue:

```text
GitHub Issues, Asana, local tasks or normalized files
  → native intake → queue → isolated Git worktrees → checks → review
  → local branch, team-owned PR, managed PR merge or direct publication
```

GitHub Issues and Asana have built-in adapters. Native intake is source-neutral,
so a normalized envelope from a manual or future adapter can enter through
`factory add --file <task.json>` without giving AI permission to edit the queue.
An operator can also create a native local task directly with `factory new`,
without Asana, AI normalization, or an intermediate JSON file.

Optional [Asana quality gates and metrics](docs/ASANA-INTEGRATION.md) add
repository routing, security checks before publication, exact-SHA merge
confirmation, redacted worktree environment copies, stall handling,
and weekly metrics from the factory event log. Native `factory add <asana-link>`
uses the environment PAT; `factory-metrics.ps1 -DryRun` previews metrics safely.

The plugin is loaded only for a dedicated factory session. It is never copied
into the target repository and does not change the repository's `.claude`
directory, `CLAUDE.md`, or `.gitignore`.

When an orchestrator discovers a defect in Factory itself, it records evidence
and acceptance checks in the Factory source checkout's `docs/tasks/TASK-*.md`.
An enabled operator-reviewed incident policy authorizes a bounded isolated Codex
candidate and native tests; otherwise the orchestrator asks for repair approval.
The existing Factory development orchestrator reviews and installs candidates.
See [repair handoff](docs/dev/FACTORY-INCIDENT-HANDOFF.md).
Claude-only installations do not need Codex for normal factory work. The repair
policy is disabled by default; when a Factory defect is found, keep its
`docs/tasks/TASK-*.md` report and ask the Claude development session in this
plugin checkout to work from that report. Automatic incident dispatch currently
requires Codex; setting `codexCommand` to `claude` is not supported.

The runtime and tests use PowerShell 7.6 or newer throughout. See
[the runtime transition](docs/dev/POWERSHELL7-RUNTIME.md) for stored-state
compatibility, maintenance snapshots and repair-queue supersession.

## Requirements

- PowerShell 7.6 or newer (`pwsh`); Windows PowerShell 5.1 is unsupported
- Git
- Claude Code 2.1.139 or newer; the current Agent View release is recommended
- an authenticated Asana connector available to Claude Code for Asana-backed
  intake (`factory add --file` does not require it)
- an authenticated GitHub CLI (`gh`) for GitHub Issues and pull requests
- a remote development branch. A production branch is optional.

Check Claude Code before starting:

```powershell
claude --version
```

On Windows, Factory requires the native Claude Code executable. It uses the
first `claude.exe` on `PATH` and ignores `claude.ps1`, `claude.cmd` and similar
shims from Node version managers, wherever they are on `PATH`. To choose another
installation for the current terminal, set the full path before you start
Factory:

```powershell
$env:CLAUDE_FACTORY_CLAUDE_COMMAND = 'C:\Tools\Claude Code\claude.exe'
```

`-ClaudeCommand <path>` does the same for one command and takes precedence. Pass
a path or a name such as `claude.exe`: a plain `claude` is the default and does
not override the variable. Factory looks for a name only in the full-path
entries of `PATH`, never in the current folder. `factory start` passes the
choice to its scheduler but does not save it, so commands that the orchestrator
runs later use the variable or `PATH`.

The selection must be an `.exe` file. If it is missing or is a script such as
`claude.cmd`, Factory stops and does not try another installation. In `factory
doctor`, `claudeExecutable` shows the selected program and its version, and
`claudeShims` warns about shims that come before it on `PATH`. A client that does
not answer `--version` within 30 seconds fails `claudeExecutable`.

## Install and configure

Clone this repository or extract the runtime ZIP. Add the directory containing
`factory.ps1` to `PATH`. The
launcher resolves its scripts relative to its own location. Do not copy an
existing user's `runtime/`, project config, or `rock-cycle.json` into a
distribution. New project configs use `config.default.json` for omitted values;
the private project file keeps only overrides. The defaults have no repository
names, Asana IDs, or production branch configured. See
[Project configuration](docs/dev/PROJECT-CONFIG.md). Start with `factory init`
for a new project. Use `factory config edit` for later changes and optional
Asana setup. Skipping initialization preserves the historical development-only
defaults, with automatic pushes off.

The optional legacy ROCK launcher uses a private, ignored
`rock-cycle.json`. Copy `rock-cycle.example.json` to that name and fill in
`operatorGid`, orchestrators, and local checkout paths before installing its
scheduled task. Before upgrading an existing checkout, back up its formerly
tracked `rock-cycle.json` and restore it as a private file after the update.
Existing files using the former `igorGid` key still load.
The command `factory`, task IDs, runtime directory name `ClaudeFactory`, and
existing session names retain their previous values for compatibility.
`metricsSeeds` and `metricsReporterNames` still load but are no longer read:
`factory-metrics.ps1` reads the event log, which records no escaped defects.
For existing Asana integrations, configure `asana.operatorGid` before
resuming comment-based approvals and answers. Without that ID, comments are
not treated as operator decisions; terminal approval remains available.

To relocate an installation that already runs factories, pause new work and
let active workers finish, then stop schedulers and close orchestrators. Back
up the old checkout and private runtime before moving the checkout. Update
`PATH`, installed skill links, scheduled tasks, incident policy
`sourceRepository`, and any saved absolute launcher paths. Run `git worktree
repair` from the new primary checkout and verify `git worktree list`. The
source repository's own Factory project key includes its absolute path, so
relocating that project's saved queue needs a separate offline migration; a
folder rename alone does not migrate it. Leave the original `runtime/` intact
until the migrated state is verified.

## Set up a new project

Run `factory init` in the target clone **before the first start**. Factory reads
committed files, shows the detected stack, branch and suggested checks, and asks
before saving private settings. It leaves existing projects unchanged. No
migration or setup is needed when upgrading an existing factory.

```powershell
factory init --dry-run
factory init
factory start
```

For a WordPress plugin with tests on GitHub, use the following setup instead.
The team keeps control of the merge. Replace the sample issue URL with yours.

```powershell
factory init --mode pr-only --ci-only
factory start
```

Setup states who reviews, what evidence leaves the project and what opens the
PR. The default is an in-session review by the orchestrator. To have a separate
model review each new task without a chat instruction, choose a runtime and an
explicit model when setup asks, or pass them as options.

```powershell
factory init --mode pr-only --ci-only --reviewer claude --reviewer-model MODEL_ID
factory doctor
```

The provider receives the requirements, plan, notes and full diff. See
[independent review](docs/dev/PROJECT-CONFIG.md#independent-review). An existing
project keeps its settings. Set the same two fields with `factory config edit`.

In a non-interactive terminal, preview the plan with `--dry-run` and add
`--yes` to save it. `--yes` alone never selects a reviewer. Use `--base BRANCH`
if the team sends PRs to a different branch from the remote default.

From another terminal in the same project, or with the `!` prefix in a
running orchestrator, import an open issue including its discussion.

```powershell
factory add https://github.com/example/plugin/issues/42
factory status
```

The worker proposes a plan first. Add `--auto` to begin immediately. It controls
planning only and does not select a reviewer. CI-only
workers can write regression tests and check the Git diff without installing
Composer, npm, a WordPress site or a test database. If your Git hooks need
packages, add `--install` to the setup. Package scripts and Composer plugins stay
off, so packages that need a `postinstall` step remain incomplete, and Husky or a
Composer plugin sets up nothing. npm packages from Git are refused. Add
`--install-scripts` to
[run that code](docs/dev/PROJECT-CONFIG.md#packages-for-git-hooks-in-worker-worktrees)
with your permissions.
An approved review opens a PR. Factory observes checks for its
reviewed commit. It never merges a `pr-only` PR, closes the issue or deletes the
worktree automatically.

| Setup option | Where Factory stops |
| --- | --- |
| `--mode local` (init default) | Reviewed local branch and worktree, no remote writes |
| `--mode pr-only` | Worker PR and GitHub checks, team merges |
| `--mode pr-merge` | Existing `pr` pipeline, GO and successful CI before merge |
| `--mode direct` | GO and configured candidate checks before push |

For projects with local tests, supply a trusted command such as
`factory init --check "composer test" --check "npm test" --install`.
Discovered commands are suggestions. See [project profiles](docs/dev/PROJECT-CONFIG.md#project-profiles)
for overrides, limits and compatibility with earlier releases.

## Start the factory

Add the plugin directory to `PATH`, then use the single `factory` entry point
from the target Git repository:

```powershell
cd D:\Projects\ExampleApp
factory start
```

The [operator guide](docs/dev/FACTORY-OPERATIONS.md) shows how to check task
status, open a worker session, review changes and approve integration.

When `-Repository` is omitted, the current directory is used and resolved to
its primary Git worktree. An explicit path remains available when launching
from elsewhere:

```powershell
factory start -Repository D:\Projects\ExampleApp
```

The launcher:

1. resolves the repository's primary Git worktree;
2. creates or migrates private per-repository config and state;
3. creates the external factory worktree root;
4. starts or reuses one hidden native scheduler process;
5. acquires a per-repository orchestrator lock;
6. changes to the target repository;
7. starts the selected orchestrator and uses the same runtime for new workers;
8. loads the factory protocol without adding files to the target repository;
9. stores a separate exact conversation UUID for Claude and Codex.

It does not add a task, create a task commit, merge, or push by itself.

Only one factory lead session can run for a repository. Different repositories
can run separate factory sessions at the same time.

`factory start` always selects the full Claude runtime. Use `factory start
-Agent codex` to select Codex for both the orchestrator and new workers. Normal
startup reuses the selected runtime's exact stored conversation. Claude may
attach an existing background Agent View row. Codex creates an app-backed task
named `Factory Orchestrator - <repository>`, so the same conversation appears
in Codex Desktop and on connected phone clients. Factory keeps one persistent
loopback app-server per runtime home and connects the terminal to that server,
so the terminal and Remote are clients of the same thread rather than competing
JSONL writers. Use `-New` only when a genuinely new conversation is required.

## Fast local commands

The plugin directory also exposes a native PowerShell command for deterministic
operations that do not need AI interpretation:

```powershell
cd D:\Projects\ExampleApp
factory start
factory restart
factory agents
factory codex-server status
factory status
factory inspect TASK_ID
factory preview TASK_ID
factory preview stop
factory chat TASK_ID
factory new "Fix the profile export"
factory new
factory add --file D:\Tasks\normalized-task.json
factory go TASK_ID
factory go TASK_ID --direct
factory hold TASK_ID
factory reject TASK_ID -Yes
factory cleanup TASK_ID
factory concurrency 5
factory doctor
factory completion status
factory paths
factory runtime
factory runtime migrate
factory config edit
factory scheduler status
factory rotate
factory help
```

Named local workers use compact readable session names such as
`factory-local-fe35a8dc-fix-the-profile-export`. `fe35a8dc` is the task's
stable random nonce, not a Claude/Codex session ID. The full local task ID
remains in state and status; its timestamp and filesystem-only artifact hash
are omitted from the display name so the supplied title stays visible.

The plugin root contains both `factory.ps1` for PowerShell command discovery and
an extensionless Bash-compatible `factory` launcher. Consequently, the same
code can run from either orchestrator through its direct shell mode:

```text
!factory status
!factory inspect TASK_ID
!factory preview TASK_ID
!factory new "Fix the profile export"
!factory go TASK_ID
!factory go TASK_ID --direct
!factory hold TASK_ID
```

PowerShell completes command names and status filters with `Tab`. Task commands
read the current repository's private factory state and complete task IDs while
displaying their titles. Completion is declared by the script itself, so command
metadata needs no `$PROFILE` edit. If `Tab` silently cycles one value at a time,
enable PSReadLine's menu for the current terminal with
`factory completion enable`. The command reports the exact persistent profile
line but never edits the profile automatically.

Native commands cover launcher/runtime/scheduler control, deterministic reads,
worktree browser preview, local task creation, validated normalized intake, formally reviewed `go`, `hold`, confirmed
`reject`, safe `cleanup`, and concurrency changes.
`factory start` in PowerShell opens the orchestrator; `start <URL>` inside an
orchestrator asks AI to read and normalize Asana content. Native
code owns URL validation, deduplication, state insertion, and scheduler wakeup;
AI never edits the queue directly. Judgment-heavy workflows such as Asana
normalization, `sync`, and `review` still use the active orchestrator. In Claude
they may be written as `/factory review <id>`; in Codex use the natural
`factory review <id>` or `review <id>` form. A
new ROCK can be requested in the orchestrator with `rock <Asana task URL>` after
`factory start` has selected its repository. The orchestrator checks for an
existing goal, reads Asana source, prepares reviewed direct ownership bindings,
installs them with native `factory rock configure`, imports source evidence and
runs the first cycle. Optional repeated `--extra-dir <absolute path>` arguments
add read-only planner context. Do not run `factory rock cycle` separately; it is
an internal step of this conversational workflow. A missing Asana connection or
unresolved binding is reported as a blocker rather than a started ROCK. A
plain `factory reject <id>` prints the exact destructive preview; repeat it with
`-Yes` (or `--yes`) to discard, or use `-Keep` (or `--keep`) for state-only
rejection. The leading `!` explicitly selects native shell execution inside
either TUI. Without it, the text is handled by the orchestrator. Both
launchers are available when the plugin root is on `PATH`, as required by the
installation steps above.

### Restart after a CLI update

To apply an installed Claude/Codex CLI update without starting a new Factory
conversation, exit the orchestrator TUI to PowerShell and run:

```powershell
factory restart
```

For Claude, Factory discovers the exact repository-owned background
orchestrator and stops it itself; no `claude agents` lookup or copied ID is
needed. It then resumes the stored conversation using the currently resolved
CLI executable. Codex resumes its stored thread after its foreground TUI has
exited. The native scheduler, task workers, queue, worktrees, and browser
preview are not restarted. Run this in PowerShell, not through `!factory
restart` inside the process being replaced.

Use `factory rotate` instead when the goal is a fresh context window with a
durable handoff. A process restart deliberately preserves the current context.

Override the lead session name when needed:

```powershell
start-factory -Name "ExampleApp Factory Orchestrator"
```

### Resume and model selection

Open the resume picker in the correct repository context:

```powershell
start-factory -Resume
```

For normal factory startup, omit all mode flags: the stored orchestrator is
resumed automatically. `-Continue` selects the newest conversation in the
repository and may therefore resume an unrelated scheduled task or development
conversation. `-Resume` remains a manual recovery picker for legacy sessions.

If a Claude background launch left `orchestrator-launch.json` without a
background ID, inspect Claude Agent View first. A normal `factory start`
recovers a single matching live row without starting another process. If no
matching row exists, the receipt blocks normal startup. After confirming that
there is no live background session for this repository, run
`factory start -ResolvePendingLaunch` to resolve the receipt and retry startup.
The command rechecks Agent View and refuses to proceed if a matching retained
row or any live background row for this repository remains. It also reports
the stored and configured names when the alias changed. Do not edit the
receipt by hand.

Start a deliberately new orchestrator conversation:

```powershell
start-factory -New
```

Continue the repository's most recent conversation:

```powershell
factory start -Continue
```

Choose the lead and inherited worker model:

```powershell
factory start -Model sonnet
```

`-Resume` and `-Continue` are mutually exclusive.

### Rotate a long-running orchestrator

Prepare a fresh orchestrator conversation without changing durable Factory
work:

```powershell
factory rotate
```

From inside Claude or Codex, use `!factory rotate`. The command writes a
deterministic private handoff with operational settings, task counts, and every
unfinished task, then marks the selected runtime for replacement. Exit the
current TUI and run the exact command it prints (`factory start` for Claude or
`factory start -Agent codex` for Codex). That normal start creates a new
conversation instead of resuming the old UUID and injects the handoff into its
bootstrap context. Task state, workers, worktrees, commits, scheduler state,
and the previous resumable conversation are retained.

Use `factory rotate status` to inspect a pending request and `factory rotate
cancel` to cancel it. Rotation is explicit rather than token-count driven:
Claude/Codex own context compaction, while Factory owns only durable native
state and session identity.

### Full runtime selection

Select one runtime for the orchestrator and all newly launched workers:

```powershell
factory start -Agent claude
factory start -Agent codex
```

The selection is written only to the private per-project runtime config; it is
not added to the target repository. With legacy config, omitting `-Agent`
selects Claude even if the previous run used Codex. Projects can opt into an
independent orchestrator runtime, including the
[Google Cloud pilot](docs/dev/PROJECT-CONFIG.md#google-orchestrator-pilot).
For a [Google-only project](docs/dev/PROJECT-CONFIG.md#google-only-project),
set `allowedProviders` to `["google"]`, configure all three Gemini models and
select explicit files or [PHP source and test directories](docs/dev/PROJECT-CONFIG.md#php-worker-with-repository-search).
The PHP worker can search its own checkout with Git or the
[optional PhpStorm index](docs/dev/PROJECT-CONFIG.md#optional-phpstorm-index),
read source pages, edit unique fragments and correct a failed PHPUnit run
before committing. The private project policy also
applies to explicit launch overrides and independent review.
Changing the runtime affects new worker attempts only and
never converts a session that is already running. `factory status` shows the
selected runtime beside worker capacity, and `factory doctor` verifies the
selected CLI.

The launcher keeps `orchestrator-session.json` for Claude and
`codex-orchestrator-session.json` for Codex. Switching runtimes therefore does
not merge or lose either conversation. The per-repository launcher mutex still
allows only one live orchestrator at a time.

On first Codex startup, Factory links its bundled `factory` skill into the
user-level Codex skill directory. The link points back to this plugin; no
`.codex`, skill, or factory file is written to the target repository. Prompt
commands use `factory status`, `factory new`, `factory review <id>`, and so on;
`$factory` is an internal explicit skill name, not the operator interface.

Codex orchestration uses one persistent app-server bound only to loopback and
shared by Factory projects under the same runtime home. Factory records its
endpoint, PID, and process start time under `<runtime-home>\codex-app-server`,
reuses a healthy server, enables Codex Remote on it, and attaches the terminal
with `codex --remote <endpoint> resume ...`. A pre-upgrade standalone
orchestrator ID is retained while the first app-backed start creates one
replacement. Existing one-shot app-backed identities are upgraded in place;
later starts validate the saved task and never silently create a duplicate.

Use `factory agents` in a second PowerShell window to open Codex's shared
session dashboard. `factory codex-server status` shows the endpoint and exact
process record; `start`, `stop`, and `restart` explicitly control it. Stopping
the shared server disconnects every Codex Factory TUI using the same runtime
home. Phone access requires startup to report `Codex Remote: connected`;
`connecting` or `errored` does not prevent local terminal use but does not
guarantee mobile access.

Codex workers use the supported resumable session interfaces. Worker
thread UUID, PID, transcript, and exact resume command are stored in private
runtime state. They do not appear in Claude Agent View. Use `factory chat
<task-id>` to obtain the capture-aware PowerShell command; it opens `codex
resume` and, after the interactive TUI exits, performs one short resume turn so
the resulting `FACTORY_PLAN` or `FACTORY_RESULT` is reconciled into Factory.
The ordinary Codex picker can also show these sessions with `codex resume --all
--include-non-interactive`, but a raw picker/resume does not run Factory's
post-chat capture step.

Local tasks do not require Asana or any connector:

```text
factory new
factory new "Describe the change"
```

An Asana connector is needed only when the Codex orchestrator must read an
Asana URL. It can be connected later without changing local task operation.

For optional unattended intake from a configured Asana board and the ROCK
orchestrator launcher, see [Factory and Asana](docs/ASANA-INTEGRATION.md).
Autopilot pickup routes each new board ticket by its product field or `Repo:`
header to the owning factory; it is off by default and never uses the retired
Factory field. An Asana factory with pickup off has no board intake, and
`factory status` says so. This path uses a PAT in the factory's environment
and does not require a ChatGPT Asana connection.

### Conversation language

Set the language used for orchestrator, scheduler, and worker conversation in
the private per-repository config:

```json
{
  "conversationLanguage": "Russian"
}
```

Open the correct config with:

```powershell
factory config edit -Repository D:\Projects\ExampleApp
```

The setting applies to subsequent orchestrator commands and newly launched
workers. The native scheduler itself emits operational English only and does
not consume conversation turns.
New workers receive it in their trusted task payload. Existing worker sessions
retain the instructions with which they were launched.

## Start modes

Every worker has its own persistent CLI session, branch, and external worktree.
Claude workers use Claude Code background sessions; Codex workers use durable
Codex exec threads.

### Interactive start

```text
/factory start <Asana URL>
```

Worker launch prefers the plugin agent `factory:worker`. If a Claude Code
version cannot resolve a session-only plugin agent during `--bg` startup, the
launcher stops and verifies removal of the default-template session, then
relaunches once with the byte-identical `agents/worker.md` prompt supplied as an
inline agent. If that agent is also unresolved, it stops that stray session and
launches without `--agent`, appending the stripped worker body from a private
UTF-8 prompt file. The successful resolution path is stored as `plugin`,
`inline-fallback`, or `system-prompt` and cached for that Claude Code version.
A version change automatically probes the native plugin path again.

The launcher uses explicit Windows native-argument quoting to preserve inline
JSON. The system-prompt path avoids the large JSON
argument entirely. Prompt hashes use .NET SHA-256 rather than `Get-FileHash`,
avoiding ambient `PSModulePath` incompatibilities. Every failed path is terminal
unless a later verified resolution exists, and every stray session is stopped.

The inline definition carries the agent `description` and prompt body. The
system-prompt workaround is explicitly additive to Claude's default system
prompt. Worker model and effort remain explicit CLI flags, but agent
frontmatter name, description, `maxTurns`, and any tools restriction are not
applied on that path; these deviations are stored in launch metadata and shown
by `/factory doctor`.

The worker reads the task and relevant code without editing, returns a
`FACTORY_PLAN`, and waits. Open its conversation, discuss or change the plan,
then tell it to begin.

### Automatic start

```text
/factory start --auto <Asana URL>
```

The worker begins implementation immediately. This mode is intended for clear,
small tasks that normally need no clarification.

`add` is an explicit alias for `start` and supports the same modes:

```text
/factory add <Asana URL>
/factory add --auto <Asana URL>
```

Bare URLs remain a compatibility alias for automatic mode:

```text
/factory <Asana URL> <Asana URL>
```

Both modes remain interruptible.

For each Asana URL, native code first validates and canonicalizes the URL,
extracts its task ID, and checks private state for a duplicate. Only a new task
is read through the Asana connector. AI then writes semantic content into the
private `resources/intake.schema.json` envelope; it cannot choose the source
identity or start mode. A second native boundary validates the envelope,
repeats deduplication under the state lock, atomically adds the complete task,
and starts or wakes the scheduler.

Manual and future adapters can bypass AI and Asana with an already normalized
envelope:

```powershell
factory add --file D:\Tasks\normalized-task.json
```

Non-Asana state IDs use `adapter:id`; Asana keeps its numeric ID for backward
compatibility. The input file is validated but not modified or deleted.

Create a task from a UTF-8 specification file without a connector or JSON envelope:

```powershell
factory new "C:\Tasks\TASK-REPORTS-UI-011.md"
factory new "C:\Tasks\TASK-REPORTS-UI-011.md" "Reports UI"
factory new --auto "C:\Tasks\TASK-REPORTS-UI-011.md"
```

The file comes first; the optional short title comes second. With no override,
the title is the filename without its extension (`TASK-REPORTS-UI-011`), not
the file's heading. Contents are copied verbatim into the task brief (up to
50,000 characters); the source file is left untouched. Relative paths resolve
from the current directory. Quote paths and titles containing spaces.

Inline task text and intentionally blank workers remain supported:

```powershell
factory new "Fix the profile export"
factory new --auto "Remove the obsolete navigation item"
```

The default is interactive and waits for plan approval. `--auto` requires
non-empty text or a non-empty file and begins implementation immediately. Running `factory new`
without text creates an intentionally empty interactive worker; open it with
the printed `factory chat <local-task-id>` command and tell it what to do. Local
tasks receive collision-safe `local:...` IDs. The `local` adapter is reserved
for this native command and cannot be imported through `factory add --file`.

## Enter and steer a worker conversation

For a Claude worker, open Agent View:

```powershell
claude agents
```

Or press `←` from an attached Claude Code session. Select a worker and press
Enter to enter its full conversation.

To attach directly from another terminal:

```powershell
claude attach <background-id>
```

While attached:

- `Esc` or `Ctrl+C` interrupts the current response or tool call;
- type the correction and press Enter;
- `←` on an empty prompt detaches back to Agent View without stopping work.

The factory also prints these commands:

```text
/factory chat <task-id>
/factory transcript <task-id>
```

Worker sessions are named `factory-<task-id>-<title>`, so they are easy to find
in Agent View.

For a Codex worker, run `factory chat <task-id>` and then execute the printed
PowerShell command in a separate terminal. Codex sessions are deliberately not
listed in Claude Agent View.

## Human review gate

A successful worker ends in `awaiting-review`. The normal path requires a
formal AI review and explicit operator approval.

To select a separate reviewer, set [`reviewer.runtime` and
`reviewer.model`](docs/dev/PROJECT-CONFIG.md#independent-review) in the private
project config. New tasks then receive a scheduler-driven review after the
worker closes. Use `factory review <task-id>` to explicitly request a review
with the current settings. Leave both fields empty to keep the existing flow.

Review the requirements, transcript, tests, and exact commit:

```text
/factory review <task-id>
```

Review records the verdict, risks, trusted integration/release commands, exact
remote bases, and a hash of the immutable publication plan. For an approved
review, the reviewer also records `humanCall.required`. The `MY CALL` list
lives in [`resources/my-call-policy.json`](resources/my-call-policy.json); the
reviewer prompt, validation and tests read that file. Any of these requires the
operator's decision:

- access: sign-in and SSO, roles and permissions, access removal at offboarding
- secrets, credentials and security-sensitive configuration
- money and sensitive data: billing, personnel data, which fields an API or page exposes
- irreversible data changes: migrations that change or delete data, account deletion
- changes to the Factory plugin itself
- anything the reviewer is unsure about (uncertain = high-risk)

The `factory-plugin` category covers Factory tasks. Incident repair
`autoInstall` follows its own incident policy and stays outside this rule.

A `MY CALL` approval carries a reason, the matching category IDs, a plan, the
risks and a rollback. `factory status` and `factory inspect` label it `MY CALL`
and show all of them. It is never auto-GO'd. An older approved review without
this classification also waits for the operator; older `MY CALL` records with
only a reason still display.

Approve the exact clean worker SHA and plan:

```text
/factory go <task-id>
```

After review, the deterministic equivalent is also available without an AI
turn:

```powershell
factory go <task-id>
```

For a small result that the operator has already assessed from the worker
output, the independent AI review can be skipped explicitly:

```powershell
factory go <task-id> --direct
```

From the orchestrator, use `!factory go <task-id> --direct` for the same native
path. Direct approval does not weaken the publication pipeline: it still
requires the exact validated worker SHA, a clean idle worktree, at least one
passed worker check and no failed checks, a linear commit series on the current
development base, and trusted integration/release commands from private config
or previously resolved review state. It records `operator-direct` in both the
review and approval audit, pins the immutable plan hash, and runs the same
isolated checks before each push. It refuses to override an existing
`changes-required` or `blocked` review for that commit.

`factory status` advertises the direct path only when the saved task result and
private publication configuration pass a read-only preflight. Running the
command directly performs the same preflight before any review state is
written and names each blocking private setting with `factory config edit` as
the corrective command. `factory doctor` reports this publication readiness as
a warning rather than declaring an otherwise usable factory unhealthy.

Publication runs asynchronously after `go`; the command prints `factory
inspect <task-id>` as the monitoring command. If integration or promotion
fails, the failed audit remains visible but its immutable plan cannot be
approved again. Status points back to `review`, and only a freshly recorded
formal review clears the active failure marker and enables another `go`.
The already-running native scheduler hot-loads publication code in a fresh
child process for each approved task, so updating the Factory plugin does not
require restarting an active factory.

Other decisions:

```text
/factory hold <task-id>
/factory reject <task-id> "Duplicate; already implemented elsewhere"
/factory reject <task-id> --yes
/factory reject <task-id> --keep
/factory rework <task-id> "Keep the old endpoint compatible"
/factory release <task-id>
```

`rework` stops the previous worker session, preserves its branch, worktree,
commit, and result, clears review and approval, and queues a new attempt. The
launcher writes the findings and retained commit into the new worker prompt,
then clears the pending delivery marker only after the replacement session has
been durably recorded. If that launch fails before a session exists, `factory
retry <task-id>` narrowly requeues the same rework delivery while retaining the
clean exact commit, result, worktree, and instructions. A generic failed task
that already has a validated commit/result remains non-retryable. `release` is the explicit recovery
path for a saved session identity that is no longer present in the runtime; it
restores the state implied by validated artifacts without changing Git.

Changing the worker HEAD invalidates the review. Direct publication can keep
the original GO across a fast-forward of development or production when no
intervening commit touches a task path and the merge is clean. The native scheduler prepares
the development and production candidates in the existing reusable integrator
and release worktrees, then runs their recorded check sets concurrently in
separate processes and isolated test databases under one publication-priority
test-lane lease. After both candidates pass, it
re-fetches the remote tips and pushes the exact tested development candidate,
then the exact tested production candidate, sequentially and without force. It
verifies reachability and cleans the worker; it never asks AI to resolve a merge
conflict implicitly.

Pipeline merge commits use operator-facing messages instead of Git's internal
worktree names. Their subject is `Merge task <task-id> into <target-branch>`;
the body carries the full title, the connector's originally supplied URL (or
`Source: local / <source-id>`), the short approved task commit, and what the
production merge promotes. Messages are written through a temporary UTF-8
without BOM file, preserving non-ASCII titles and punctuation across the native
argument boundary. Internal `factory://` URIs are never
written to Git history.

## Coding concurrency and the test lane

The coding lane is wide: the default limit is eight launched workers. Full
project suites use a separate exclusive lane whose width is fixed at one:

```json
{
  "codingConcurrency": 8,
  "maxConcurrency": 20,
  "testLease": {
    "ttlMinutes": 30
  }
}
```

`concurrency` is accepted as a deprecated alias when an older private config is
migrated. New configs and all writes use `codingConcurrency`; `factory doctor`
reports which source is in effect.

Show the current limit:

```text
/factory concurrency
```

Change it while the queue is running:

```text
/factory concurrency 5
```

Increasing the limit lets a running, unpaused scheduler fill the newly
available coding slots. It never resumes or starts a paused/stopped factory;
run `factory resume` as a separate decision. Decreasing the limit never kills
workers already running; the scheduler simply waits before starting more.

`starting`, `planning`, `awaiting-input`, and `running` consume coding capacity
only while they have a recorded non-terminal worker session. A sessionless
launch therefore cannot permanently occupy a slot. `awaiting-review` continues
to consume its slot only while the worker session is still closing; afterward
it becomes an operator review action.
After an approved review is recorded for the current commit, status labels the
task `GO` instead of `REVIEW`: AI review is complete and only the human
operator's `factory go <id>` decision remains.
Targeted tests may run during coding without the test lease. A worker's final
full suite, review full suites, and native publication checks serialize through
the one test lane. Publication waiters outrank verification/review waiters.
If a runtime reports a blocked session before producing a plan or result,
`factory status` shows `SESSION BLOCKED`, its age, and the captured wait reason.
After `blockedSessionTimeoutMinutes` (30 by default), reconciliation changes the
task itself to `blocked`, so it no longer consumes a coding slot. `factory
doctor` reports both fresh and timed-out blocked worker sessions.

## Commands

```text
/factory help [command]
/factory start <URLs>
/factory start --auto <URLs>
/factory status
/factory doctor
/factory concurrency [N]
/factory chat <task-id>
/factory transcript <task-id>
/factory inspect <task-id>
/factory sync <task-id>
/factory review <task-id>
/factory answer <task-id> --text "decision"
/factory go <task-id>
/factory hold <task-id>
/factory rework <task-id> [instructions]
/factory release <task-id>
/factory reject <task-id> [reason] [--yes|--keep]
/factory cleanup <task-id>
/factory retry <task-id>
/factory wait [timeout-seconds] [--cursor <revision>]
/factory rotate
/factory pause
/factory resume
/factory stop
```

Scheduler process control preserves both `active` and `paused`.
Run `factory scheduler restart` from a PowerShell terminal in the project
directory while the orchestrator remains open. It waits for the scheduler to
stop gracefully and starts a replacement. The individual `factory scheduler
stop` and `factory scheduler start` commands are also available. Use
`factory pause` to suspend new launches/publication while keeping the process,
and `factory resume` to permit work, start the scheduler if necessary, and
request an asynchronous wake. The command returns without running worker launch
or publication inline. Starting a scheduler while an explicit pause remains set does not
clear that pause: the command warns that the process is running but inert and
names `factory resume`. With runnable work, both scheduler and factory status
show this combination as an actionable problem.

Successful `/factory cleanup` removes every background row belonging to the
task from Claude Agent View, including older attempts. Live processes are
stopped and verified before the worktree is touched. An individual `claude rm`
failure is reported through `agentSessionWarning` without rolling a finalized
task back from `done`.

The slash-command hint is intentionally short. Use `/factory help` for a
one-screen grouped overview or `/factory help <command>` for syntax,
prerequisites, side effects, safety behavior, and the usual next step for one
command.

`/factory status` shows unfinished tasks in one continuous workflow-style tree
with full task ID, untruncated title, canonical task URL, reason, session, and
exact next command. Completed rows are collapsed by default. Use
`/factory status held`, `/factory status awaiting-review`,
`/factory status done`, or `/factory status all` to filter the report. Status is
read-only: it reports commands but never launches or changes a task by itself.

`factory status --json` prints the same classification as one versioned JSON
document for the current project; `factory status --json --all` covers every
factory on this machine. It reconciles nothing, writes nothing and takes no
lock, and it reports a broken project as an error entry. See
[machine-readable status](docs/status-json.md) for schema version 1.

`factory console start` serves the same data, the event log and task sessions as
a live local page on `http://127.0.0.1:47800/`, with `stop`, `status` and a logon
task through `install`/`uninstall`. It binds 127.0.0.1 only. Its inbox answers
questions and runs GO or reject only in a browser paired with
`factory console pair`, which runs only in the operator's own PowerShell
terminal, never in a worker, orchestrator or Claude Code shell. See the
[local console](docs/dev/CONSOLE.md).
`factory console setup` installs or updates it on your own machine in one
step, and [installing the console](docs/dev/CONSOLE-INSTALL.md) covers phone
access through your own Tailscale account.

On Windows, double-click the Factory tray icon or use **Pair and open browser**.
On the overview, star your projects and choose **Start favorites** to run
them in the background. Use **Open terminal** for a tab in Windows Terminal,
**Restart scheduler** to restart just the queue processor, or the red **Stop**
to stop one project and keep its conversation. Running factories come first,
with a green dot and **Running** beside the title. **Start at sign-in** is optional
for each favorite. A paired phone can wake a saved chat without starting the
queue. See [Starting factories and opening chats](docs/dev/CONSOLE.md#starting-factories-and-opening-chats).

The COMPLETED figure counts distinct task IDs across the summary archive and
live completed tasks. Rejected outcomes are archived but excluded from that
figure. History shows the newest 50 completion rows by default; use
`factory status done --limit 25` (or `-Limit 25`) to change the limit. A reopened
task can have several delivery rows while counting as one completed ID.

Use `factory archive:seed --preview` to inspect recovery sources, then
`factory archive:seed` to append missing summaries from retained snapshots,
the legacy archive, live terminal tasks, and Git publication history. Repeating
the command adds no duplicates and preserves all source files. Status explicitly
reports when the archive is missing. See [completed history](docs/completed-task-archive.md)
for the source-count discrepancy and recovery details.

When the queue contains only tasks waiting for input or review, the native
scheduler remains asleep and emits no AI messages. Adding a task, approving one,
or explicitly resuming wakes it. Changing coding concurrency does not override
an operator pause.
While idle, the scheduler checks state/config/CI file metadata at its configured
interval and runs a safety tick after five minutes without changes. A changed
input, wake file, or ROCK memory signal brings the next tick forward; Asana
polling and session reconciliation start child processes only when due. The
Claude attention hook checks for local changes every five seconds and refreshes its
consumer heartbeat every 20 seconds. It watches external ROCK memory and scans
it when it changes. If the watcher is unavailable, ROCK is scanned every 15
seconds by the hook and every minute by the scheduler. Local attention edges
are normally delivered within five seconds of their journal update; watched ROCK
changes have the same cadence.

During reconciliation, worker launch, or publication, scheduler status changes
to `busy` and includes the operation, task ID/title, start time, and a heartbeat
that continues to refresh while the child process runs. `factory start` and
`factory resume` refuse to start or tick a second scheduler while that ownership
is in flight. Every tick is appended as one JSON line to
`scheduler.stdout.log`; failures and unexpected process loss go to
`scheduler.stderr.log`. Each stream keeps up to 4 MiB in the active file and
4 MiB of recent complete JSON lines in a `.1` archive. An oversized older log
is trimmed to that limit on its next append. Both active paths are shown by
`factory scheduler status`.
If runnable work exists while the scheduler process is stopped or dead,
`factory status` places it under `NEEDS YOUR ACTION` instead of describing it as
sleeping. The card includes the saved reason, detection time, error log, and
exact recovery command; `factory doctor` reports the same failure and log path.
A live scheduler with a transient failed tick remains visible as `failed (...;
retrying)` but does not request a second scheduler or wake the orchestrator. A
successful retry clears `lastError` while retaining the original failure time.
If the scheduler cannot acquire the state mutex merely to save loop status or
a heartbeat, it logs a transient `loop-error`, skips that bookkeeping write,
and keeps its daemon ownership. Its normal exponential backoff still applies,
and the first successful later write preserves the pending failure time; mutex
contention alone is never a `fatal scheduler error`.

Scheduler child commands publish their exit code and output through atomic
files. The scheduler waits only for the direct launcher process, not for pipe
EOF that a detached worker descendant might retain. A single tick can therefore
continue launching until all free coding slots are filled while the workers
remain alive.

`factory wait` is the native, log-free notification boundary. It reads the
atomic state snapshot until input, a closed-session review, a blocker, a
failure, a stale sessionless launch, or a dead scheduler with runnable work
needs the operator. An optional timeout returns cleanly when nothing changes.
It deliberately does not signal for `awaiting-review` while that task's worker
session remains live. It also does not wake the orchestrator after an approved
review is already recorded; that human-only `go` decision remains visible in
`factory status`. Attention is edge-triggered and revisioned: default waits
durably acknowledge a returned edge, while `--cursor <revision>` lets a
stateless consumer request only later journal entries and retain the returned
cursor for its next call.

With a Codex runtime, the native scheduler also forwards each new
AI-actionable edge once to the saved orchestrator through the Factory-managed
shared app-server. Acknowledgement is persisted before the continuation is
sent, preventing restart/retry loops. Input and GO decisions remain human-only.
The private config may explicitly set
`orchestrator.autoGoApprovedReviews=true`; it is `false` by default.
This setting never turns a `MY CALL` review into an automatic `go`. Only an
approved review explicitly marked `humanCall.required=false` can produce an
`auto-go` event. Each owning project opts in through its own private config;
only a JSON `true` counts. By default, when the task reaches production, Factory raises
one `production-report` edge. The orchestrator posts the short report from
`factory source reports` to the ticket once and records the observed comment
with `factory source report TASK_ID --file RECEIPT`.

Run `factory source asana-reports off` in a project to decline pending Asana
production comments and stop new ones. Tasks still close in Asana, and
`factory status done` keeps the release history. Omit `off` to check the
setting, or use `on` to resume comments for future releases.

Claude orchestrators receive attention through plugin-owned SessionStart/Stop
async rewake hooks. AI edges request action; operator input and Asana questions
are notify-only. GO remains human-owned unless `autoGoApprovedReviews` produces
an `auto-go` event. Claims survive restarts and Stop acknowledges delivery.
Do not run a background watcher or `factory wait` while the native consumer is
live. The consumer re-arms about once per day before its configured hook timeout.
`factory doctor` reports its lease, and status shows pending attention older than
60 seconds without a live consumer under NEEDS YOUR ACTION.

An operator reply in a waiting worker chat resumes the same session. Reviewers
can inspect `inSessionReply` when there is no answer file. Rework uses automatic
start by default; pass `-Mode interactive` to `task-action.ps1` for a plan stop.
Workers append logical correction commits during rework. Factory measures
each new commit's added plus deleted lines, excluding binary and lock files.
The private project config sets `commitSize.target` (250) and `commitSize.limit`
(300). An oversized commit needs a 20–500 character `oversizeReason` for its
full SHA in `FACTORY_RESULT.commitNotes`. Set `commitSize.enforce` to `false`
for advisory checks. Add generated paths to `commitSize.excludeGlobs` using
filename patterns such as `*.generated.php` or repo-relative patterns such as
`generated/*`. `factory inspect` shows counts, threshold flags, and reasons.

`sync` updates the existing clean worker worktree before review. It fetches the
configured remote development branch, rebases the task commit series onto it,
reruns appropriate checks through the orchestrator, records the new SHA and
test results, and returns the task to `awaiting-review`. It does not create a
second preview worktree. Conflicts are aborted without changing the original
branch. An operator or worker may resolve one by placing a clean linear commit
series directly on the recorded worker branch, based on the current development
tip; rerunning `/factory sync <task-id>` validates and adopts that
HEAD. An interrupted validation remains `syncing` and cannot be approved until
the same command successfully finalizes it.
Git, rebase, dependency alignment, and validation run outside the global state
mutex. A per-task sync mutex prevents two sync operations for the same task;
the global mutex is reacquired only for guarded atomic state updates.
The preparation marker records the exact remote development SHA. Running
`sync` again after that tip moves re-rebases the task onto the new tip instead
of trusting the older marker.
Worker shells still receive the Git shim and cannot run `git rebase` directly.
The sanctioned sync path validates its task, exact clean worktree, branch, and
test lease first, then invokes a verified real Git executable for its controlled
fetch/rebase sequence.

Worktree creation, task synchronization, and both publication candidate
preparations align dependencies with the lock files in that exact worktree.
Composer uses `composer install --no-interaction --no-progress` including dev
dependencies. npm uses `npm ci`. CI-only projects add `--no-scripts --no-plugins`
and `--ignore-scripts` unless `projectProfile.installScripts` is `true`. A
matching lock stamp skips installation.
Composer packages go to the project's `vendor-dir`. Factory refuses a
`vendor-dir` or `bin-dir` outside the worktree and never installs through a
linked vendor or `node_modules` directory. Both package managers receive a
[fixed list of environment variables](docs/dev/PROJECT-CONFIG.md#environment-of-an-installation)
without tokens. Add names to `installEnvironment` if an install needs more. A
project `.npmrc` cannot replace npm or its node options.
Factory does not confine lifecycle scripts or plugins. See the [exact checks](docs/dev/PROJECT-CONFIG.md#packages-for-git-hooks-in-worker-worktrees).
When the npm stamp is absent or stale, Factory compares the lock file with
`node_modules/.package-lock.json`.
When the Composer stamp is absent or stale, Factory compares the installed
package names, versions, source references and dist references against the
lock file, including development packages. This comparison supports both
Composer metadata formats and case-sensitive Laravel aliases. A verified
match refreshes the stamp without running package scripts. Missing packages
or unreadable metadata trigger the normal install path.

The generic installer refuses a worker
worktree that has a live session; the worker-owned sync path is the sanctioned
exception because that session is waiting for its own sync operation.

`cleanup` is intentionally strict. It reconciles the task first, refuses
active sessions and dirty worktrees, refreshes the configured remote branches,
and requires the recorded commit to be reachable from both development and
production. It briefly records the task as `cleaning`, releases the shared
state lock, then stops every live process for the task, verifies that none
still holds the directory, removes all of the task's Agent View rows, and only
then deletes the worker worktree and local `factory-worker/*` branch. It keeps
the transcript and result in private state and marks the task `done`. Claude
Code 2.1.228 was verified to leave JSONL transcripts intact after `claude rm`.
Cleanup also uses Git long-path support and finishes removal of verified clean
residue left by Windows. Slow session, database, Git, and filesystem operations
never hold the project state mutex. A failed attempt records the artifacts it
already removed; a `cleaning` row whose recorded owner is no longer live is
shown as `CLEANUP INTERRUPTED` and can be resumed with `factory cleanup
<task-id>`.

`reject` is the normal way to abandon a task. It first shows the exact session,
worktree, branch, commit, and private metadata that will be lost, then asks for
confirmation. Once confirmed, it stops the session, removes those artifacts,
removes all Agent View rows from current and previous attempts, and forgets the
task so it disappears from status. `reject --yes` skips the question. `reject
--keep` provides the former state-only behavior and leaves a `rejected` task
available for inspection.

Use `cleanup` instead for completed work that was published: cleanup verifies
both remote branches and retains the task as `done` history.

Worker launch prompts are persisted as UTF-8 files in the private runtime and
the background process receives only a short file pointer. Reconciliation binds
identity-bearing metadata only through the background ID or full session UUID,
so an older same-name Agent View row cannot replace the live attempt.
`/factory doctor` reports the PowerShell runtime, required JSON cmdlets, worker
definition readiness, fallback deviations, the cached worker-agent resolution
path, and publication-pipeline readiness. A disabled publication pipeline is a
warning because planning and implementation remain usable; having no working
worker-launch path for the installed CLI is a required failure. The worker Git
guard fails closed when its hook payload cannot be parsed; an internal guard
error is never treated as permission to run a prohibited Git operation.

A repository with `.mcp.json` can make a background Claude worker wait for MCP
approval, even with `--auto`. See
[MCP servers in Claude workers](docs/dev/PROJECT-CONFIG.md#mcp-servers-in-claude-workers)
to start workers without those servers.


A session that stops without `FACTORY_RESULT` is machine-held and can be resumed
with `retry`, or supplied durable decisions with `answer`. A `starting` or
`planning` task with no recorded session is also retryable. Reconciliation uses
`workerLaunchTimeoutSeconds` (300 by default) to turn an abandoned launch into
an explicit `failed` task with timestamps, while sessionless launch state never
blocks capacity. `answer` refreshes an
ignored `FACTORY-DECISIONS.md` in the retained worktree, removes the superseded
Agent View rows without deleting their transcripts, and queues one attempt.
Manual holds remain distinct and are not automatically retryable.

Worker result markers are parsed from the first standalone `FACTORY_RESULT` or
`FACTORY_PLAN` line, with a first-occurrence compatibility fallback. A marker
with malformed JSON is recorded as `invalid-marker`, with an escaped preview
of the next 200 characters, and requests report correction in `awaiting-input`.
Worktrees and commits remain intact; the task cannot be reviewed or published
until a corrected result passes validation. Whitespace and optional JSON fences
are accepted. For completed work, Factory derives the authoritative `changedFiles`
list from the validated commit; a worker-supplied list is optional diagnostics
and a mismatch cannot reject an otherwise valid clean commit.

Do not use `claude stop <background-id>` to investigate a worker that appears
stuck in `working`: that command bypasses Claude's Stop hook. First inspect
`runtime/projects/<project>/events/<task-artifact-name>/latest.json` in the
private runtime. It preserves the complete assistant message, parsed payload,
and its `result`, `plan`, `message`, or `invalid-marker` classification.

## Worktree isolation

Factory worktrees are siblings of the repository:

```text
D:\Projects\.claude-factory-worktrees\
└── ExampleApp-a1b2c3d4\
    ├── worker-121234567-a1\
    ├── factory-integrator\
    └── factory-release\
```

Worker branches use:

```text
factory-worker/<task-id>-a<attempt>
```

Each background session starts inside its already registered linked worktree,
so Claude Code does not create a nested `.claude/worktrees` checkout. A
PreToolUse hook denies push, merge, rebase, shared-branch checkout, and
worktree deletion from worker branches.

Workers may edit, test, and create a linear series of logical task commits.
Only the serialized factory integrator may merge or push.

### Browser preview

Open the application exactly from a worker worktree before approving it:

```powershell
factory preview TASK_ID
```

The default profile is an example for Laravel and Vite projects; set
`preview.app` and `preview.assets` for other stacks. It starts the app and asset
servers on separate free IPv4-loopback
ports, waits for both, opens the app URL, and records the exact PIDs, process
start times, ports, worktree, and logs in private runtime data. It temporarily
links `vendor` and `node_modules` from the main repository only when the worker
does not have its own directories and the relevant lock file still matches.
Those junctions are removed when preview stops. The app uses the copied project
environment and development database, not the isolated worker test database.
Stop also finds `powershell`, `pwsh`, `php`, `node`, `npm`, `npx`, and `esbuild`
processes whose command lines still reference the worktree, terminates their
trees, and verifies that none remain before removing dependency junctions.

Only one preview is active per repository. Starting another task performs an
automatic switch:

```powershell
factory preview ANOTHER_TASK_ID
```

Repeating the active task reopens its URL without replacing its processes.
Inspect or stop the current preview with:

```powershell
factory preview
factory preview stop
```

Use `--no-open` when a caller needs only the URL. Approval, confirmed rejection,
task cleanup, project purge, and `factory stop` stop the applicable preview
before integration or worktree removal. Closing a browser tab cannot reliably
signal process ownership and therefore does not stop it.

## Integration

Approved tasks are integrated one at a time in `factory-integrator`. The
factory:

1. acquires the publication-priority exclusive test lease;
2. fetches the current remote development branch;
3. merges the approved SHA;
4. runs integration tests;
5. fetches again and rebuilds both candidates on an eligible advance, rerunning
   all approved checks for up to three advances per GO;
6. pushes without force;
7. when `productionBranch` is configured, promotes in the separate
   `factory-release` worktree, rebuilding and retesting when a release input
   races;
8. when enabled, runs release tests and verifies production reachability;
9. cleans the worker after every configured publication target is verified and releases the lease in a
   `finally` path.

Run `factory inspect <task-id>` to see the approved and tested bases, intervening
commits, path overlap and GO decision. A rewritten branch, shared path, merge
conflict, failed check or exhausted retry limit stops publication. See
[Factory operations](docs/dev/FACTORY-OPERATIONS.md) for recovery.

Cleanup is audited as a separate stage after every configured remote push is
verified. If it fails, completed publications remain recorded as `published`,
the task remains `cleaning` with `cleanup: failed`, and `factory cleanup
<task-id>` retries only artifact cleanup without republishing anything. A
cleanup error does not abort the scheduler's worker-launch pass for other
queued tasks.

Leave the production branch empty when the repository has only a development
publication target:

```json
{
  "remote": "origin",
  "developmentBranch": "develop",
  "productionBranch": "",
  "autoPushDevelopment": true
}
```

This development-only mode does not fetch a production branch, create or reset
the release worktree, run release checks, create a production audit, or push a
production ref. `autoPromoteToProduction`, `productionMode`, and
`releaseTestCommands` are ignored while `productionBranch` is empty.

### Opt-in PR publication

Install the updated Factory code, then set the private project config through
`factory config edit`. For an update that changes the scheduler script, restart
that process with `factory scheduler restart`.
`factory restart` separately reloads the orchestrator conversation:

```json
{
  "publication": {
    "mode": "pr"
  }
}
```

Factory reads the PR's GitHub checks directly. It waits for at least one
successful `pull_request` check and for all reported checks to finish without a
failure or cancellation. An empty check set never authorizes a merge. Existing
task plans that pinned check names keep that gate. The legacy default mode is `direct`;
each task records its mode when enqueued, so tasks already in flight keep their
original route. No extra worker branch or per-task PR command is needed.

After an approved review, Factory opens or updates a PR from the worker's
existing branch to `developmentBranch`. The PR text covers the change, the
steps to verify, completed checks and the issue link; see
[PR description](docs/dev/PROJECT-CONFIG.md#pr-description). `factory go <id>` authorizes merging;
the scheduler waits for PR checks and GitHub's merge gate, then
merges the PR and verifies the exact SHA on the remote branch. Failed
development CI returns the task to rework on the same branch and PR. If a
production branch is configured, Factory opens a second PR using the exact
development merge SHA for `merge-develop`, or the worker SHA for `task-only`.
It waits for production PR CI and confirms that merge. For `master`, Factory
then waits for the GitHub commit statuses and `master` push workflows seen on
the previous `master` commit to report on the exact new merge SHA. This includes
deployment-service statuses and GitHub Actions runs without a project-specific
list. Missing results after 10 minutes, unfinished results after 60 minutes, or
failed results block completion for inspection; only success permits cleanup and
`done`. Production CI failure blocks for inspection because development is
already published. PR mode skips the local integration and release test suites;
`autoPushDevelopment` and `autoPromoteToProduction` apply to direct mode.
The scheduler observes all approved PRs on each pass and merges at most one
ready PR. A PR waiting for CI or `master` results does not hold the merge slot.
Every merge still requires the reviewed base SHAs to match the remote branches;
tasks based on an older branch need sync and review again.
For `master`, `done` means the observed post-merge GitHub results passed. It
does not independently verify application health after deployment.

`merge-develop` promotes the complete current development branch:

```json
{
  "productionMode": "merge-develop",
  "allowUnrelatedDevelopCommitsToProduction": true
}
```

Use `task-only` when production must receive only the approved factory task:

```json
{
  "productionMode": "task-only",
  "allowUnrelatedDevelopCommitsToProduction": false
}
```

Set canonical project checks explicitly when possible:

```json
{
  "integrationTestCommands": [
    "composer test",
    "composer lint"
  ],
  "releaseTestCommands": [
    "composer test",
    "composer lint"
  ]
}
```

Configured values are passed to the runner verbatim. In particular, `php
artisan test` remains single-process; the factory never appends `--parallel`
to an operator-provided command. In projects without a profile, when checks are empty, Composer projects infer
`composer install --no-interaction --no-progress` first. Laravel then infers
`vendor/bin/pint --test` when available and `php artisan test --parallel
--processes=N`, where `N` is half the logical processor count rounded up and
clamped to 1–5. The explicit number is retained in status and failure audits.

Each executed check retains its command verbatim and its numeric exit code. The
task audit stores an ANSI-free summary capped at 8,192 characters; for failures
that summary is the useful tail rather than the start of a large test run. The
complete ANSI-free output is written under the task's private `events`
directory, and the test row's `outputPath` points to that file. This keeps
`state.json` bounded without losing diagnostics.

### Serialized full-suite lane

The lease lives in the selected repository's private runtime project as
`test-lease.json`; it is not stored in the product repository. Inspect it with:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts\test-lease.ps1 `
  -Action status -Repository D:\Projects\ExampleApp
```

`factory status` shows the current task, phase, lease age, and queued phases.
`factory doctor` warns about a stale lease, an unreadable heartbeat, a missing
heartbeat process, or a heartbeat that never advanced, and reports the most
recent reclaim. Timestamps are parsed only as invariant round-trip values. An
unreadable timestamp is treated as fresh rather than failing open. A heartbeat
older than `testLease.ttlMinutes` (30 minutes by default) may be reclaimed with
`-Action reclaim` only after the holder PID is gone; every reclaim appends the
abandoned task and phase to the private `test-lease.reclaims.jsonl` audit.
Detached heartbeat failures are written to `test-lease.heartbeat.log`. Normal
callers always release their ownership token from `finally`.

The worker runs targeted tests freely while coding. Immediately before its
final full suite it acquires phase `verify`, rebases through the guarded sync
script while still holding the lease, runs the trusted full-suite commands, and
releases. Review uses phase `review`. Native publication acquires one
higher-priority lease for both its integrator and release check sets; those two
sets may run in parallel with each other because they belong to the same
publication. Laravel inference uses the bounded commands described above.

### Candidate-specific WordPress test setup

WordPress integration suites must not silently load a plugin from the shared
repository checkout. A repository may opt into a private setup hook:

```json
{
  "isolatedTestSetup": {
    "enabled": true,
    "command": "pwsh",
    "arguments": [
      "-NoProfile", "-File", "tools/factory-wordpress-tests.ps1",
      "-Worktree", "{worktree}", "-Scope", "{scope}",
      "-Commit", "{commit}", "-ResultPath", "{resultPath}"
    ]
  }
}
```

The trusted hook provisions a candidate-specific WordPress root and config,
then writes result JSON version 1 containing `candidateWorktree`,
`candidateCommit`, `wordpressRoot`, `wordpressConfigPath`, `loadedCodePath`,
and an `environment` object for the test commands. Factory verifies the exact
candidate commit, requires the config inside the reported WordPress root,
requires loaded code to be the integrator/release worktree, rejects the shared
repository checkout, and passes only restricted environment variables to the
actual check processes. The hook is disabled by default; an enabled but invalid
hook fails `factory doctor` and causes the pipeline to fail closed.

### Isolated PostgreSQL test databases

Git worktrees isolate files, not external services. Enable per-worktree test
database isolation in the private repository config when concurrent workers use
PostgreSQL:

```json
{
  "testDatabaseIsolation": {
    "enabled": true,
    "provider": "postgresql",
    "databasePrefix": "project_test"
  }
}
```

Connection values are read from the ignored `.env` by default. The PostgreSQL
provisioning role needs `CREATEDB`. Use `maintenanceEnvironmentFile` to give
it [separate credentials](docs/dev/PROJECT-CONFIG.md#isolated-postgresql-checks)
and keep the test role unprivileged. The Google worker checks the assignment
before running PHPUnit or Pest and passes the test connection in its environment.
For Laravel projects, [configure worker verification](docs/dev/PROJECT-CONFIG.md#laravel-verification)
to run feature tests and optional Pint, PHPStan and Artisan checks.
Each worker gets a
deterministic database such as `project_test_worker_TASK_ID` through
`DB_DATABASE`. The dedicated Claude process and every command it starts inherit
that value, including PHPUnit, whose non-forced XML value does not replace an
existing process variable.

Worker databases survive `held`, `answer`, and retry so the retained worktree
keeps its test state. Confirmed `reject` and successful `cleanup` stop all task
processes first, then drop the database with PostgreSQL `WITH (FORCE)` before
removing Git artifacts. Integration and release checks run through
`scripts/run-isolated-test-command.ps1` and use the persistent, separate
`<prefix>_integrator` and `<prefix>_release` databases. PostgreSQL 13 or newer is
required for forced cleanup. Database isolation still matters because targeted
worker tests may overlap while only full suites are serialized.

`config.default.json` defines optional environment-variable names, connection
file, maintenance database, and `psql` command. The private project file stores
only overrides; it does not belong in the target repository.

Private config and state writes use a validated temporary file followed by an
atomic same-directory replacement. Readers retry briefly so a scheduler or
child process does not fail during the replacement window.

## Private state

Show the paths for one repository:

```powershell
factory paths -Repository D:\Projects\ExampleApp
```

Open its config:

```powershell
factory config edit -Repository D:\Projects\ExampleApp
```

Fresh installations store private data outside every Git checkout under:

```text
%LOCALAPPDATA%\ClaudeFactory\projects\<repository-name>-<path-hash>\
```

It includes config, queue state, background-session metadata, captured Stop
events, transcript paths, scheduler identity/heartbeat, and resolved test
commands. Older config is migrated to v7 and state to v9 by adding missing
fields; repository-specific settings are preserved. Test database isolation
remains disabled unless explicitly enabled per repository.

Existing `<plugin>\runtime\projects\...` data is detected automatically and
continues to be used, so upgrading cannot silently open an empty factory. Run
`factory runtime` to see the active resolution, exact paths, stored size,
current state-mutex owner, and `factory-locks.jsonl` diagnostics. Slow lock
holds and 30-second acquisition timeouts record the owning PID, caller, wait,
and hold duration so a future timeout can be attributed instead of guessed.

`factory runtime migrate` is an explicit offline migration. It refuses to run
while the orchestrator, scheduler, a worker/publication task, preview, or
test-lane holder is live. It copies the current project runtime to LocalAppData, compares every file
by relative path, length, and SHA-256, writes a migration receipt, and retains
the legacy source copy. Future resolution prefers the verified external copy;
project mapping remains automatic from the canonical repository path. An
explicit `CLAUDE_FACTORY_HOME` continues to override automatic selection.

Ignored files are not protected from `git clean -fdx` or `git clean -fdX`.
Repository safety instructions therefore prohibit those commands, while the
external default makes Git cleanup structurally unable to reach active runtime
state.

The root `.ps1` files remain implementation entry points for compatibility and
testing. Normal operation uses `factory start`, `factory paths`, `factory
config`, and the other `factory ...` subcommands.

## Tests

For this plugin, workers and reviewers run targeted tests locally and report
"full suite deferred to CI". The **Factory tests** workflow runs the Windows
suite on pull requests and pushes to `main`. A failure on a tracked publication
appears in `factory ci` and `factory status`.

Use PowerShell 7.6 or newer on Windows. The first example runs two files.
The other commands run the full suite locally when a task requires it.

```powershell
pwsh -NoProfile -File tests/run-tests.ps1 -Only project-profile,open-task-pr
.\tests\run-tests.ps1
.\tests\run-tests.ps1 -Parallel 2
.\tests\run-tests.ps1 -Serial
```

The pool defaults to one fewer than the number of logical processors, capped
at four with a minimum of one. Each test has a private temporary directory,
Factory home and PowerShell process. The runner prints durations and a path
to per-test logs and `summary.json`. Use `-ResultsDirectory` for a new or empty
output directory. See [running Factory tests](docs/dev/FACTORY-OPERATIONS.md#running-factory-tests)
for details.

The suite uses a temporary local Git remote and a fake Claude CLI. It does not
call a model, Asana, or a real project remote. It verifies external worktree
creation, background-session metadata, Stop-hook capture, the review gate,
exact-SHA approval, linked-worktree project identity, dynamic concurrency,
scheduler failure/busy recovery, early dead-lease reclaim, runtime migration,
mutex diagnostics, and bounded pipeline-output persistence.

The ledger regression and scheduler lock measurements run as part of the suite.
Use `-LedgerOnly` for those checks, or `-LedgerOnly -NativeLedgerRace` for the
unmodified concurrent writer/initializer stress run. See
[state ledger safety](docs/state-ledger-safety.md) for the reproduced failure,
write safeguards, retained backup, and measured lock rates.

## Safe cleanup

Stop and review the factory first:

```powershell
factory purge -Repository D:\Projects\ExampleApp
factory purge -Repository D:\Projects\ExampleApp -Yes
```

The first command is a preview. Without `-Force`, confirmed cleanup refuses to
remove registered factory worktrees.
This preserves active sessions, uncommitted changes, and commits that still
need review.

Emergency cleanup:

```powershell
factory purge -Repository D:\Projects\ExampleApp -Yes -Force
```

`-Force` may remove registered worktrees and their uncommitted changes. Use it
only after manual inspection.

An old factory record, one whose repository is unknown or gone (`orphaned` in
`factory status --json --all`), has no repository to run `factory purge` in.
Remove its runtime folder from any folder by its project ID:

```powershell
factory purge record example-app-0a1b2c3d
factory purge record example-app-0a1b2c3d -Yes
```

The first command is a preview of the folder, its runtime home, configured
repo, reason and when its state was last written. It refuses a live factory,
an unreadable one and one with a live process (scheduler, orchestrator, worker,
review, launch or cleanup process, a held test lane or state lock, a running
preview; an owner file it cannot read counts as live), removes only
`<runtime home>\projects\<project-id>` while holding the project's state lock,
and records each attempt in `<runtime home>\removed-records.jsonl`. The folder
is first renamed to a hidden `.removing-<id>-<stamp>` folder, which fails while
a file in it is open; if deleting it then stops halfway, the next confirmed
`factory purge record` run finishes it, after its own record was checked and
removed and only under the state lock of the leftover's record (a leftover
whose lock another command holds is skipped and named). Another record's
leftover in a plugin checkout's `runtime\` folder needs `-IncludePluginRuntime`,
and a run with `-ExpectedFolder` finishes only its own record's leftovers; the
others are named.

A task recorded as active (the statuses that refuse a runtime move, such as
running or awaiting-input) or with an active recorded session refuses the
removal as well. Nothing updates an abandoned record, so when no live process
is found and the state is older than 7 days, `-Force` overrides it: check first
that no session still works on that task. A more recent state is refused.

When the same project ID has a folder in more than one runtime home, removing
one would bring the next back as the record, so the command names every copy
and refuses; `-AllCopies` removes every copy, only when each one is old,
readable and idle. A copy whose state was written within the last 7 days may
still be a live factory, whatever its reason (a repository on an unplugged or
unmapped drive reads as missing): it needs `-Force`. A copy in the `runtime\`
folder of a plugin checkout, which the plugin repository protects, needs
`-IncludePluginRuntime`. `-ExpectedFolder <folder>`, given once per folder,
refuses unless the folders that would go are exactly those folders.

After each repository is safely cleaned, deleting the plugin directory removes
the factory completely. Normal Claude Code sessions launched without
`start-factory` never see `/factory`.

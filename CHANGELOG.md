# Changelog

## Unreleased — 4.0.0

- Update the console build tools to releases without known vulnerabilities:
  Vite 6.4.6, PostCSS 8.5.35 and terser 5.51.4. They are used only to build the
  interface. The rebuilt bundle differs only in shortened variable names.

- Show in Factory Console whether a factory is running. Each card has one button,
  **Start** or a red **Stop**, and a dot with **Running**, **Paused** or
  **Stopped**. Running factories come first, and both groups are sorted by
  title. A started factory without work no longer reads `idle`.

- Start factories in the background from Factory Console or its tray icon.
  Control Claude, Codex or Gemini, open a terminal separately, restart the
  scheduler or stop a factory. Opt in to Windows sign-in per project. A paired phone can wake
  a saved Claude session or connect the shared Codex server without starting
  the task queue. Update the console with `factory console setup`.

- Report the effective pre-push hook for PR delivery in `factory init`,
  `factory doctor` and at worker launch, before coding starts. Factory names a
  missing tool only when the hook text supports it, checks each worker worktree
  separately from the main checkout, and shows other hooks as unverified. An
  error in the check never stops these commands.
  Nothing is run, installed or configured. Guide: `docs/dev/PROJECT-CONFIG.md`.

- Give Claude and Codex workers and both review paths the same rules for changes
  to UI, resource selection, persistence, import and export. They compare a
  neighboring flow, check server-side validation against visible choices, and
  expect a test of the real entry point or an explanation of the gap. Missing
  browser evidence becomes unverified steps, not a rejection. Reviews label
  questions, optional improvements and unchecked risks in `riskNotes`, and
  rework treats those items as context. A comparison that the evidence does not
  allow is an unchecked risk, not a reason to block. Rework without instructions
  now delivers each recorded review note on its own line.
  Guide: `docs/dev/BEHAVIOR-REVIEW.md`.

- Make independent review an explicit choice in `factory init`. Setup and
  `factory doctor` state who reviews, what evidence goes to the provider and
  what opens the PR. New options: `--reviewer`, `--reviewer-model` and
  `--google-project`. Declining or `--yes` alone keeps the in-session review.
  Doctor reports a local client check separately from provider access, which it
  does not verify. Existing projects are unchanged and use `factory config edit`.

- Keep native incident verification outside the shared queue lock. Retry
  progress writes on lock timeout and record the lock holder. An inspected
  `factory incident retry ID` can resume interrupted installation validation
  with the original patch and approvals, including on the last repair attempt.
- Give a worker PR push up to 300 seconds instead of 30. After a timeout Factory
  reads the branch at the push URL. If it is at the reviewed commit, Factory
  continues with the PR checks and does not push again. Otherwise the PR claim keeps the
  reason and the scheduler or `factory pr ID` retries it. The scheduler waits 5
  minutes before it repeats such a push, then up to 60. `factory inspect ID`
  shows the retry time. A process that lost its claim during a
  push cannot open the PR. `factory scheduler status` shows `opening-pr` with
  the task during the push.

- Write a reviewable description for worker PRs in `pr-only` and `pr` mode:
  summary, key behavior, steps with expected results, completed checks,
  unverified cases, risks, issue link and reviewed commit. Factory fills the
  PR template of the reviewed base. Rework updates the text only if nobody
  edited it. `Fixes #N` needs the new private `publication.closeIssueOnMerge`
  and a confirmed default branch. Workers can supply the text in
  `prDescription`. The reviewer gets the rendered text, and a false,
  unverifiable or private statement in it requires changes, because an approval
  publishes it. Reports and PR text also hide email addresses, cookies, AWS and
  Asana keys, and links to Asana, Slack and private hosting.
  Guide: `docs/dev/PROJECT-CONFIG.md`.

- Add `factory source asana-reports off` to decline pending production
  comments and stop future ones in one project. Asana source completion
  and release history are unchanged. Comments default to on.

- Allow `factory init --ci-only --install` for projects whose Git hooks need
  Composer or npm packages. Project tests still run only on GitHub CI, and
  `--ci-only` alone installs nothing. Worktree preparation now honors a Composer
  `vendor-dir` such as `.vendor`. It refuses a `vendor-dir` or `bin-dir` outside
  the worktree and an install through a linked `vendor` or `node_modules`. Before,
  an install could write through a preview link into the main checkout. CI-only
  projects install without package scripts and Composer plugins. They also check
  the package paths in both lock files. `--install-scripts` or
  `projectProfile.installScripts: true` turns that code on. Factory then checks
  Composer installer paths and refuses an install when the task itself changes
  declared install scripts or plugins. CI-only projects refuse npm packages from
  Git, and an install when the task changes `.npmrc`, `.yarnrc`, `.yarnrc.yml` or
  `auth.json`, including a copy made through `copyIgnoredFiles`. The copy and its
  source must be separate regular files, not links. In every mode Factory also
  refuses to copy such files through a link in the worktree, which could overwrite
  a file in the main checkout.
  In every mode Composer and npm now receive a fixed list of environment variables
  without tokens, your global npm prefix and fixed node options. A project `.npmrc`
  can no longer replace npm or read a Factory variable. Migration for existing
  projects: if an install needs `COMPOSER_AUTH`, `NPM_TOKEN`, an `npm_config_*`
  setting, a proxy with a password or another variable, add its name to the new
  private setting `installEnvironment`, or move the credential to the user
  configuration of Composer or npm.
  Factory no longer runs an `npm.cmd` or `composer.bat` from the worktree and
  does not reuse a failed installation. Guide: `docs/dev/PROJECT-CONFIG.md`.

- Find the native `claude.exe` on Windows when a `claude.ps1` or `claude.cmd`
  shim comes first on `PATH`. Doctor, orchestrators, workers, session lookup,
  the Claude reviewer and ROCK now select the same program. The
  `CLAUDE_FACTORY_CLAUDE_COMMAND` override applies to all of them, and
  a path in `-ClaudeCommand` takes precedence over it. A missing or unusable
  explicit path stops with an error instead of using another installation.
  A relative `PATH` entry never selects a program from the current folder.
  `factory doctor` adds `claudeExecutable` with the selected version, warns about
  ignored shims in `claudeShims`, and marks the checks that depend on Claude
  `SKIP`, so a shim-only `PATH` is one failure. A client that does not answer
  `--version` within 30 seconds is also one failure and no longer hangs doctor.

- Require the native Claude Code executable on Windows. `claude.cmd` and other
  batch files, which used to run through the Windows command processor, are
  refused even when selected explicitly: that processor could run parts of a
  task's text as commands. ROCK's `claudePath` follows the same rule.

- Show the recorded Factory security result in `factory inspect`, review
  evidence, direct approval and Asana DONE comments. A skipped check displays
  `skipped` with its reason even when a worker reports it as passed, and a
  worker's row for that check no longer counts as a passed check. A failed
  worker row or a failed last scan blocks direct approval, and a failed last
  scan stops sync finalize; only a clean scan of the delivered commit clears a
  failed one. Low-risk production reports include the recorded result. Results
  are tied to the exact commit and attempt; stale and older unbound records are
  labelled. `security-check.ps1 -Json` prints the outcome; the default output
  and exit codes are unchanged. The Google worker now reports both skip cases.

- Add the private `workerMcpMode` setting. `isolated` starts Claude workers
  without project, user or plugin MCP servers, so a new worktree does not wait
  for MCP approval. It needs Claude Code 2.1.246 or newer and fails before
  launch on an older CLI. The default, `project`, keeps the current behavior.
  Setup and `factory doctor` warn when the development branch defines project
  servers. A live Claude worker without a first turn after
  `workerLaunchTimeoutSeconds` is reported as a `prompt-stall` with attach and
  recovery commands. `factory doctor` now runs `claude mcp list` from an empty
  folder, so its health check does not start the repository's servers. Guide: `docs/dev/PROJECT-CONFIG.md`.

- Separate successful CI jobs from executed tests on `pr-only` tasks.
  `factory inspect` lists the observed jobs and each added or changed test file,
  and the handoff summary, status and notice name tests whose execution is
  unconfirmed. JUnit results from trusted local checks
  (`FACTORY_TEST_RESULTS_DIR`) or from artifacts named in
  `publication.testResultArtifacts` confirm individual files. Evidence is bound
  to the reviewed commit, and a required job on a test merge counts only when
  that merge contains the reviewed head. Worker and reviewer instructions
  describe tests as deferred until the PR exists. The summary also says when
  the reviewed diff changes the CI configuration itself. Merge gates of managed
  PRs are unchanged. Setup: `docs/dev/PROJECT-CONFIG.md`.

- Allow an explicit `factory incident retry ID` after a dirty checkout or a
  different branch blocked installation before integration began. On clean
  `main`, recheck the original candidate and all approvals, preserve the
  failure record and run installation validation again.

- Add `factory purge record <project-id> [-AllCopies] [-Force]
  [-IncludePluginRuntime] [-ExpectedFolder <folder>]... [-Yes] [--json]`: removes, from any folder, the
  runtime folder of one old factory record whose repository is unknown or
  gone, which `factory purge` cannot reach. It previews without `-Yes`, refuses
  a live factory, an unreadable one and one with a live process (the checks of
  the runtime migration; an unreadable owner file counts as live), holds the
  project's state lock, renames the folder to a hidden `.removing-*` sibling
  before deleting it without following links, and records each attempt in
  `<runtime home>\removed-records.jsonl`; a later run finishes a removal that
  stopped halfway, only under the state lock of that leftover's record. A
  record with copies in several runtime homes needs `-AllCopies`, a copy
  written within 7 days needs `-Force` whatever its orphan reason, a copy in a
  plugin checkout's `runtime/` folder needs `-IncludePluginRuntime`, and a
  task recorded as active refuses it unless no live process is found, the
  state is older than 7 days and `-Force` is given; `-ExpectedFolder` names
  every folder that goes and limits the run to its own record's leftovers. The
  console's overview offers the same removal on this computer's page, with a
  second confirmation for a plugin checkout copy; for a record still recorded
  as active it shows the PowerShell command with `-Force` instead.
  `factory status --json` lists `machine.pluginRuntimeHomes`, each shadowed
  copy's `orphanReason` and `stateWrittenAt`, and `recordedActive` of old
  records. The console accepts a task ID with any adapter prefix the factory
  stores. `factory status --json` entries name their configured repo as
  `configRepo`, and list the newest finished tasks (ledger and completed
  archive, read from its tail) as `finishedTasks`, so the console names
  finished tasks the event log mentions.

- Run the runtime suite as three isolated groups within the test runner's
  existing process limit. Select a group with `-Only runtime-orchestration`,
  `-Only runtime-worker` or `-Only runtime-publication`. Use `-Serial -Only runtime`
  to keep the original sequence on a single project.

- Run up to two independent repair checks at a time during candidate validation
  and installation. ROCK publication, worker chat and PowerShell runtime checks
  use separate temporary directories and Git configurations. Other validation
  scripts retain their sequential order.

- Add `factory console setup [--port N]`: installs or updates the console in
  one step. It checks Node, the shipped console files and the port before
  changing anything, refuses to run elevated, registers the logon task through
  `factory console install` unless the same task is there, starts the console
  or restarts it when its files (service, interface, scripts), folder, port or
  `tailscale.json` changed, and prints the Tailscale steps. It keeps
  `tailscale.json` and its secret, never prints a secret, never runs
  `tailscale`, needs no npm, network or elevation. The runtime ZIP now ships
  the install and phone guides. Guide:
  `docs/dev/CONSOLE-INSTALL.md`.

- Add autopilot intake: a factory picks up new intake-board tickets for the
  products it owns, routed by the product field or a valid `Repo:` header
  (the header wins), without a manual add. Service Requests, Hold Off On and
  audit-feed sections, tickets assigned to someone other than the factory
  owner, and unknown, ambiguous or conflicting routes are not picked up and
  get one visible `intake.*` event each. A pickup posts one
  `PICKED UP (factory)` marker and writes one `intake.picked-up` event, also
  across retries and restarts. Configure it per factory under `autopilot`;
  it is off by default. Picked-up tasks follow the existing auto-GO contract.
- Retire the Factory field for intake. The legacy poller no longer filters on
  or claims Factory = Ready, a worker launch never claims the field for a
  native task and refuses a ticket a legacy run still holds as Taken or
  Question, and `Confirm-FactoryAsanaClaim`, `Reset-FactoryAsanaRun` and
  `Test-FactoryAsanaRunCanRestart` are removed. Only runs the
  legacy transport already holds in Taken or Question keep using it.
  `--force` intake now also accepts a task without a `Repo:` header or
  `defaultRepo`.
- Breaking for Asana factories: the board poll stops for a factory with
  `asana.enabled` until `autopilot.enabled` is set, and Factory = Ready starts
  nothing. `factory status` and `factory doctor` show "No board intake" for
  such a factory. Tickets that are Factory = Ready today must be added by hand.
  Direct ROCK no longer projects a queued task as Ready; it writes only Taken,
  Question, Done and Failed.
- Harden autopilot pickup: the marker carries a short factory id and says
  "claimed", the earliest marker wins a race, an unqueueable ticket ends with
  one `intake.failed`, and a ticket added by hand is never picked up. Pickup
  takes only tickets created in the current pickup period, so a re-enable
  leaves the off-time backlog manual; the dry run lists every open ticket and
  labels it. A `Repo:` header must match the owner when it is known, a header
  for a factory without pickup is `intake.unrouted`, and `.pre-rebind-*`
  snapshots no longer count as factories. New per-factory trust levers, off by
  default: `autopilot.allowedCreators`, `autopilot.headerRouting` and
  `autopilot.pickupStartMode`. `autopilot.createdAfter` needs an explicit
  offset.
- Make autopilot routing agree across factories: every factory judges a
  `Repo:` header by the named factory's own slug and `headerRouting`, and a
  header no factory accepts falls back to the product everywhere
  (`header-owner-mismatch`, `header-routing-off` when no product route
  applies). Each poll publishes the factory's slug in its state for its
  siblings. A skipped, unrouted or conflict ticket is evaluated again when
  routing settings or the ticket's sections, type, product, assignee or
  header change, also after a section move. Failed pickups show in
  `factory status`, `factory doctor` and `factory status --json`
  (`boardIntake`) until the ticket is added by hand or closed, a foreign
  header route is refused before the marker, an unreadable sibling factory
  blocks pickup visibly, and the retired Factory field as a routing field is
  a config error instead of a crash.
- Add the console inbox at `#/inbox`: every open question record and every
  GO or MY CALL task of the machine's factories, grouped by task and newest
  first, with live updates. Answer Yes, No or Other per question plus an
  overall note; the console runs `factory question answer`, which resumes
  the task through `answer-task.ps1`, and never preselects a proposed answer.
  GO and reject run `factory go` and `factory reject -Keep`. The writes come
  only from a browser page paired with the new `factory console pair`
  (refused in a worker, orchestrator or Claude Code shell): a one-time
  code, valid for 2 minutes, is exchanged for an HttpOnly, SameSite=Strict
  cookie and a write token, and every write needs that cookie, its write
  token header, the page's Origin and Sec-Fetch-Site, and a JSON body of at
  most 16 KiB. The token is given out only in that exchange, never for the
  cookie alone, which other 127.0.0.1 ports such as preview apps also
  receive. A pairing ends after 72 hours without use and after 14 days. The
  service keeps codes and sessions only in memory; the paired browser keeps
  its write token in its localStorage for the console's address, in the
  browser profile, until that site's data is cleared or the console refuses
  it. An answer only records the answer, as `factory question answer` does:
  it never runs GO, approves or passes a merge gate. The owner's phone
  writes through Tailscale only after `factory console pair --phone` in the
  owner's own terminal pairs it (a phone request can neither ask for nor
  spend a laptop code; its cookie is Secure); an unpaired phone stays
  read-only. Closed, foreign or changed items are refused. Question lists are
  read again only for the factory that changed, at most two reads run at a
  time and each factory waits at least 10 s between reads. A write that
  outlives its 5-minute wait is reported as still running and keeps its
  item locked. `factory reject` now passes a reason that starts with a
  dash to `reject-task.ps1` intact.

- Fix Windows CI failures in PR cleanup, scheduler recovery and publication
  retries. Use disposable Claude clients throughout cleanup and reject flows,
  observe the one-shot failure before waking the scheduler, and recognize
  Git 2.56's stale-ref response after a concurrent push. Split the Windows
  suite across three jobs with independent logs and summaries.

- Run the full Factory suite on Windows in GitHub Actions for pull requests
  and pushes to `main`. Isolate each test in a bounded PowerShell process pool
  with `-Parallel`, `-Serial` and `-Only`, per-file logs and a JSON summary.
  Keep routine worker and review checks targeted.

- Add structured operator question records, schema 1, per factory under
  `<projectData>/questions`. A record holds the task, attempt, source, short
  context and numbered questions, each with a stable ID and a proposed
  answer. Republishing an open question updates its record; an answered
  record is never reopened, and a question asked again in a later attempt
  proposes its earlier answer. Direct ROCK worker questions and ROCK
  coordinator escalations publish records. `factory question answer` takes
  Yes, No or Other with text per question and an optional note, refuses
  malformed and stale answers and worker shells, and resumes the worker
  through the native answer path with operator attribution. Records
  answered by another route, or left by a done, rejected or removed task,
  close as withdrawn. `factory question list [--json] [--all]` is read-only.
  Transitions are `question-record.*` events. See
  `docs/dev/FACTORY-QUESTION-RECORDS.md`.

- Add `factory console start|stop|status|install|uninstall`: a local, read-only
  console. A Node 20.11+ service bound to 127.0.0.1 only (default port 47800)
  serves a phone-first React interface in the house design system, with the
  factory list, a factory detail stub and visible gap and error banners. It
  reads only `factory status --json --all` schema v1, `Read-FactoryEvents` and
  `Get-FactoryReplayedTaskStatuses` through a read bridge, and
  `factory sessions` after `factory status` reconciles; unknown schemas, stale
  status, incomplete reads, `seq` gaps and missing, rejected, unreadable,
  unscoped or partial sessions are shown. Server-sent events push status
  changes and new events of every factory, with `Last-Event-ID` replay. Start
  and stop are idempotent and clear a stale PID or lock; a logon task starts it
  without elevation. It holds no factory lock, writes no factory state and
  makes no external call. The built interface ships in `console/dist`. See
  `docs/dev/CONSOLE.md`. Requests another site makes the browser send are
  refused by `Origin` and `Sec-Fetch-Site`; task IDs are validated, must be
  in the status document and reach the CLI as one `-Name:value` argument. A
  changed `state.json` reads the status at most every 20 seconds, and readers
  of one factory share one reconciliation, killed after 2 minutes.
- Preserve the original direct GO across clean fast-forwards of development
  and production. Rebuild and rerun approved checks for up to three advances,
  including push races. Show the bases, commits, path overlap and approval
  decision in `factory inspect`.

- Add optional `autoPush` to the incident policy. After a verified automatic
  or manual installation, Factory can publish a clean source `main` containing
  only recorded repairs. It verifies the remote tip, records the outcome and
  registers the push for CI. A skipped or failed push leaves the incident
  resolved. The option defaults to off.

- Add `factory status --json [--all]`: one versioned, read-only JSON document
  for the current project or every factory on this machine, with scheduler
  health, state freshness, worker capacity, unfinished tasks with stage, age,
  waiting reason and owner, and operator and orchestrator items. It reuses the
  text status classification and attention events, scans the legacy runtime
  home too, takes no lock and reports a broken project as an error entry. See
  `docs/status-json.md`.

- Add an append-only NDJSON event log per factory under
  `<projectData>/events`. Every committed ledger change emits versioned events
  for task status transitions, questions asked and answered in pairs, manual
  and automatic GO, and worker session start and end. Events carry a
  per-project `seq` reserved in `state.json` (`eventSequence`), so a lost
  event is a visible gap; a malformed or restored counter never fails the
  write and continues after the log, so no number repeats; tasks that
  predate the log get one `task.baseline`. Each entry point pins its actor;
  orchestrators, the shared Codex app-server and the incident runner never
  inherit their launcher's. Only changed tasks are diffed, size rotation
  keeps order, lock-free readers return a consistent prefix or mark the
  result incomplete, and a log failure never fails a transition. See
  `docs/dev/FACTORY-EVENT-LOG.md`.

- Index every task attempt's orchestrator and worker sessions (Claude, Codex,
  Google) with their transcript paths in private project data. Backfill
  earlier tasks in bounded, resumable chunks from recorded events, requests
  and rotations, linking only what those records prove. Add the read-only
  `factory sessions <task-id> [--limit N] [--offset N]` JSON command and
  `Get-FactoryTaskConversation`: paged, ordered messages with stable anchors
  and summarized tool steps. Each transcript is streamed once per read with
  shared access, only from the Factory sessions, Claude projects and
  CODEX_HOME folders, and an orchestrator shared by several attempts keeps
  each attempt's own window. Missing transcripts are reported; Google
  orchestrator turns, which have no timestamps, are reported as unscoped. See
  `docs/dev/SESSION-INDEX.md`.

- Define the final `MY CALL` list once in `resources/my-call-policy.json`:
  access (sign-in and SSO, roles and permissions, offboarding), secrets and
  security configuration, money and sensitive data (billing, personnel data, exposed
  API or page fields), irreversible data changes (data-changing migrations,
  account deletion), changes to the Factory plugin itself and uncertainty.
  Earlier reviewer triggers outside these six no longer require it. A new
  `MY CALL` approval must carry categories, a plan, risks and a rollback, shown in
  `factory status` and `inspect`; older review records stay valid.
- Enable automatic GO per owning project only with a JSON `true`
  `orchestrator.autoGoApprovedReviews`; the default stays off and `MY CALL` is
  never automatic. A low-risk auto-GO task in production raises one
  `production-report` edge with a structured, redacted ticket report, confirmed
  idempotently through `factory source report`. Cleanup keeps the approval
  source and commit in `completedApproval`, so the report and the ROCK done
  event still see the auto-GO after the live approval is cleared. Internal
  hosts and URLs are redacted from the report. A legacy low-risk
  `humanCall` without `categories` stays valid, but `record-review` prints a
  notice that it will not auto-GO. A git failure while identifying the Factory
  plugin repository treats the project as the plugin instead of failing status.

- Add opt-in `factory init` profiles for generic, WordPress and Laravel
  projects, local handoff and team-owned PRs. Keep existing private
  configuration, legacy task modes and publication plan hashes unchanged.
- Import open GitHub Issues and their comments through gh. CI-only projects
  defer local suites and dependency installation to CI. Explicit local
  project checks can use the candidate-specific setup hook before handoff.

- Group changed files and highlight fixture paths in task inspection; ask
  workers and reviewers for a verified example when one exists.
- Add read-only recent Factory attention stats; retain approval source and
  review-to-GO timestamps in new completed archive rows without rewriting old history.

- Require PowerShell 7.6+ for all runtime entrypoints, hooks, child processes,
  scheduled actions and tests; remove the Windows PowerShell dependency.
  Preserve ISO date strings, old plan/approval identities and prerequisite
  fingerprints. Handle hidden ancestors without weakening reparse checks.
  Add native verified supersession for repairs covered by an installed change.

- Import the current working context of existing ROCKs without restarting their
  completed tasks. Preserve full sources and human holds, baseline native
  history and reconcile once per goal under the shared coordinator mutex.

- Hand Factory defects directly to a shared event-driven Codex repair queue.
  Deduplicate cross-project reports, bound attempts, preserve isolated evidence,
  independently run tests and return an immutable candidate for development
  review without installing it or changing application factories.
  Permit incident candidates to change the exact `factory`, `agents/worker.md`
  and `start-factory.ps1` paths while keeping controller and runtime paths protected.

- Let the shared ROCK coordinator publish through its existing Asana access
  after affected factories approve or correct the exact proposal. Native events
  replace an external chat publisher; fail-closed tool guards and actual readback
  protect claims, human instructions and duplicate delivery.
- Complete ordinary Asana `factory add` sources through the existing factory
  orchestrator after native done and matching publication evidence. Retain local
  worker communication and record an idempotent source completion receipt.

- Add native per-repository security gates and summary-only DONE reporting,
  escaped-defect metrics and a Monday 09:00 installer. Verify Taken claims,
  isolate default-board repo routing, start fresh on re-Ready, require recorded
  operator merge confirmation for each SHA, invalidate results after guarded amend,
  stop stalled workers, and redact credentials from copied worktree environments.

- Normalize JSON-backed timestamps before comparison or process-identity
  checks, so PowerShell 7 `DateTime` deserialization and non-US cultures cannot
  block publication CI or misclassify live scheduler, preview, and Codex
  processes. CI journal timestamps remain invariant ISO-8601 UTC across
  Windows PowerShell 5.1 and PowerShell 7.
- Default worker verification to targeted regression tests and relevant
  analyzers after safe sync; retain full local checks on native publication.
- Observe exact GitHub push SHAs asynchronously, expose CI separately in status,
  and report failures through the attention journal. Pending CI does not hold
  the test lane; known failures block new publications until a successful rerun
  or explicit audited `factory ci acknowledge` decision. Workflows are unchanged.

- Allow absent database variables in daemon-hosted workers while retaining
  ledger/foreign-database/task-ID checks. Ignore stale prompt pointers, require
  explicit database pins for visible PHP test commands, and report expected and
  actual values with process provenance on guard refusals.

- Restart registered Claude background orchestrators with native `respawn`
  instead of `--bg --resume`, which can fork their conversations. Require saved
  history before respawning, wait through transient startup UUIDs, and recover
  uncertain respawns without launching another process.
- Start normal Claude orchestrators in the background and attach in the same
  terminal, so Agent View navigation does not migrate a foreground session or
  stop its monitors. Verify the native conversation UUID before attachment;
  retain a launch receipt for uncertain outcomes instead of creating duplicates.
- Recognize numbered Claude orchestrators and their saved UUID when attaching
  or restarting. Recover newer copies instead of resuming obsolete history,
  and remove superseded completed Agent View rows without deleting transcripts.
- Hardened parallel execution: unparseable Composer fingerprints fall back to
  installation; test leases require a durable explicit owner and never reclaim
  before TTL; worker environments are task-scoped and mismatches fail closed.
  Verified publication cleanup stops resident sessions and retains a cleanup-only
  recovery state on failure. Malformed result envelopes include a bounded preview
  and request report correction without discarding work or bypassing validation.
- Added file-first local intake: `factory new <file> [title]` snapshots a UTF-8
  specification verbatim and defaults its title to the filename stem. An
  optional short title overrides it; inline text, blank workers, and `--auto`
  remain supported. Invalid file input leaves the task queue unchanged.
- Treat Claude sessions with a reported PID as resident even when their turn
  state is `done`. `factory start` attaches the existing orchestrator, while
  `factory restart` stops it before resuming the saved conversation with the
  updated executable; a failed stop prevents the resume.
- Made a matching task commit and validated worker result authoritative over a
  resident Claude worker row. Such tasks now release their coding slot, appear
  as ready for review, and permit review or explicit session release, while
  live interactive and unvalidated workers remain protected.
- Made scheduler child calls use atomic result/error files instead of redirected
  parent pipes, so detached Codex descendants cannot hold a tick open and one
  cycle can fill every free coding slot. Sanctioned sync now resolves a
  verified real Git executable after lease/worktree validation while the worker
  Git shim continues to deny direct rebase. Failed rework launches retain their
  validated commit, result, worktree, and undelivered instructions for a narrow
  `factory retry` recovery; ordinary validated failures remain non-retryable.
- Added a durable, revisioned Codex attention bridge over the Factory-managed
  shared app-server. New AI-actionable edges create one continuation turn and
  persist acknowledgement across restarts; human GO decisions stay manual by
  default, with explicit private `orchestrator.autoGoApprovedReviews` opt-in.
  `factory wait --cursor <revision>` exposes the same edge journal to stateless
  consumers without replaying acknowledged default waits.
- Split status/doctor diagnostics into scheduler health, native runnable work,
  AI actions, human decisions, and blocked task reasons. Added an optional
  per-repository isolated-test setup hook whose attested WordPress root, config,
  exact candidate code path, and restricted environment are validated and
  applied to integration/release commands; shared-checkout attestations fail
  closed.
- Replaced the Codex orchestrator's one-shot app-server/direct-resume split
  with one persistent loopback app-server per Factory runtime home. Terminal
  orchestrators now attach through `codex --remote`, Remote is enabled on the
  same server for phone access, legacy app-backed identities upgrade in place,
  and PID/start-time records prevent accidental process reuse. Added `factory
  agents` plus explicit `factory codex-server status|start|stop|restart`
  lifecycle commands and WebSocket-backed integration coverage.
- Kept the native scheduler alive when its loop-state or heartbeat bookkeeping
  cannot acquire the project state mutex: skipped telemetry is logged as a
  transient `loop-error`, backoff continues, and the next successful tick
  persists the pending failure. Task cleanup now claims an explicit `cleaning`
  state under a short lock, performs session/database/Git/filesystem work
  unlocked, and briefly re-locks to record a complete or partial result.
  Interrupted cleanup attempts can be resumed without republishing.
- Added development-only publication: an empty `productionBranch` now makes
  review, direct approval, integration, verification, and cleanup operate only
  on the configured development branch, without fetching or pushing a
  production ref or touching the release worktree.
- Removed runtime migration's dependency on the ambient `Get-FileHash` cmdlet;
  copy verification now uses Factory's module-independent SHA-256 helper.
  Config migration also preserves missing JSON array defaults as arrays under
  Windows PowerShell 5.1 instead of serializing them as `{ value, Count }`.
- Made the Codex orchestrator app-backed and remotely visible. `factory start
  -Agent codex` creates a named, project-rooted task through the experimental
  app-server protocol, exposes it in Codex Desktop and connected phone clients,
  persists and validates its exact thread identity before later resumes,
  migrates a legacy standalone identity once, and archives a partially created
  thread when bootstrap fails instead of persisting a broken replacement.
- Added `factory restart` for update-safe orchestrator replacement. It finds
  the current repository's Claude orchestrator without an operator-supplied
  Agent View ID, stops only matching background rows, resumes the exact stored
  conversation with the current CLI executable, and leaves scheduler, workers,
  tasks, worktrees, and previews intact. Stored terminal rows are no longer
  selected for reattachment.
- Move fresh factory runtime outside Git worktrees by default while preserving
  automatic legacy discovery; add guarded, SHA-256-verified `factory runtime
  migrate`, placement diagnostics, repository cleanup instructions, scoped
  cleanup path guards, and state-mutex owner/slow-hold telemetry.
- Recover scheduler display after transient tick failures, avoid treating a live
  retrying scheduler as dead, distinguish AI `REVIEW` from human `GO` in status
  and native waits, reclaim a test lane immediately when its holder processes
  are proven dead, and persist removal of phantom waiter PIDs.
- Added launch-liveness recovery and a native operator signal. Sessionless
  `starting`/`planning` tasks no longer consume worker capacity, launches carry
  ownership timestamps and fail after a configurable timeout, and native
  `retry` can requeue an abandoned launch. `factory wait` blocks on atomic state
  until a real operator action is ready, while a live worker that has just
  produced an `awaiting-review` result remains in `WAITING`. Scheduler failures
  now retain their detection time and status prints the exact recovery command.
  Enqueue wakes the scheduler asynchronously, and synchronization keeps Git,
  dependency, and validation work outside the global state mutex.
- Made the serialized test lease culture-safe and fail-closed: round-trip UTC
  timestamps no longer turn into locale-dependent dates, unreadable heartbeats
  are never reclaimed, a live holder PID prevents reclaim, and heartbeat PID,
  progress, and failure logs are visible to status and doctor. Worktree create,
  reset, merge, and sync operations now install changed Composer/npm locks in
  place while skipping matching installs and refusing batch mutation beneath a
  live worker. Configured check commands run verbatim; inferred Laravel suites
  use an explicit 1–5 process bound. Sync preparation is pinned to the fetched
  development SHA and re-rebases when it moves. Runtime-blocked workers are
  visible immediately and time out of coding capacity with an actionable
  reason.
- Made worker envelope capture deterministic: the first standalone result or
  plan marker wins, nested JSON braces are parsed correctly, and malformed
  marker JSON reaches the task error. Completed tasks now derive authoritative
  changed paths from the validated commit; worker-reported differences are
  retained as bounded missing/extra diagnostics instead of rejecting clean
  commits, including rename commits.
- Added `factory rotate` for safe orchestrator context rollover. It creates a
  deterministic private handoff, preserves all durable Factory work and the
  previous resumable session, and makes the next normal Claude or Codex start
  activate a fresh conversation; `status` and `cancel` manage pending rotation.
- Replaced opaque pipeline merge subjects containing transient worktree refs and
  raw SHAs with task-aware development/production messages. Connector merges
  retain the originally supplied URL, local merges use source identity without
  exposing `factory://`, production names what it promotes, and UTF-8 message
  files preserve non-ASCII titles under Windows PowerShell 5.1.
- Separated scheduler process control from factory permission: `stop`/`start`
  now preserve `active` and `paused`, while `pause`/`resume` own suspension.
  Starting into an explicit pause returns a warning, and scheduler/status views
  mark paused runnable work as actionable instead of healthy idle.
- Made the native scheduler observable during long work: status now reports the
  active operation, task, start time, and refreshed heartbeat; start/resume
  refuse duplicate ownership; JSONL tick and error logs record normal and fatal
  exits; doctor and status surface failed schedulers with runnable work. Pipeline
  test records now preserve the exact command and exit code, keep only a bounded
  ANSI-free diagnostic tail in state, and link to the full output beside the
  task event artifacts.
- Made rework deliverable by closing the old worker, queuing a fresh attempt,
  and embedding review findings plus the retained commit in its durable prompt.
  Reconciliation now marks vanished sessions stopped without falsifying
  `lastSeenAt`, preserves operator/artifact-owned states, and exposes explicit
  stale-session `release` recovery. Conflicting syncs can adopt a manually
  resolved clean one-commit HEAD; optional sync-report fields are StrictMode
  safe. The worker Git guard allows read-only `merge-*`, cherry-pick, and revert
  while naming blocked mutating commands. Cleanup is now a separate retryable
  post-publication stage, JSON replacement is atomic with read retries, and
  preview stop verifies all worktree-referencing process trees are gone.
- Prepared both immutable publication candidates before pushing and now run
  their integration and release check sets concurrently in separate processes
  and isolated test databases. The scheduler still re-fetches reviewed bases,
  pushes the exact tested development and production candidates sequentially
  without force, and verifies both remotes. Existing schedulers hot-load this
  pipeline for each approved task, so no factory restart is required.
- Invalidated immutable publication plans after an integration or production
  failure. Status now directs the operator to a fresh review, while ordinary
  `go`, `go --direct`, and the integrator reject stale failed plans. Recording
  the replacement review clears the active failure marker; the diagnosis stays
  visible until that explicit replacement. Native `go` output now states that
  publication is asynchronous and prints the exact `factory inspect`
  monitoring command.
- Added side-effect-free publication readiness checks for direct approval.
  Status now advertises `go --direct` only when the task and private
  publication settings are ready, the command fails early with concise
  actionable blockers, and `factory doctor` reports publication readiness as
  a non-fatal warning when automatic push, promotion, or trusted checks are
  unavailable.
- Made local worker sessions recognizable in Agent View. Their display names
  now use the task's stable eight-character nonce plus the operator-supplied
  title, omit the timestamp and redundant filesystem artifact hash, preserve
  Unicode letters, and keep the 64-character limit. Orchestrator skills must
  pass `factory new` text verbatim and reject an unexpected `Untitled local
  task` handoff.
- Made `-Agent` select the complete Factory runtime: `factory start` defaults
  to Claude for both orchestrator and new workers, while `factory start -Agent
  codex` bootstraps or resumes a dedicated Codex orchestrator and uses Codex for
  new workers. Claude and Codex keep separate private conversation identities,
  share the per-project single-orchestrator lock, and use one canonical Factory
  protocol through a linked user-level Codex skill without target-repository
  files. Codex accepts `factory review <id>` and other natural Factory commands;
  `$factory` is not an operator command.
- Added an extensionless Bash-compatible `factory` launcher so Claude Code's
  `!factory ...` direct shell commands reach the native PowerShell CLI instead
  of failing with `factory: command not found`.
- Added native single-active browser preview with `factory preview <task-id>`.
  It runs configurable Laravel and Vite processes from the exact worker
  worktree on loopback-only dynamic ports, opens or reuses the URL, switches
  tasks by stopping the previous process trees, records PID/start-time/log
  identity, safely reuses matching dependencies, and cleans Vite/dependency
  artifacts on stop. Approval, rejection, task/project cleanup, purge, and
  factory stop now shut preview down before integration or removal.
- Added the initial private per-project worker runtime selection with `factory
  start -Agent claude|codex`. Codex workers use the
  supported `codex exec --json` session contract, isolated worktrees and test
  databases, PID-aware reconciliation, a prohibited-operation Git proxy,
  capture-aware interactive resume, doctor/status visibility, and guarded
  archive/delete lifecycle handling. Codex threads remain outside Claude Agent
  View and can be browsed with `codex resume --all --include-non-interactive`.
- Added native `factory go <task-id> --direct` for explicit operator approval
  without a separate AI code-review turn. Direct approval records an audited
  mode while preserving exact-SHA, clean-worktree, current-base, worker-check,
  trusted-command, immutable-plan, isolated-test, and no-force push
  safeguards. It refuses to override known `changes-required` or `blocked`
  reviews.
- Added native `factory new [--auto] [text]` intake for operator-authored work.
  It creates collision-safe `local:...` tasks without Asana, AI normalization,
  or an intermediate JSON file; empty interactive tasks wait for instructions
  in their worker conversation, while `--auto` requires a concrete brief.
  Status output identifies the local source without exposing its internal URI.
- Added a source-neutral native intake boundary. Asana is now read-only from
  the orchestrator: AI fills a versioned normalized envelope, while native code
  validates identity and content, deduplicates under the state lock, atomically
  inserts tasks, and wakes the scheduler. Added `factory add --file
  <task.json>`, state v6 source migration, synthetic intake coverage, and
  operator documentation for future adapters.
- Added a formal exact-SHA review contract and native `factory go` publication
  pipeline. Reviews now pin both remote bases, trusted integration/release
  commands, and a plan hash; the native scheduler prepares both candidates,
  checks them concurrently, pushes development and production sequentially
  without force, verifies reachability, and runs guarded cleanup without an AI
  integration turn.
- Replaced recurring AI cron polling with one hidden native PowerShell scheduler
  per repository. It reconciles workers, fills capacity, records heartbeat and
  bounded backoff, starts with the orchestrator, and sleeps without model calls.
  Added unified
  `factory start`, `paths`, `config`, scheduler/control, and guarded project
  `purge` commands over the compatibility `.ps1` implementations.
- Preserved UTF-8 across Windows PowerShell 5.1 hook stdin and redirected
  Claude CLI output, added safe display-only repair for legacy CP437 mojibake,
  and stopped review cards from presenting stale plan questions as reasons.
- Added a native `factory` PowerShell CLI for deterministic reads plus `hold`,
  confirmed `reject`, safe `cleanup`, and concurrency changes, including direct
  `!factory ...` use from the orchestrator and continuous-tree output. Contextual
  Tab completion now exposes canonical commands and saved task IDs, while
  `factory completion` diagnoses or enables PSReadLine menu completion without
  editing the user's profile.
- Added opt-in PostgreSQL test-database isolation: every worker task receives a
  deterministic private database through its process environment, integration
  and release commands have separate databases, and final cleanup/rejection
  drops worker databases only after their sessions stop.
- Removed every completed attempt of a closed task from Agent View during
  `answer`, `reject`, and `cleanup`; fallback-launch strays are now removed
  immediately. Cleanup verifies live processes are gone before touching their
  worktrees, preserves JSONL transcripts, and reports per-ID `claude rm`
  failures without rolling back `done` state.
- Reused one exact per-repository orchestrator conversation across repeated
  startup, attaching its Agent View row or resuming its stored UUID, with
  explicit `-New` replacement semantics.
- Required `/factory status` task nodes and completed history to show both the
  untruncated task title and full canonical source URL.
- Removed completed worker sessions from Claude Agent View after successful
  `/factory cleanup`, with non-destructive warning behavior if session removal
  is unavailable.
- Added version-scoped inline-agent and additive system-prompt-file fallbacks
  for Claude Code releases that cannot resolve agents with `--bg --agent`,
  including verified stray-session shutdown, positive Agent View confirmation,
  per-path capability caching, and audited frontmatter deviations.
- Added PowerShell 5.1-safe native argument quoting and replaced `Get-FileHash`
  with .NET SHA-256 so worker launch is independent of ambient `PSModulePath`.
- Extended `/factory doctor` with PowerShell and worker-resolution diagnostics,
  and made the worker Git guard fail closed when its safety payload cannot be
  parsed.
- Changed `/factory reject` into a confirmed final discard that stops the
  worker, removes its worktree, branch, and private runtime metadata, and
  forgets the task; added `--yes` and artifact-preserving `--keep` modes.
- Redesigned `/factory status` as one continuous Unicode workflow tree with
  exact next commands, state filters, explicit session availability, hold
  reasons, and completed history collapsed by default.
- Persisted each full worker launch prompt as a private UTF-8 runtime file and
  replaced the native command-line payload with a short file pointer.
- Hardened session reconciliation against stale same-name Agent View rows and
  made launch record the authoritative full session UUID when available.
- Added recoverable machine-held sessions, `/factory answer`, and an idempotent
  durable decisions file for relaunching retained worker worktrees.
- Made missing `factory:worker` agent warnings fail closed instead of silently
  running the default template.
- Hardened cleanup so junctions and other reparse points are unlinked without
  traversing external targets.

- Added `/factory help [command]` with compact grouped guidance and per-command
  details, and replaced the overflowing slash-command argument hint with the
  short `help | <command>` form.
- Added `/factory sync <task-id>` to rebase one validated task commit onto the
  latest configured development branch in its existing worker worktree, rerun
  checks, and record a new reviewable SHA without creating a preview worktree.
- Added the recoverable `syncing` state so interrupted validation cannot be approved.
- Added `/factory cleanup <task-id>` for verified removal of completed worker
  worktrees and local branches, including Windows long-path residue handling.
- Added `/factory add [--auto] <URLs>` as an explicit compatibility alias for
  adding tasks; bare URLs remain an automatic-start compatibility form.
- Added the per-repository `conversationLanguage` setting for orchestrator,
  scheduler, and newly launched worker conversations while keeping code, logs,
  commands, source quotations, and project documentation unchanged.
- Named the lead Claude Code session `Claude Factory Orchestrator` so it is easy
  to find in session and resume lists.
- Renamed the product and internal plugin namespace from Asana Factory to Claude Factory.
- Fixed Claude Code 2.1.218 background launches by ignoring benign stderr warnings,
  removing the unsupported `--bg --session-id` combination, and reconciling the
  current `sessionId/status/name/cwd` agent schema.
- Made `-Repository` optional; `start-factory` now defaults to the current directory.
- Exposed the public command as `/factory` through a bundled standalone skill loaded
  by `start-factory.ps1`; no personal or target-repository files are installed.
- Renamed internal components to `factory:worker` and `/factory:tick`.
- Kept Asana as the current intake adapter pending the source-adapter redesign.

## 3.0.0

- Replaced one-shot worker subagents with first-class Claude Code background
  sessions that can be opened, interrupted, and continued through Agent View or
  `claude attach`.
- Added interactive `start` and autonomous `start --auto` modes.
- Added a read-only planning gate for interactive starts.
- Added dynamic per-repository concurrency changes without stopping live
  workers.
- Added background session IDs, full session UUIDs, transcript persistence,
  Stop-hook event capture, and Git-backed result reconciliation.
- Added explicit `awaiting-review` and immutable-SHA `go` approval. Unapproved
  worker results are never integrated.
- Added `chat`, `transcript`, `review`, `hold`, `rework`, and `reject` workflows.
- Silenced review-only queues by removing the recurring scheduler until new
  work or approval reactivates it.
- Added launcher support for `-Resume`, `-Continue`, and `-Model`.
- Added `/asana:factory doctor` diagnostics for CLI, plugin, Git, runtime, Agent View, locks, scheduler, and Asana connectivity.
- Added a per-repository launcher lock that prevents two factory lead sessions.
- Added schema migration from v2 private runtime files without overwriting
  repository-specific configuration.

## 2.1.0

- Shortened the plugin namespace from `/asana-factory:*` to `/asana:*`.
- The primary command is now `/asana:factory`.
- Expanded the English README with exact behavior and safety notes for
  `start-factory.ps1` and `cleanup-project.ps1`.
- Renamed the distributable package folder to `claude-asana-plugin`.

## 2.0.0

- Repackaged the factory as a self-contained Claude Code plugin.
- Removed all installation into target repository `.claude` directories.
- Added session-only loading through `--plugin-dir`.
- Added external sibling worktree placement.
- Added private per-repository runtime state and configuration.
- Added safe runtime cleanup tooling.
- Namespaced commands as `/asana:factory` and `/asana:factory-tick`.

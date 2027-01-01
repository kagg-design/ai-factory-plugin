# Project configuration

Factory keeps one private `config.json` per repository. In a new clone run
`factory init` first. For an existing project use `factory paths` to locate
the selected file or `factory config edit` to open it.
The normal location is `%LOCALAPPDATA%\ClaudeFactory\projects\<project-key>`;
older projects may still use `<plugin>\runtime\projects\<project-key>`. When
both exist, the AppData project takes precedence. Do not put this file, IDs,
paths, or credentials in an application repository.

## Project profiles

Use `factory init` before running other commands in a new clone. A bare
invocation in a terminal asks for a base, delivery method, checks and an
optional independent reviewer. Press Enter to keep a proposed value. Select
trusted checks by number, separated by commas, or enter your own command.
Redirected input previews the plan unless `--yes` is supplied. `--dry-run`
never writes settings, even with `--yes`. Existing configurations are left
alone, including settings created by `factory start` or `factory paths`. Use
`factory config edit` to change those.

```powershell
factory init --profile wordpress --mode pr-only --ci-only --base main --yes
factory init --profile wordpress --mode pr-only --ci-only --install --yes
factory init --profile generic --mode local --check "npm test"
factory init --profile laravel --mode direct --install --check "php artisan test"
```

These are alternative setups for separate projects. Detection reads tracked
files at the selected remote branch (up to 512 KiB per manifest or guide),
checks WordPress plugin headers and Laravel dependencies, and inspects
Composer/npm scripts, test files, setup files, recent Git history and up to
20 workflow files. README, CONTRIBUTING and AGENTS references help rank
suggestions. `--github` additionally reads recent merged PR targets via `gh`.
Fetch the base first. The default comes from origin/HEAD, then common remote
branches. Override the suggestion with `--base`. Only the Laravel profile
enables browser preview. New profiles start without IDE integration, copied
environment files or automatic dependency installation. `--install` explicitly
enables lockfile-based Composer and npm installation.

The first example stores the following private overrides, plus detected
repository identity and worker instructions.

```json
{
  "projectProfile": {
    "version": 1,
    "stack": "wordpress",
    "verification": "ci",
    "dependencies": "none",
    "checks": []
  },
  "developmentBranch": "main",
  "publication": { "mode": "pr-only" },
  "preview": { "enabled": false },
  "ide": { "phpstormWorktreeProject": false },
  "copyIgnoredFiles": []
}
```

* `local` retains a reviewed branch in `local-ready`. Inspect the task to
  find its exact commit and worktree. There is no GO or push.
* `pr-only` pushes the worker branch and opens or updates the PR on an
  approved review. `pr-checks` waits for CI independently of merge approvals.
  `pr-ready` hands the checked PR to the team. `pr-failed` reports a failure,
  changed identity, unreadable checks or timeout. Use `factory pr ID` to
  refresh after a rerun. No automatic rework, merge, issue closure or
  cleanup occurs on this route. Review and rework remain available through
  the orchestrator. Neither manual nor automatic GO can promote a handoff.
* `pr-merge` selects the established `pr` mode and preserves its review,
  GO, CI and merge gates. Both PR modes use GitHub checks. Configure named
  checks via `publication.developmentChecks`. With an empty list, Factory waits
  for all reported checks to finish without failures and requires a successful
  `pull_request` check. If no such workflow is reported, `pr-only` also accepts
  a successful push or external CI check on the PR. This never grants a merge.
* `direct` requires one or more explicit `--check` commands and enables
  development publication after GO. These commands initialize
  `integrationTestCommands`. Installation alone cannot satisfy that gate.
  Production remains disabled. No mode is changed on previously queued tasks.

With `verification: "targeted"`, optional `checks` run from the exact clean
worker checkout via `scripts/project-checks.ps1`. Only enter trusted commands.
They run in PowerShell, can execute worktree code, and must exit nonzero on
failure. The runner is available to the worker after sync, verifies the
rebased checkout on sync finalization and repeats the checks before recording
an approved review. An enabled `isolatedTestSetup` can prepare a local WordPress
fixture for `worker`, `sync` and `review` with the same attestation as
[publication candidates](../../README.md#candidate-specific-wordpress-test-setup).
The hook owns fixture provisioning and lifetime. CI-only verification skips
these local suites and reports their deferral separately from the diff check.

### Pre-push hook check

Git runs the repository's `pre-push` hook when Factory opens a PR, after coding
and review. A tool that exists only in the main checkout is missing in the
worker worktree, and the push fails. For `pr-only` and `pr-merge`, Factory
reports this earlier:

* `factory init` describes the hook in the open checkout, also with `--dry-run`.
* `factory doctor` shows `prePushHook` for the main checkout and
  `prePushHook:<task-id>` for each unfinished PR task with a worktree.
* Worker launch checks the prepared worktree, prints a finding and saves it for
  `factory inspect`. The worker prompt gets only the number of findings. The
  saved text is not refreshed later; use `factory doctor` for that.

The check never stops setup, doctor or a launch. An internal error is reported
as unverified.

Git resolves the hook path, including an absolute or relative `core.hooksPath`.

| Result | Meaning |
| --- | --- |
| None active | Git finds no hook, or the hook starts with `exit 0`. A tracked hook that Git does not select is mentioned. |
| Missing | The hook calls a tool that is not in the checkout or on `PATH`, or refers to an absent `pre-push` file. |
| Unverified | Factory cannot tell what the hook needs. Check it by hand. |
| Found | Every recognized tool is present. Other commands were not checked. |

To fix a missing tool, set `projectProfile.dependencies` to `auto` for
lockfile-based installs. A CI-only project can do this too, or use
`--ci-only --install` in a new setup. It then installs without scripts by
default, see [Packages for Git hooks](#packages-for-git-hooks-in-worker-worktrees).
You can also list `node_modules` or `vendor` in `copyIgnoredFiles`, or prepare
the worker worktree yourself before review.

The check only reads files. It never runs a hook, installs packages, changes Git
settings or pushes. Its limits:

* It recognizes common Node and PHP tools, explicit `node_modules/.bin` and
  `vendor/bin` paths, and scripts named in `package.json` or `composer.json`.
* Git does not add `node_modules/.bin` or `vendor/bin` to a hook's `PATH`. A tool
  that is only there satisfies a package script, `npx --no-install` or an explicit
  path. A bare name in a hook file stays unverified.
* It follows literal references to other `pre-push` files in the same checkout,
  not other scripts.
* A hook over 64 KiB is unverified. So is one with a line over 2,000 characters,
  more than 20 referenced scripts, more than 20 tools or too many commands.
  `package.json` and `composer.json` are read up to 512 KiB, not through a symlink.
* Lists show at most three names. Unusual file names are only counted.
* A hook that changes `PATH` or directory, sources a script or tests for its
  tools is unverified. So is a hook that is not a shell script.
* `PATH` can differ between this check and the later push.
* Hooks defined only through Git's `hook.<name>.*` settings are not detected.

### Packages for Git hooks in worker worktrees

`verification` decides where project tests run. `dependencies` decides whether
Factory may install packages. They are independent. `--ci-only` alone keeps
`dependencies` at `none` and starts neither Composer nor npm. Add `--install`
when a Git hook needs packages, for example `node_modules/.bin/run-s`.

```powershell
factory init --mode pr-only --ci-only --install --dry-run
```

For an existing project, set `projectProfile.dependencies` to `auto` with
`factory config edit`. Project tests still run only on GitHub, and `checks`
must stay empty. A failing hook still stops the commit or push.

**CI-only projects install without scripts and plugins.** Factory runs
`npm ci --ignore-scripts` and `composer install --no-interaction --no-progress
--no-scripts --no-plugins`. Creation, rework and sync install from the worker's
own branch, in Factory's process with your user permissions and outside the
permission mode of the worker. A task could otherwise run code there. For these
installs Factory also:

* overrides the `git` and `script-shell` settings of `.npmrc`
* refuses npm packages from Git. For some of them npm starts a second
  installation that runs scripts despite `--ignore-scripts`. Factory checks the
  lock file and the `package.json` of the project and of each workspace, and sets
  `allow-git` to `none` for npm versions that know it. Archive addresses such as
  `https://github.com/example/demo/archive/v1.tar.gz` are allowed. An older npm can
  still find a Git package in the `npm-shrinkwrap.json` inside a dependency. Without
  `installScripts`, its scripts then fail with an error that names
  `factory-install-scripts-disabled`.
* refuses an npm installation when the task adds, changes or removes `.npmrc`,
  `.yarnrc` or `.yarnrc.yml` in the project root, and a Composer installation when
  it does so with `auth.json`. Such a file can, for example, send your registry
  token through another proxy.

The last two rules also apply with `installScripts`. The
[operator steps](#install-scripts-changed-by-a-task) are the same for both.

These rules cover how npm and Composer start code. They are not a sandbox: the
package managers still download what the lock files name and write it with your
user permissions.

Some packages stay incomplete without that code:

* npm packages that download or compile files in `postinstall`, for example
  browsers and native modules.
* Hook managers that create their files in `prepare`, such as Husky 9. They are
  not set up. Git then finds no hook in the worktree and runs none, without an error.
* Tools that a Composer plugin registers, such as a PHP_CodeSniffer standard.
  They are not set up either. `composer/installers` does not move WordPress
  plugins to `installer-paths`.

**Turning scripts on.** Set `projectProfile.installScripts` to `true` with
`factory config edit`, or add `--install-scripts` to a new setup:

```powershell
factory init --mode pr-only --ci-only --install --install-scripts --dry-run
```

`npm ci` and `composer install` then execute package lifecycle scripts and
Composer plugins with your user permissions. A script such as `prepare` can also
change Git settings shared by all worktrees. Do this only if you trust the
repository, its lock files and the tasks you give to workers. Factory refuses
[install scripts changed by a task](#install-scripts-changed-by-a-task), but that
check is not a sandbox. Existing worktrees install again at the next launch or
sync. Projects with targeted checks or without a profile always run scripts and
ignore this setting.

Both checks of task changes, of install scripts and of settings files such as
`.npmrc`, need the development base of a task. Two scripts install without it and
skip them:

* `create-worktree.ps1`, the worktree hook of Claude Code, creates a new branch
  from the development branch. It contains no task changes yet.
* `integrate-task.ps1` prepares the integration and release candidates after GO.
  They contain approved commits only.

Factory installs when it creates a worker worktree and after each sync. An
unchanged lock file reuses the installed packages. So does a changed one when
Composer's `installed.json` or npm's `node_modules/.package-lock.json` already
matches it. After a failed installation Factory always installs again.

Factory starts Composer and npm from your `PATH`. It ignores relative `PATH`
entries and files such as `npm.cmd` in the worktree. In every mode, not only for
CI-only projects, the [installation environment](#environment-of-an-installation)
is fixed. The rules for destinations:

* Composer uses `config.vendor-dir` and `config.bin-dir` from `composer.json`.
  Both must be literal directories inside the project, such as `.vendor`.
  Absolute paths, `..`, `~` and variables are refused. The environment variables
  `COMPOSER_VENDOR_DIR` and `COMPOSER_BIN_DIR` are ignored.
* npm uses `node_modules` in the worktree and in each workspace.
* Factory never installs through a link. If `node_modules` or the vendor
  directory is a junction, for example from a running preview, it stops before
  writing. Remove the link itself, not its target, and retry. Packages behind
  the link that match the lock file need no installation and stay usable with
  targeted checks or without a profile.
* The path checks do not cover what a script or plugin writes.

CI-only installation is also strict about the following. Projects with targeted
checks or without a profile keep their previous behavior in these cases.

* Declared packages need a committed `composer.lock` or `package-lock.json`.
  PHP and extension requirements alone do not. Yarn and pnpm are not supported.
  When `npm-shrinkwrap.json` exists, it replaces `package-lock.json` in all
  checks, as in npm.
* Links inside the installed packages must stay in the same worktree. This
  refuses local packages from a folder outside the project.
* Every package path and link target in the npm lock file, and every package name
  in `composer.lock`, must stay inside the project.
* With `installScripts`, `extra.installer-paths` and `extra.wordpress-install-dir`
  in `composer.json` must be directories inside the project. The placeholders
  `{$name}`, `{$vendor}` and `{$type}` are allowed. The link rules apply to these
  directories too. Without plugins Composer does not use them.

Factory checks no other destination. One example is the npm `cache` directory
from `.npmrc`. With `installScripts` there are more: the default directories of
Composer installers without `installer-paths`, `installer-name` and `target-dir`
of a package in a `composer.lock` that the task edits, and files that a plugin or
a lifecycle script writes.

#### Environment of an installation

npm replaces `${NAME}` in `.npmrc` with an environment variable, and a task can
change that file. Composer and npm therefore receive only these variables, in
every mode:

* System: `SystemRoot`, `SystemDrive`, `windir`, `ComSpec`, `PATHEXT`, `OS`,
  `TEMP`, `TMP`, `NUMBER_OF_PROCESSORS`, `PROCESSOR_ARCHITECTURE`,
  `PROCESSOR_ARCHITEW6432`, `ProgramData`, `ALLUSERSPROFILE`, `ProgramFiles`,
  `ProgramFiles(x86)`, `ProgramW6432`, `CommonProgramFiles`,
  `CommonProgramFiles(x86)`, `CommonProgramW6432`, and `PATH` without relative entries
* User: `USERPROFILE`, `HOME`, `HOMEDRIVE`, `HOMEPATH`, `USERNAME`, `APPDATA`, `LOCALAPPDATA`
* Tools: `COMPOSER_HOME`, `COMPOSER_CACHE_DIR`, `PHPRC`, `PHP_INI_SCAN_DIR`,
  `NODE_EXTRA_CA_CERTS`, `SSL_CERT_FILE`, `SSL_CERT_DIR`
* Network: `HTTP_PROXY`, `HTTPS_PROXY` and `NO_PROXY`, unless the value contains `@`,
  as in an address with a password

Everything else is removed, including `GH_TOKEN`, `NPM_TOKEN`, `COMPOSER_AUTH`,
`NODE_OPTIONS`, `SSH_AUTH_SOCK` and all `npm_config_*` variables. Keep the
credentials of a private registry in your user `.npmrc` or in `auth.json` in the
Composer home directory. Install scripts and Composer plugins receive the same variables.

**Passing further variables on.** Earlier versions passed the complete environment
of Factory to Composer and npm. If an installation now fails or behaves differently
because it needs another variable, name it in `installEnvironment` with
`factory config edit`. The setting is private and works in every mode, also without
a `projectProfile`:

```json
{
  "installEnvironment": ["NPM_TOKEN", "PUPPETEER_SKIP_DOWNLOAD"]
}
```

Typical names are `NPM_TOKEN`, `COMPOSER_AUTH`, one `npm_config_*` setting,
`HTTPS_PROXY` for a proxy address with a password, `SSH_AUTH_SOCK` or `GIT_SSH` for
private repositories, and switches of a package such as `PUPPETEER_SKIP_DOWNLOAD`.

* List names only. Values and wildcards are refused. Factory reads the value from
  its own environment, so set the variable before you start Factory.
  `factory doctor` shows the listed names and those that are not set.
* Install scripts, Composer plugins and every `.npmrc` that applies can read a
  listed variable. Projects with targeted checks or without a profile do not check
  what a task changes in `.npmrc` or in install scripts. List a token there only if you
  trust the tasks with it, and prefer a token that can only read packages.
* Factory refuses names that it controls: `PATH`, `NODE_OPTIONS`,
  `NoDefaultCurrentDirectoryInExePath`, `COREPACK_ENV_FILE`, `COMPOSER`,
  `COMPOSER_VENDOR_DIR`, `COMPOSER_BIN_DIR`, and `npm_config_` with `prefix`,
  `node_options`, `ignore_scripts`, `allow_git`, `script_shell` or `git`. An invalid list
  stops every installation. Your own `npm_config_prefix` is honored without an entry.

Factory then sets these values, which override every `.npmrc`:

* `npm_config_prefix`: your global npm prefix. Factory reads it with `npm prefix
  --global` in the Windows system directory and honors your own
  `npm_config_prefix`. On Windows, npm starts the copy of npm below this prefix, so
  a project could otherwise replace npm itself.
* `npm_config_node_options`: `--no-deprecation`. A `node-options` setting of the
  project has no effect during an installation.
* `COREPACK_ENV_FILE`: `0`. Corepack ignores `.corepack.env`.
* `NoDefaultCurrentDirectoryInExePath`: `1`.

#### Install scripts changed by a task

With CI-only verification, Factory compares the task with its development base
before an installation. It refuses to run npm when the task adds, changes or
removes `.npmrc`, `.yarnrc` or `.yarnrc.yml` in the project root, and to run
Composer when it does so with `auth.json`.

If `copyIgnoredFiles` lists one of these files, Factory compares the worktree file
with the file in the main checkout instead. This depends only on your private
configuration, not on the ignore rules or the base. The two must be identical
and separate files. Factory refuses the installation in these cases:

* The copy or the source was changed or removed. Review both files and copy the
  right one over the other, then retry.
* The copy or the source is a hard link, symbolic link or junction. An edit through
  a link changes both files. Review the file in the main checkout, because it may
  have changed. Replace the link with a regular file, then retry. A settings file
  that your dotfiles manager links into the main checkout needs a regular file too.
* Git tracks the file and the main checkout has another version. Remove it from
  `copyIgnoredFiles`.

With `installScripts`, it also refuses to install when the task adds or changes:

* `scripts` in `composer.json`, `package.json` or the `package.json` of a workspace
* `config.allow-plugins` in `composer.json`, including its removal
* a Composer plugin in `composer.lock`, or a `plugin-api-version` below 2.2.0
  or not of the form `2.6.0`.
  Without plugin rules, Composer allows every plugin for such a lock file.
* an npm package marked with `hasInstallScript` in the npm lock file

Changes that came from the development branch are accepted. The check reads these
declarations only. It is not a sandbox. An unchanged script can call a file that
the task changed, and a lock file can omit the npm mark.

To accept such a change, or to install an npm package from Git, review it first. Then:

1. Set `projectProfile.dependencies` to `none` with `factory config edit`.
2. Repeat the sync or launch that was refused.
3. In its worktree, delete the vendor directory if Composer was refused. Run the
   command named in the error yourself. For a package from Git, run `npm ci`, with
   `--ignore-scripts` unless `installScripts` is `true`. Your own shell does not
   have the fixed environment above: `.npmrc` can run code and read your variables.
4. Set `projectProfile.dependencies` back to `auto`. Factory reuses the matching
   installation.

A failed installation stops the worker launch or the sync. The error names the
command and the complete log. A failed sync restores the previous commit.

### Evidence that changed tests ran

A green job proves that the job ran. It does not prove that a new test was part
of it. For `pr-only` tasks, Factory lists the test files added or changed in the
reviewed diff, using the path rules of the change map in `factory inspect`, and
keeps three facts apart:

* Deferral. Before the PR exists, CI-only tests have not run. A clean diff check
  is not test execution.
* Jobs. `factory inspect` lists the observed jobs for the exact reviewed head.
  With an empty `developmentChecks`, any successful job can still lead to
  `pr-ready`, so a single unit job is enough. The handoff summary then names
  the changed tests whose execution is unconfirmed.
* Tests. A test file counts as executed only when a JUnit XML record names it
  in a `file` attribute on the `testcase` or an enclosing `testsuite`. A record
  with only skipped cases does not count. Reports without `file` prove nothing.

Only files with a test name are expected in a report, for example
`MediaTest.php`, `test-media.php` or `media.spec.js`. Other files under
`tests/`, such as `bootstrap.php`, `TestCase.php`, `setupTests.js` or
`README.md`, are listed as test support files that JUnit cannot confirm.

If the reviewed diff changes the code that produces this evidence, the summary
says `CI configuration changed in this diff` even when every test is confirmed.
This covers `.github/workflows`, `.github/actions` and other CI definitions,
PHPUnit, Codeception and JavaScript test runner config, and test bootstrap
files. It does not cover scripts in `composer.json` or `package.json`.

Results belong to one commit. Rework, a changed PR head or a new review discards
them. A job reported on GitHub's test merge counts only if that merge has the
reviewed commit as its second parent.

**Setup 1: require an integration job on GitHub.** No local services are needed.

```json
{
  "projectProfile": {
    "version": 1, "stack": "wordpress", "verification": "ci",
    "dependencies": "none", "checks": []
  },
  "publication": {
    "mode": "pr-only",
    "developmentChecks": ["Integration tests"],
    "testResultArtifacts": ["integration-junit"]
  }
}
```

Use the job name exactly as GitHub shows it, including any matrix suffix.
Factory waits for that job, and only for the listed jobs. A missing job stays
pending and fails the handoff after 60 minutes. A failed or skipped job fails it
at once. A new name applies from the next review. The name shows that the job
ran, but a filter inside it can still leave a test out.

`testResultArtifacts` is optional. It names artifacts that hold JUnit XML, for
example from `phpunit --log-junit junit.xml` and `actions/upload-artifact`.
Factory reads an artifact of at most 10 MB from the latest run for the reviewed
commit, even while other jobs of that run are in progress. Only `.xml` entries
are read: at most 50 files, 20 MB each and 50 MB in total. Factory ignores an
artifact uploaded before the latest attempt, so rerun all jobs rather than only
the failed ones. A missing or unreadable report leaves the test unconfirmed and
does not change the CI result.

Factory reads the results when the task becomes `pr-ready`. If the report is not
there yet, `factory inspect` shows `CI test results pending: run N was in
progress at TIME`. That is a snapshot. The scheduler does not check again. After
the run completes, `factory pr ID` reads the results again.

**Setup 2: run a trusted targeted check with an isolated WordPress fixture.**

```json
{
  "projectProfile": {
    "version": 1, "stack": "wordpress", "verification": "targeted",
    "dependencies": "none",
    "checks": ["php vendor/bin/phpunit -c phpunit.integration.xml --log-junit \"$env:FACTORY_TEST_RESULTS_DIR/integration.xml\""]
  },
  "publication": { "mode": "pr-only" },
  "isolatedTestSetup": {
    "enabled": true,
    "command": "pwsh",
    "arguments": [
      "-NoProfile", "-File", "C:/factory-tools/wordpress-fixture.ps1",
      "-Worktree", "{worktree}", "-Scope", "{scope}",
      "-Commit", "{commit}", "-ResultPath", "{resultPath}"
    ]
  }
}
```

The fixture script must supply the WordPress test site and the dependencies in
the worktree. Factory creates `FACTORY_TEST_RESULTS_DIR` for each run, reads the
XML files in it and deletes it. An unreadable report is shown as a warning and
does not fail the review. The review run on the exact commit is the
recorded local evidence.

Both setups live in the private project config, which the operator edits with
`factory config edit`. A workflow file, task text, worker result or reviewer
suggestion cannot add a check, an artifact name or a command.

### PR description

In `pr-only` and `pr` mode Factory writes the description of the worker PR. It
contains a summary, key behavior, steps to verify with expected results,
completed checks, cases that nobody verified, known risks, the issue link, the
task ID and the reviewed commit. A `Source` line names a GitHub issue. For any
other tracker the text has only the task ID, not the address. Production
promotion PRs keep their short text.

The text comes from `prDescription` in the worker result and from recorded
checks. The PR opens automatically when a review approves the change, so the
text is public from that moment. The independent reviewer therefore gets the
rendered sections and the closing record, and `factory inspect` shows them as
`PR text` until the current commit has an approved review.
A false, unverifiable or private statement is a defect that requires changes.
Read the text before you approve, not after. Steps for a person and completed
checks are separate sections. A check that the coding agent reported is marked
`worker`, and one that Factory ran is marked `Factory`. No CI result exists yet
when the PR is created, and the text says so. A task without `prDescription`
gets the title, commit subjects, changed files and commands that passed. Only a
task from a GitHub issue also gets its acceptance criteria. Any other task gets
a neutral step instead.

Factory never copies the issue body, comments, worker notes, review text or
security scanner output. If the review requires an operator decision, the text
says only that. In the text it does use, Factory removes credentials, cookies,
email addresses, local paths, internal hosts, and links to Asana, Slack
workspaces and private hosting. GitHub noreply addresses stay. It disables
mentions, issue references, closing words and HTML. `@name` becomes `@ name` and
`#12` becomes `No. 12`. These patterns are a safety net. They cannot recognize a
customer name or a false claim, so the review decides.

**Template.** Factory reads `pull_request_template.md` or `.txt` in the
repository root, `.github` or `docs`, from the reviewed base commit. If there is
none, it accepts a `PULL_REQUEST_TEMPLATE` directory with exactly one file. Each
section goes under a matching heading, such as `Description`, `How to test` or
`Risks`. Sections without a match follow the template. Custom sections stay
as they are, except that mentions and references are disabled and ticked boxes are
cleared. Factory uses its own layout when the template is:

* missing or empty,
* ambiguous: several files qualify,
* malformed: a link, invalid UTF-8, or an unclosed comment or code fence,
* larger than 16 KB, or too long together with the description,
* unreadable: Git could not read it. The PR still opens.

`factory inspect` names every case except the first.

**Issue link.** A task from a GitHub issue in the same repository gets
`Related to #42`. An issue in another repository gets a plain link. To let the
merge close the issue, set this in the private config:

```json
{ "publication": { "closeIssueOnMerge": true } }
```

Factory then writes `Fixes #42`, but only if GitHub confirms that the PR targets
the default branch. In any other case, including a failed lookup, the link stays
`Related to #42`. Factory itself never closes an issue.

**Existing PRs.** A retry or rework uses the recorded PR. Factory replaces the
description only if nobody changed it since Factory wrote it. A hidden hash at
the end of the text shows that. An edited description stays as it is, and
`factory inspect` and `factory pr ID` say so. Its results name the commit they belong to,
so update them by hand after a rework. The short text from earlier Factory
releases is replaced at the next rework. A PR that a person opened keeps its
text. If the update fails, the task keeps its claim and the next attempt updates
the same PR. GitHub has no conditional update, so an edit saved in the moment
between Factory's read and write can be lost.

Projects without `projectProfile` retain the historical defaults and command
inference. The compatibility path is also used when setup is skipped.
No changes to live projects or old plan hashes are needed.

## How the file works

`config.default.json` in the plugin is the complete default schema. A project
file stores **overrides**, plus `version` and its own `repo` name. Factory merges
missing object properties from the current defaults in memory. Arrays and scalar
values replace their defaults as a whole; nested objects merge by property.
An omitted value therefore follows future plugin defaults. Keep publication
policy explicit when a production branch is configured.

Initialization creates a small project file, upgrades `version`, and removes
values identical to defaults. Atomic project-config writes do the same. It
retains unknown keys except the retired fields listed below. If you manually
edit a file, the next initialization will normalize its layout. `factory config
edit` opens the selected private file; restart long-lived processes that must
load a changed setting. `factory doctor` checks effective settings and
publication readiness. Do not edit `state.json` to change configuration.

Example for a repository that publishes directly to two branches:

```json
{
  "version": 12,
  "repo": "example-app",
  "developmentBranch": "develop",
  "productionBranch": "main",
  "autoPushDevelopment": true,
  "autoPromoteToProduction": true,
  "productionMode": "merge-develop",
  "allowUnrelatedDevelopCommitsToProduction": true,
  "integrationTestCommands": ["composer test"],
  "releaseTestCommands": ["composer test"]
}
```

The example omits Asana and isolated database setup. `autoPushDevelopment`
and `autoPromoteToProduction` default to `false`; a production branch alone
does not enable publication. `productionMode: "merge-develop"` requires
`allowUnrelatedDevelopCommitsToProduction: true`. Use `task-only` with `false`
for publication limited to the task commit.

## Reference

Defaults below are those in schema version 12. The source of truth for exact
default values and command arrays is `config.default.json`.

| Keys | Default | Effect |
| --- | --- | --- |
| `version` | `12` | Schema version, maintained by Factory. |
| `repo` | empty | This Factory's repository slug. It selects `repos.<repo>` and checks Asana ownership. |
| `defaultRepo` | empty | Fallback for Asana tasks without a Repo header; distinct from `repo`. |
| `remote`, `developmentBranch`, `productionBranch` | `origin`, `develop`, empty | Git remote and publication branches. Empty production branch means development only. |
| `codingConcurrency`, `maxConcurrency` | `8`, `20` | Worker coding slots and the upper bound accepted by `factory concurrency`. The test lane remains one slot. |
| `maxAttempts` | `2` | Maximum worker attempts. |
| `workerLaunchTimeoutSeconds`, `blockedSessionTimeoutMinutes`, `stallHours` | `300`, `30`, `2` | Launch, blocked-session, and stalled-worker timeouts. |
| `defaultStartMode`, `conversationLanguage` | `interactive`, `English` | Worker start mode and user-facing conversation language. |
| `workerAgent`, `workerModel`, `workerEffort`, `workerPermissionMode` | `claude`, `inherit`, `high`, `auto` | Worker runtime and launch options. |
| `workerMcpMode` | `project` | `project` keeps Claude's normal MCP configuration. `isolated` starts background Claude workers without configured MCP servers. See [MCP servers in Claude workers](#mcp-servers-in-claude-workers). |
| `codexCommand`, `codexModel`, `codexReasoningEffort` | `codex`, `inherit`, `inherit` | Codex runner options when Codex is selected. |
| `ide.phpstormWorktreeProject` | `true` | For every Factory, Factory startup opens the existing PhpStorm projects for the main repository and its computed worktree container; worker startup checks the container again. It only opens a project when PhpStorm is running, its `.idea` exists, and its named window is absent. Factory never creates or edits `.idea`. Workers receive a worktree-specific search glob. Set `false` to disable this behavior for one repository. |
| `autoPushDevelopment`, `autoPromoteToProduction` | `false`, `false` | Publication authorization switches. |
| `publication.mode` | `direct` | Legacy direct default. New profiles support local, pr-only, pr (pr-merge) and direct. |
| `publication.developmentChecks`, `publication.productionChecks` | empty arrays | Named CI checks required for PR publication on each target branch. |
| `publication.testResultArtifacts` | empty array | Names of GitHub artifacts with JUnit XML that `pr-only` observation may read as [test execution evidence](#evidence-that-changed-tests-ran). Never a gate. |
| `publication.closeIssueOnMerge` | `false` | Allow `Fixes #N` in a worker PR for a same-repository issue when the PR targets the confirmed default branch. See [PR description](#pr-description). |
| `publication.developmentPostMergeChecks` | empty array | Commit checks required on the exact development merge before Factory opens a production PR. A missing check blocks after 10 minutes; a pending check blocks after 60 minutes; a failed check blocks immediately. For example, set `["deploy/pipeline/Deploy to Stage"]` to require a stage deployment status. |
| `productionMode`, `allowUnrelatedDevelopCommitsToProduction` | `merge-develop`, `true` | Production merge policy; the two settings must form `merge-develop/true` or `task-only/false`. |
| `integrationTestCommands`, `releaseTestCommands` | empty arrays | Trusted local checks for integration and production candidates. Configure integration commands before enabling publication. |
| `workerRequiredChecks` | targeted tests, lint, regression tests | Instructions passed to each worker. The whole array replaces the default array. Keep project-specific additions concise. |
| `copyIgnoredFiles` | `.env`, `.env.local`, `.env.testing` | Ignored files copied into worktrees. The whole array replaces the default. Factory refuses to copy through a hard link, symbolic link or junction in the worktree. |
| `installEnvironment` | empty array | Names of further environment variables that Composer and npm receive in every mode. See [environment of an installation](#environment-of-an-installation). |

### Runtime and tests

| Keys | Default | Effect |
| --- | --- | --- |
| `nativeScheduler.enabled`, `startWithOrchestrator`, `intervalSeconds`, `maximumBackoffSeconds` | `true`, `true`, `15`, `300` | Native scheduler lifecycle and check/backoff timing. Idle checks use file metadata and a ROCK memory watcher; a full safety tick runs after five minutes without changes. |
| `orchestrator.attentionBridge`, `attentionClaimTimeoutSeconds`, `autoGoApprovedReviews` | `true`, `300`, `false` | Attention delivery, stale claim recovery, and opt-in automatic GO for eligible reviews. `autoGoApprovedReviews` applies only to this project and only as a JSON `true`. It covers approved reviews with `humanCall.required=false`; `MY CALL` always waits. See [Automatic GO](#automatic-go). |
| `allowedProviders` | `["claude","codex","google"]` | Non-empty array of permitted model providers for this project. A disallowed role or launch override fails before invoking that provider. |
| `orchestrator.runtime`, `orchestrator.model` | empty, empty | Optional independent orchestrator runtime (`claude`, `codex`, `google`) and model. Explicit `factory start -Agent PROVIDER` selects that runtime for orchestrator and worker within the project policy. |
| `googleWorker.files` | `[]` | Always include these exact text paths. Each is readable and writable. Supply files, PHP directories or both. |
| `googleWorker.readRoots` | `[]` | Directories for tracked PHP source discovery and reading. |
| `googleWorker.writeRoots` | `[]` | Directories for PHP discovery, reading and editing, including new unignored PHP files. |
| `googleWorker.phpStormPort` | `0` | Optional local PhpStorm MCP port (1024–65535). Zero uses Git alone. |
| `googleWorker.autoResolvePhpConflicts` | `false` | Allow the running Google worker to resolve one independent PHP method addition per side during verification. Requires PHP tests and writable roots. |
| `googleWorker.autoSyncStaleBranches` | `false` | Queue a Google verification session when development advances past a direct task. Requires PHP tests and a configured independent reviewer. |
| `googleWorker.phpUnit` | `{"php":"php.exe","runner":"","target":"tests","timeoutSeconds":120}` | Non-empty `runner` enables PHP lint and PHPUnit or Pest. Allow 1–1,800 seconds per test invocation or Laravel check. |
| `googleWorker.maxTurns` | `18` | Tool turns per attempt, from 1 through 80. |
| `googleWorker.maxProposals` | `3` | Failed verification attempts allowed, from 1 through 8. |
| `googleWorker.maxHistoryBytes` | `480000` | UTF-8 bytes of serialized tool history, from 24,000 through 2,000,000. |
| `googleWorker.laravel` | `{"enabled":false,"artisanChecks":[],"pint":false,"phpStanLevel":-1}` | Optional [Laravel verification](#laravel-verification) with a dedicated PostgreSQL database. |
| `googleWorker.nodeTests` | `false` | Run the listed `*.test.js`, `*.test.cjs` and `*.test.mjs` files under the Node permission model during worker verification. |
| `reviewer.runtime`, `reviewer.model` | empty, empty | Opt in to independent code review for new tasks. Set both fields. The reviewer keeps its own model across orchestrator and worker overrides. |
| `googleCloud.projectId`, `googleCloud.location` | empty, `global` | Vertex AI project and inference location shared by Google roles. |
| `googleCloud.authMode` | `gcloud-cli` | Uses the account already signed in to the gcloud CLI in the launch environment. Set `adc` to use Application Default Credentials. |
| `orchestrator.name` | repository folder name | Optional short alias used in the orchestrator session display name. |
| `ciMonitoring.enabled`, `apiTimeoutSeconds`, `pollBudgetSeconds`, `maxObservationAttempts`, `requireSuccessfulRunOn` | `true`, `15`, `20`, `5`, `null` | Published CI observation and optional run requirement. |
| `testLease.ttlMinutes`, `heartbeatSeconds`, `pollMilliseconds` | `30`, `15`, `250` | Exclusive full-suite test lane. TTL must be 1–1440 minutes. A dead holder cannot be reclaimed before the TTL; a live heartbeat keeps its lease. |
| `testDatabaseIsolation.enabled`, `provider`, `databasePrefix` | `false`, `postgresql`, empty | Per-worker and publication test databases. Set a project-specific prefix when enabled. |
| `testDatabaseIsolation.connectionEnvironmentFile`, `databaseEnvironmentVariable`, `hostEnvironmentVariable`, `portEnvironmentVariable`, `usernameEnvironmentVariable`, `passwordEnvironmentVariable`, `maintenanceDatabase`, `clientCommand` | `.env`, `DB_DATABASE`, `DB_HOST`, `DB_PORT`, `DB_USERNAME`, `DB_PASSWORD`, `postgres`, `psql` | Connection source and PostgreSQL CLI names. Keep defaults unless the application differs. |
| `testDatabaseIsolation.maintenanceEnvironmentFile` | `""` | Optional separate PostgreSQL provisioning username and password file. An empty value reuses the test connection file. |
| `isolatedTestSetup.enabled`, `command`, `arguments` | `false`, empty, empty array | Optional setup command for an isolated test database. |
| `preview.enabled`, `host`, `appPortStart`, `appPortEnd`, `assetPortStart`, `assetPortEnd`, `startupTimeoutSeconds`, `openBrowser`, `urlTemplate` | Laravel/Vite local defaults | Preview server and port allocation. |
| `preview.dependencyLinks`, `app.command`, `app.arguments`, `assets.command`, `assets.arguments` | `vendor`/`node_modules`, PHP artisan, npm dev | Dependencies and processes started for preview. |
| `blankEnvKeys` | token/secret patterns | Environment keys blanked in copied worker files. The whole array replaces the default; retain its patterns when adding project-specific keys. `APP_KEY` and `DB_*` are deliberately exempt. |

### Google-only project

Put these settings in the **private project config**. Use an approved Cloud
project, location and model IDs. The example runs a synthetic Node task.

```json
{
  "allowedProviders": ["google"],
  "orchestrator": {
    "runtime": "google",
    "model": "gemini-4-neon",
    "attentionBridge": true,
    "autoGoApprovedReviews": false
  },
  "workerAgent": "google",
  "workerModel": "gemini-4-neon",
  "googleWorker": {
    "files": ["README.md", "sum-even.cjs", "sum-even.test.cjs"],
    "nodeTests": true
  },
  "reviewer": { "runtime": "google", "model": "gemini-4-carbon" },
  "googleCloud": { "projectId": "your-approved-project", "location": "global", "authMode": "gcloud-cli" },
  "nativeScheduler": { "enabled": true, "startWithOrchestrator": true },
  "copyIgnoredFiles": []
}
```

Run `factory start -New` from the repository. Check the roles, allowed
providers and worker model in `factory status`. All three model calls go
directly to Vertex AI. The scheduler, Git, checks and approval logic run
locally. An authentication or model error never selects a different provider.
The default keeps all providers available for legacy projects. Setting
`allowedProviders` to `["google"]` blocks both `-Agent claude` and `-Agent codex`,
including on resume with an incompatible stored selection. An empty array,
null, a single string or an unknown entry fails validation.

Before tightening a policy, finish or stop existing sessions and review old
queued tasks. A provider restriction cannot retract previously sent prompts or
terminate external processes. Keep the private config under operator control.
This setting governs native Factory model calls. Review any separately enabled
Asana, ROCK, CI, MCP, Git remotes, hooks and test commands for their own data
access. Use a fresh project runtime for an isolated pilot.

**Worker limits.** Each attempt sends the task brief, criteria, notes, plan,
rework instructions, operator decisions and the full contents of the listed
files. Use up to 64 exact paths, at most 180 KB of explicit UTF-8 inputs and 180 KB
of replacement text. Existing files must be tracked regular files. New paths
must be unignored. Dotfiles, links and traversal are rejected. Only list files
approved for this provider. The reviewer separately receives the task diff
and review evidence. Avoid real secrets and personal records in fixtures.

With only exact paths the worker returns one structured proposal. The host can create or replace
files and append a commit. It provides no shell or file deletion tool to the
model. Interactive mode returns a plan. Use `factory answer TASK_ID TEXT`
to continue in another attempt. The host synchronizes with development,
checks the diff and runs configured security checks. Optional Node tests use
`--permission --test --test-isolation=none`, with read access to the listed
files and a reduced environment. Use a compatible Node release and trusted
fixtures. See [PHP worker with repository search](#php-worker-with-repository-search) for multi-turn editing, PHPUnit and Pest.

Independent review still requires the publication settings described below.
Leave `autoGoApprovedReviews` disabled for human GO. If explicitly enabled,
the Google event consumer acts only on a native `auto-go` event, rechecks
the current review and SHA under the project lock, and preserves any separate
human merge gate. A human-call review always waits for the operator.

### PHP worker with repository search

Replace the `googleWorker` object in the Google-only example with the following
settings. Keep `allowedProviders` and the three role selections at project level.

```json
{
  "googleWorker": {
    "readRoots": ["contracts"],
    "writeRoots": ["src", "tests"],
    "phpStormPort": 0,
    "phpUnit": {
      "php": "C:/path/to/php.exe",
      "runner": "vendor/bin/phpunit",
      "target": "tests"
    }
  }
}
```

Use the native PHP executable. A `php.bat` wrapper will not work. The runner
can also be `vendor/bin/pest` or an absolute path to a trusted PHPUnit PHAR. Install the selected
runner before launching the worker. `target` is one directory or test file
relative to the worker checkout. For a trusted small suite, leave it set to
`tests`. Set `runner` to an empty string to disable both PHP checks.

Run `factory start -New` and describe the behavior to change. The worker can
find the implementation by searching for a symbol or literal text. Git
defines the catalog of permitted files at the start of each attempt.
Each directory list accepts up to 32 relative paths, with no globs or leading
slashes. A write root grants read access as well. A nested read root does
not revoke a broader write grant. Keep sensitive paths outside all roots.
Only regular `.php` files are discovered. Hidden paths, common dependency and
build directories, links and ignored new paths are excluded. Explicit
`files` grant write access independently of the roots.

Search returns paths, plus a first page for up to four matches. Reads return
up to 200 lines or 24,000 characters at a time from files of at most 1 MB.
The host sends those pages to Vertex. Changes to a partially read file require
unique literal replacements inside a visible page. A submission can touch up to
16 files and 180 KB of total resulting text. The default limits are 18 turns
and 480,000 bytes of serialized history. Temporary inference failures and
malformed action envelopes share a limit of two retries per turn with the
same model and provider. The worker discards malformed responses.

Laravel requests include the worker action schema on every turn. Other PHP
workers use the schema for the rest of a turn if Vertex reports
`MALFORMED_FUNCTION_CALL` or `UNEXPECTED_TOOL_CALL` or the worker receives
an invalid action. All file and test checks remain local. The schema grants
no additional actions or access. When the model chooses `submit` but omits
the proposed changes, a retry requires a summary and a file list. This
submission retry is disabled for read-only plans.

When enabled, the host takes the verification lease, runs `php -l` on changed
PHP files and runs the test target before committing. A submission can request
one early test by including `"test":"tests/Feature/CapacityTest.php"`. It must
be a known or newly proposed `*Test.php` inside the configured target directory.
The host runs the full target after the focused test passes. The model receives a bounded
failure summary with test names and locations. Failed proposals are reverted
only where the trial bytes are still present. The lease is released between
proposals. By default three failed proposals end the attempt. After synchronization the
host repeats verification on the final commit. A failed Google attempt with
no deliverable can be retried manually using `factory retry TASK_ID` on its
clean development base. Inspect local changes before retrying.

#### Optional PhpStorm index

Open the factory's shared worktree container in PhpStorm and enable its
[MCP server](https://www.jetbrains.com/help/phpstorm/mcp-server.html).
In the private project config, set `googleWorker.phpStormPort` to the port
shown by the IDE, for example `64586`. The client uses only
`http://127.0.0.1:<port>/stream`. The setting is independent of
`ide.phpstormWorktreeProject`. Enabling search does not open or import an IDE
project. The IDE must have indexed the worker directory for hits to appear.

The worker calls `search_symbol` and `search_text` with paths under its own
`<projectKey>/worker-…/` and configured PHP roots. The host checks returned
paths against that prefix and the exact Git catalog, discards IDE snippets
and reads allowed pages from the worker checkout. An unavailable path gives
the model a short refusal so it can continue using permitted files. Empty
symbol results trigger a scoped `search_text` lookup in the same project.
If the server reports the symbol tool unavailable, subsequent searches
in this attempt use the text index directly. The `source` field identifies
the IDE tool that supplied a match. Text hits can include call sites.
An empty or incomplete text result falls back to Git for that query.
An incomplete symbol response still permits a scoped text lookup. A missing
tool leaves other IDE tools enabled. A transport failure switches the rest
of the attempt to Git. Logs show the tool and
match count or a short reason for fallback, without queries or IDE messages.

The `usages` action finds literal occurrences including declarations. PhpStorm
hits may include line and column numbers. Git returns matching paths and
the host adds coordinates only for files already read in full. For an
exact reference use `definition` with a previously read path and a one-based
line and column. The host calls `get_symbol_info` and returns the declaration
path and line only within the same checkout and catalog. When the IDE
supplies documentation alone, the worker can look up the identifier in
the worktree's symbol index. It labels a single matching declaration as
`candidate` only after checking the declaration line in previously read
source. Ambiguous names and mismatched locations remain unresolved.

#### Google worker conflict handling

Set `googleWorker.autoResolvePhpConflicts` to `true` in the private project
config to opt in. During verification, if replay onto development stops on
one regular PHP file inside `writeRoots`, the host checks the three Git
stages. It accepts a shared class with one distinct method appended on each
side. The worker model receives those three versions and can order the
two methods or request manual resolution. The host assembles the two
unchanged blocks, continues the replay and runs checks including the merged
file. The new tip goes through the configured review process.

An unsupported conflict, a changed reservation or a refused decision uses
the normal abort path. A second conflict stops replay. A standalone sync
of a completed task does not invoke the model.

#### Automatic branch synchronization

Set `googleWorker.autoSyncStaleBranches` to `true` for the scheduler to
replay completed Google work on an advancing development branch. Set
`googleWorker.autoResolvePhpConflicts` separately to enable the bounded
conflict handling described above. Both settings default to `false`.

The active scheduler checks the local remote-tracking ref before publication
and before independent review. Normal fetches and integration update this
ref. The scheduler does not poll the remote while the factory is idle.
Only clean direct branches with a finished Google session, the reviewer
selected at intake and PHP changes within `files` or `writeRoots` qualify.
A pending review or an automatic
approval without a human decision can be superseded. Holds, PRs, manual
reviews, requested changes and diverging development histories require
operator attention.

Each claim clears stale approval and review, preserves the original tip
and reuses the task's worktree and database. It consumes a normal worker
slot. Under the verification lease the worker fetches again, rebases
without a coding turn, checks the complete changed PHP file set and
submits the new commit to the independent reviewer. Normal GO policy
still applies. A failed sync stops automatic processing for that task.
Inspect the retained branch and sync conflict before manual recovery.

#### Isolated PostgreSQL checks

Use a dedicated disposable PostgreSQL server. The following private settings
assume a normal checkout with a `.git` directory and a trusted test suite.

```json
{
  "testDatabaseIsolation": {
    "enabled": true,
    "provider": "postgresql",
    "databasePrefix": "example_test",
    "connectionEnvironmentFile": ".git/test.env",
    "maintenanceEnvironmentFile": ".git/provision.env"
  }
}
```

Put `DB_HOST`, `DB_PORT`, `DB_USERNAME` and `DB_PASSWORD` for the restricted
test role in the first file. Put only the provisioning role's `DB_USERNAME`
and `DB_PASSWORD` in the second. Both paths are relative to the main
repository. Keep them private and outside `copyIgnoredFiles`, tracked files
and worker checkouts. A maintenance file listed in `copyIgnoredFiles` or
inside a copied directory is rejected. Grant `CREATEDB` to the provisioning role and configure
test access only to disposable databases. The maintenance client always uses
the host and port from the first file.

Before each verification run the Google worker verifies its active task, attempt,
session, checkout and assigned database. It supplies `DB_CONNECTION=pgsql`,
the four connection settings and the assigned database name to PHPUnit or Pest.
The host ignores any `DB_DATABASE` in the file. The linter gets no database
settings. A missing or inconsistent assignment stops verification. Ensure
the suite honors the process environment and has no hardcoded connections,
forced XML overrides or cached application config. Integration and release
checks use separate databases. See [database lifecycle](../../README.md#isolated-postgresql-test-databases).

#### Laravel verification

Start with the isolated PostgreSQL settings above. In the same private
configuration, replace `copyIgnoredFiles` and `googleWorker` as follows.
Install dependencies locally from the trusted lock file before starting.

```json
{
  "copyIgnoredFiles": ["vendor"],
  "googleWorker": {
    "readRoots": ["app/Models", "routes"],
    "writeRoots": ["app/Services", "tests/Feature", "database/migrations"],
    "maxTurns": 34,
    "maxProposals": 5,
    "maxHistoryBytes": 800000,
    "phpUnit": {
      "php": "C:/path/to/php.exe",
      "runner": "vendor/bin/pest",
      "target": "tests",
      "timeoutSeconds": 360
    },
    "laravel": {
      "enabled": true,
      "artisanChecks": ["route:list", "migrate:status"],
      "pint": true,
      "phpStanLevel": 1
    }
  }
}
```

This example permits the worker to edit migrations. Grant that directory
only for schema tasks. Ask for a new reversible migration and feature tests
using `RefreshDatabase`. Those tests apply migrations on the assigned test
database. The two optional Artisan checks list routes and migration status.
The host accepts only those two command names, without arguments or duplicates.
A successful status command alone does not establish that all migrations ran.

Keep `.env` files and `bootstrap/cache/config.php` out of the checkout.
Use standard `DB_*` names. The host sets `APP_ENV=testing`, creates a temporary
application key, uses array mail, session and cache stores, and runs queues
synchronously. Tests use `vendor/autoload.php` with `--no-configuration`.
Suites that rely on PHPUnit XML overrides or custom bootstraps need adaptation.
The runner must report a successful nonempty suite using the PHPUnit summary
or a final agent JSON line with matching passed and total counts.

On success the host runs any enabled Pint and PHPStan checks on changed PHP
files, followed by the configured Artisan commands. Pint runs in check mode.
Set `phpStanLevel` from 0 to 10 or leave it at `-1` to disable analysis.
Static tools run without database credentials or the application key.
Only scoped locations and rule identifiers from these tools reach the worker.
Use `factory doctor` to inspect the selected tools and limits before a trial.

Plan integration and release verification separately with their own test
databases. Confirm the project's data policy before sending code or task
descriptions to Vertex.

#### Execution boundary

PHPUnit, Pest and Laravel checks execute PHP from the worktree, including
generated code. The host uses fixed arguments, a reduced environment, PHP
file access restrictions and disabled process/network functions. These controls
do not provide OS isolation. Run only trusted projects with disposable test
data in an isolated environment. The model's file scope controls source
discovery and edits. It does not confine the PHP test process to those
directories. Integration commands and project hooks have their own permissions.

### Google orchestrator pilot

Set `orchestrator.runtime` to `google`, `orchestrator.model` to an available Gemini
model ID, and `googleCloud.projectId` to the authorized test project. Set
`workerAgent` to `claude` to use the existing Claude worker path, then run
`factory start` from that repository. A private config for a synthetic pilot
can include the following settings.

```json
{
  "workerAgent": "claude",
  "orchestrator": {
    "runtime": "google",
    "model": "gemini-4-neon",
    "attentionBridge": true,
    "autoGoApprovedReviews": false
  },
  "googleCloud": {
    "projectId": "your-test-project",
    "location": "global",
    "authMode": "gcloud-cli"
  },
  "nativeScheduler": { "enabled": true, "startWithOrchestrator": true }
}
```

The terminal uses the current gcloud CLI session. It never prompts for a new
login or switches credential sources on failure. A launch override from
`factory start -Model MODEL_ID` also applies to the scheduler and restart.
The next bare start reads the configured model again.

Ask the terminal to start a local task automatically, or leave it interactive
for planning. The native scheduler launches and reconciles workers even after
`/exit`. Each Google event turn uses a separate, bounded task snapshot, so
background work cannot overwrite the terminal conversation. Only approved
projects and task data should be used with the selected model providers.

* `/events` prints the last 100 scheduler notices, including task IDs and
  validated commits. An idle terminal displays new notices as they arrive.
* `/retry` resumes an interrupted terminal turn using its original request ID.
  `/retry TASK_ID` explicitly requests a native worker retry.
* `/answer TASK_ID TEXT` supplies an operator decision for a retained local
  worktree. Asana questions still follow the native Asana answer workflow.
* `/add [--auto] ASANA_URL` invokes native manual intake when Asana is enabled.
  The existing scheduler handles configured polling and answer synchronization.

For automatic tasks the event consumer may retry a transient launch failure,
an abandoned launch or a stopped session without a result within `maxAttempts`.
For a closed, blocked local worker it can relay a whole line from the original
brief if that line answers the question. A pause, human decision, live worker,
existing answer or changed attempt prevents automated answers. The scheduler
rechecks the task under the project mutex before requeuing it.

Google dispatch retries twice after a failed inference. After three failures,
it records a notice for the operator and advances to the next event. Native
worker results remain available. With the default reviewer settings the handoff
stops at `awaiting-review`. See [independent review](#independent-review) to
automate that step.

With no independent runtime configured, bare `factory start` defaults to Claude
for both roles. With an independent runtime configured, Factory records the
effective pair in the private `activeRuntimes` field so that the scheduler and
`factory restart` use the same pair. A subsequent bare start reads the configured
pair. Existing worker attempts keep their originating runtime.

### Independent review

`factory init` states the review route and offers this choice for a new project.
Pressing Enter, `--reviewer none` or a plain `--yes` keeps both reviewer fields
empty. The orchestrator then reviews in its own session.

```powershell
factory init --mode pr-only --ci-only --reviewer claude --reviewer-model MODEL_ID
factory init --mode pr-only --ci-only --reviewer codex --reviewer-model MODEL_ID --yes
factory init --mode local --reviewer google --reviewer-model GEMINI_MODEL_ID --google-project PROJECT_ID
```

Setup rejects an unknown runtime, a runtime without a model, a model without a
runtime and `inherit`. It calls no model. A new config allows all three
providers. If you narrow `allowedProviders` later, `factory doctor`, task intake
and each review reject a reviewer outside the list. For an existing project
`factory init` changes nothing and reports ignored reviewer options. Run `factory config edit` and set only
these fields, or empty both to return to the in-session review. A `google`
reviewer also needs `googleCloud.projectId`.

```json
{ "reviewer": { "runtime": "claude", "model": "MODEL_ID" } }
```

`factory doctor` shows the route in its `reviewer` line. For a configured
reviewer it checks that the local client exists. It does not verify the account,
provider access or the model, which the first review does.

Three settings stay separate. `--auto` on `factory add` skips the plan
discussion. The reviewer decides who reviews. The delivery mode decides what an
approval starts: `local` keeps the branch, `pr-only` opens the PR for the team
to merge, `pr-merge` opens the PR and waits for GO, `direct` waits for GO. With
[automatic GO](#automatic-go) on, an eligible approval without `MY CALL` issues
that GO itself. `factory doctor` says which applies. In the PR modes an approved independent review opens the PR without a chat
instruction. A rejection, missing evidence or a provider error opens none.

The following private project settings select three roles for a synthetic
pilot. Use an authorized project and models available to that project.

```json
{
  "orchestrator": { "runtime": "google", "model": "gemini-4-neon", "autoGoApprovedReviews": false },
  "workerAgent": "claude",
  "workerModel": "inherit",
  "reviewer": { "runtime": "google", "model": "gemini-4-carbon" },
  "googleCloud": { "projectId": "your-test-project", "location": "global", "authMode": "gcloud-cli" },
  "nativeScheduler": { "enabled": true, "startWithOrchestrator": true }
}
```

Set `reviewer.runtime` to `google` for direct Vertex inference, `claude` for
a separate Claude CLI print session, or `codex` for an ephemeral read-only
Codex CLI session. Use an explicit model ID. Check the selection with
`factory status`, then use `factory inspect TASK_ID` for the actual reviewer,
verdict, summary, risks and next action.

The scheduler pins the selection at intake. It waits for the worker to close,
checks the clean worktree and linear Git history, and sends a fresh review
request with requirements, acceptance criteria, plan, worker notes, reported
tests, commit metadata, the exact diff and an independent whitespace check.
These fields can contain confidential material. Choose a provider approved
for all of them. A different reviewer configuration never redirects queued
work automatically. If the recorded reviewer differs from the current one,
automatic review stops with a review failure. No provider fallback occurs.

Use `factory review TASK_ID` for a deliberate review with the **current**
configuration, including retries and tasks that predate reviewer setup or
were queued with another reviewer.
Review failures surface for operator action. Binary changes, flagged secret
filenames and evidence larger than 240,000 UTF-8 bytes require manual
inspection. These checks cannot identify all sensitive data.

Only the existing native validator can record a decision. A model cannot
choose commands for publication. The validator uses trusted configuration,
saved commands or repository defaults. Direct-mode approvals require the
existing publication prerequisites, including `autoPushDevelopment` and
integration checks. The pilot used a local-only Git remote and `node --test`.
Do not enable push on a real project just to run a pilot. PR mode retains its
normal automatic PR opening after an approved review. Review never issues
`go` itself. The existing operator, auto-go and merge policies still apply.

### Automatic GO

Enable automatic GO for one owning project with this private override:

```json
{ "orchestrator": { "autoGoApprovedReviews": true } }
```

Leave it unset (default `false`) to keep human GO for every approval. A string
such as `"true"` does not enable it. A `MY CALL` review, a legacy review
without a classification and an operator-direct approval always wait for the
operator. By default, an auto-GO release raises a `production-report` event.
See [Factory operations](FACTORY-OPERATIONS.md#automatic-go-for-low-risk-work).
The `MY CALL` categories live in `resources/my-call-policy.json`, not in project
config, so a project cannot weaken them.

### Asana, ROCK, and metrics

| Keys | Default | Effect |
| --- | --- | --- |
| `asana.enabled`, `tokenEnv`, `workspace`, `project` | `false`, `FACTORY_ASANA_TOKEN`, empty, empty | Ordinary Asana intake and connection identifiers. Store the token only in the environment. |
| `asana.fields.*`, `asana.sections.*` | empty strings | Custom field option and section GIDs for the configured project. |
| `asana.operatorGid` | empty | Identity required for comment-based operator approvals and answers. |
| `asana.postStartComment`, `postCompletionComment`, `markCompleteAfterProduction` | `false` | Optional Asana updates. |
| `asana.postProductionReports` | `true` | Use `factory source asana-reports off` to decline pending Asana production comments and suppress future ones for this project. Source completion remains independent. |
| `poll.intervalMinutes`, `poll.maxParallelWorkers` | `5`, `2` | Autopilot pickup cadence and the cap on open picked-up tasks. |
| `autopilot.*` | off | Board pickup routing; see [Autopilot intake](#autopilot-intake). |
| `questions.answerPollMinutes`, `questions.timeoutHours` | `5`, `24` | Asana answer checks and timeout. |
| `launcher.path` | empty | Optional legacy ROCK launcher. Direct ROCK can coexist; this remains a fallback for unowned ordinary tasks. |
| `rocks.enabled`, `rocks.configPath` | `false`, empty | Opt-in direct ROCK and its private coordinator configuration. Use native `factory rock configure` for reviewed bindings. |
| `metricsTaskGid` | empty | Asana task receiving an explicitly posted metrics report. |
| `metricsSeeds`, `metricsReporterNames` | empty object, empty array | Historical defect mappings and fallback reporter names of the retired Asana metrics. Still accepted, no longer read: `factory-metrics.ps1` reads the event log ([FACTORY-METRICS.md](FACTORY-METRICS.md)). |
| `archiveSeed.recoveryFiles`, `archiveSeed.excludedCommits` | empty arrays | Explicit completed-archive recovery inputs. |
| `repos.<repo>.securityCommand`, `securityPresentWhen` | no profiles | Optional security check for **this** Factory's `repo` slug. `securityPresentWhen` supports `composer.json has scripts.security`; a profile for another slug is ignored and removed on compaction. |

### Autopilot intake

Autopilot picks up new tickets on the intake board (`asana.project`) for the
products this factory owns, without a manual add and without the retired
Factory field. It needs `asana.enabled` and uses only the existing Asana
connection (`asana.tokenEnv`). Every factory is configured on its own, in its
private config:

| Key | Default | Effect |
| --- | --- | --- |
| `autopilot.enabled` | `false` | Only a JSON `true` turns pickup on. A string does not. |
| `autopilot.products` | `[]` | Product values this factory owns, compared without case. |
| `autopilot.productField` | empty | The board's product custom field, by name or GID. Empty routes by `Repo:` header only. |
| `autopilot.typeField`, `autopilot.skipTypes` | `Type`, `["Service Request"]` | Ticket types that are never picked up. |
| `autopilot.skipSections` | `["Hold Off On"]` | Board sections, by name or GID, that are never picked up. Add the standing audit-feed column here. |
| `autopilot.ownerGid` | empty | The factory owner's Asana user GID; empty uses `asana.operatorGid`. A ticket assigned to anyone else is skipped. Unassigned tickets are picked up. |
| `autopilot.createdAfter` | empty | Optional ISO-8601 cutoff with an explicit offset or `Z`, for example `2026-12-20T09:00:00Z`. It can only move the cutoff later; see below. An invalid value refuses pickup with one config error line. |
| `autopilot.allowedCreators` | `[]` | Asana user GIDs whose tickets may start a run here; empty allows any creator. Another creator's ticket is skipped (`creator-not-allowed`). |
| `autopilot.headerRouting` | `true` | Only a JSON `false` turns it off: this factory then refuses `Repo:` headers that name it, in every factory's routing, and such a ticket falls back to its product. Without a product route it is `intake.unrouted` (`header-routing-off`). Headers for other factories are their call. |
| `autopilot.pickupStartMode` | `auto` | `interactive` starts picked-up tickets with the plan stop. Another value refuses pickup with a config error. |

Pickup takes only tickets created in the current pickup period. The cutoff is
the later of `autopilot.createdAfter` and the time the period began: the first
enabled poll records it in `state.json` as `autopilotPickup.enabledAt`, and the
scheduler ends the period (`autopilotPickup.disabledAt`) with one write when it
first sees pickup off. A re-enable starts a new period, so tickets created
while pickup was off are not picked up automatically; the dry run lists them as
"created while pickup was off" and they can be added by hand. A change made
while the scheduler is stopped is seen only when it runs again. A paused
factory does not poll, but its period stays open: tickets created while it was
paused with pickup on are picked up when it is unpaused. The poll lists the
board from the cutoff on and keeps its idempotency ledger in
`<projectData>/autopilot-intake.json`.

Every factory computes the same route for a ticket. A `Repo: owner/name` first
line names the factory whose repo is `<name>` among those registered in the
same runtime home. That factory accepts the header when its `headerRouting` is
on and the owner matches its slug: an `owner/name` `repo`, or else the Git
remote slug the factory publishes in its `state.json` (`autopilotPickup.slug`)
at each poll, so its siblings see the same slug. With no known slug any owner
matches. An accepted header wins over the product. A header no factory
accepts falls back to the product in every factory; without a product route the
ticket is `intake.unrouted` with `header-owner-mismatch` or
`header-routing-off`. A Git remote whose repo name differs from `repo` leaves
the factory with no header route, since the queue would refuse it. Discovery
skips dot-directories such as `.pre-rebind-*` snapshots, names outside the
project-key format, and projects without a `state.json` or that never ran; it
reads only the sibling state fields it needs. A sibling whose files cannot be
read is not dropped: while it stays unreadable, a ticket this factory would
pick up is recorded as `intake.conflict` (`factory-unreadable`) instead. A
header accepted by a factory that does not pick up on this board is recorded
as `intake.unrouted` (`header-target-not-enabled`). Neither the product nor
the type field may be the Factory field: that is a config error that refuses
pickup. Two factories on the same board with pickup on that both match a
ticket make a conflict, and neither picks it up. All factories on one board
should use the same `productField`. The skip, unrouted, conflict and failed
events are described in [ASANA-INTEGRATION.md](../ASANA-INTEGRATION.md).

A skipped, unrouted or conflict decision is evaluated again when its inputs
change: this factory's autopilot settings, any factory's enabled flag, board,
products, slug or `headerRouting`, or the ticket's sections, type, product,
assignee or `Repo:` header. So turning off one of two factories that conflict,
adding a product or removing a skip type takes effect on earlier tickets of
the current period. A picked-up, claimed, failed or manually added ticket is
never evaluated again.

Trust: any author of a board ticket can start an unattended worker whose brief
is the ticket text. Review, MY CALL and the default-off auto-GO still protect
the merge, not the run. `allowedCreators`, `headerRouting:false` and
`pickupStartMode:"interactive"` narrow who can start a run and how; choose them
when enabling pickup.

Example mapping for four factories on one board. Each block is one factory's
private config; the products and repos are synthetic. The review-desk factory
lists no product: its tickets carry a `Repo:` header.

```json
{ "repo": "orbit-people", "autopilot": { "enabled": true, "productField": "Product", "products": ["Orbit People"], "skipSections": ["Hold Off On", "Audit feeds"] } }
{ "repo": "orbit-help", "autopilot": { "enabled": true, "productField": "Product", "products": ["Orbit Help"], "skipSections": ["Hold Off On", "Audit feeds"] } }
{ "repo": "orbit-logs", "autopilot": { "enabled": true, "productField": "Product", "products": ["Orbit Logs"], "skipSections": ["Hold Off On", "Audit feeds"] } }
{ "repo": "review-desk", "autopilot": { "enabled": true, "productField": "Product", "products": [], "skipSections": ["Hold Off On", "Audit feeds"] } }
```

No shipped config turns pickup on. Preview a factory's decisions with
`pwsh -NoProfile -File scripts\asana-poller.ps1 -Repository <repo> -DryRun`
before enabling it. The dry run evaluates every open ticket, labels those
before the cutoff, shows tickets beyond the free worker slots and writes
nothing.

Migration: the board poll no longer runs for a factory with `asana.enabled`
and pickup off; `factory status` and `factory doctor` show "No board intake"
for it. Tickets that are Factory = Ready today are older than the cutoff of a
newly enabled factory and must be added by hand (`factory add <url>`).

### MCP servers in Claude workers

Claude Code asks for approval before it uses servers from a repository's
`.mcp.json`. The approval can be needed again in each new worktree. A background
worker cannot answer it and waits before its first turn.

Auto start and MCP consent are separate. `defaultStartMode: "auto"` and `--auto`
only skip Factory's plan approval. They do not approve an MCP server. Factory
never approves servers for you and never edits Claude's trust or MCP settings.

To start workers without these servers, open the private config with
`factory config edit` and set:

```json
"workerMcpMode": "isolated"
```

Every new Claude worker launch, retry and fallback then receives
`--strict-mcp-config` and an empty `--mcp-config`. The effect is wider than
`.mcp.json`:

* Servers from the project, your user configuration and plugins are not loaded,
  including PhpStorm search. The worker gets no PhpStorm search instructions and
  searches with its own tools. `ide.phpstormWorktreeProject` has no effect on it.
* Claude's documentation does not say whether claude.ai connectors are skipped.
  Do not rely on this setting to block them. Use Claude's
  `disableClaudeAiConnectors` setting instead.
* An organization's managed MCP file has its own rules. See Claude's
  [managed MCP documentation](https://code.claude.com/docs/en/managed-mcp).
* Hooks, tool permissions, worktree guards and session identity stay the same.
  Orchestrators, reviewers and Codex or Google workers are not affected.

Isolation needs Claude Code 2.1.246 or newer. With an older CLI, or one that
does not list both flags in `claude --help`, the launch fails before any session
starts. It also fails if `claude --help` returns an error or does not finish. `factory doctor` reports the same problem as `workerMcp`.

To return to normal project MCP, set `workerMcpMode` to `project` or remove the
key. The change applies to the next launch; running workers keep their mode.
In this mode, `factory init` and `factory doctor` warn when the development
branch has servers in `.mcp.json`. The warning means that approval is possible,
not that a worker is waiting.

If a live Claude worker records no first turn within
`workerLaunchTimeoutSeconds`, `factory status` shows `SESSION BLOCKED` and
attention reports a `prompt-stall` with the task ID. An open startup dialog is
reported without this delay. Run the `claude attach` command from the message to
see what the session is waiting for, and answer it there. To start again instead,
follow the relaunch step in the same message. A stalled rework needs its original
instructions again, because the first launch already marked them as delivered.

The report does not change the task state, but the usual timeouts still apply. If
Claude reports the session as blocked, the task becomes `blocked` after
`blockedSessionTimeoutMinutes`. If the session has no activity for `stallHours`,
Factory stops it and the task becomes `failed`. Both errors include the
explanation from the report.

## Retired fields

`concurrency` is a legacy alias. On reading an old file that lacks
`codingConcurrency`, Factory transfers its value to `codingConcurrency` and
removes the alias on write. `pollCron` has no reader; `poll.intervalMinutes` is
the Asana cadence. `launcher.configPaths` and `launcher.epicGids` are also
ignored and removed. Empty or unrelated `repos`
security profiles are removed when `repo` is known. The Factory field is
retired: `asana.fields.ready` has no reader, and nothing sets Factory = Ready.
The other Factory options are used by legacy runs that already hold Taken or
Question, by the historical metrics report, and by direct ROCK, which still
writes Taken, Question, Done and Failed for its owned tasks (a queued ROCK task
is not projected).

Project `config.json` is an operational file, not a backup. A retained
`.pre-rebind-*` directory is a historical snapshot and is not normalized by
routine project operations. Never delete or move runtime directories as part
of config housekeeping.

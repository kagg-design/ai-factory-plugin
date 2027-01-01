#requires -Version 7.6
# Recorded security outcomes, run by quality-gates.tests.ps1 in its private
# runtime. A disposable repository supplies real commits; no provider is called.
param([string]$PluginRoot, [string]$Root)
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/quality-gates.ps1')
. (Join-Path $PluginRoot 'scripts/google-worker.ps1')

function Assert-Outcome { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Invoke-OutcomeGit {
    $run = Invoke-FactoryNativeProcess git (@('-C', $repository, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test', '-c', 'commit.gpgsign=false') + $args)
    if ($run.exitCode) { throw "Fixture git failed: $($run.output)" }
    return ([string]$run.stdout).Trim()
}
function Set-OutcomeState { param([scriptblock]$Change)
    $lock = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        & $Change $state
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $lock }
}
function Get-OutcomeTask { Get-FactoryTask (Read-FactoryJson $context.statePath) 'outcome' }
function Set-OutcomeCommand { param([string]$Command, [string]$PresentWhen = '')
    $config.repos = [pscustomobject]@{ outcome = [pscustomobject]@{ securityCommand = $Command; securityPresentWhen = $PresentWhen } }
    Write-FactoryJsonAtomic $context.configPath $config
}
function Invoke-OutcomeCheck { param([string[]]$More = @())
    Invoke-FactoryNativeProcess pwsh (@('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/security-check.ps1'), '-Repository', $repository, '-TaskId', 'outcome') + $More)
}
function Get-OutcomeInspect {
    $run = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'), 'inspect', 'outcome', '-Repository', $repository, '-NoReconcile')
    Assert-Outcome ($run.exitCode -eq 0) "Inspect failed: $($run.output)"
    # Undo terminal wrapping so assertions read whole statements.
    return (($run.stdout -split '\r?\n' | ForEach-Object { $_ -replace '^[^\w]+', '' }) -join ' ') -replace '\s+', ' '
}

$sentinel = 'raw-scanner-sentinel-do-not-relay'
$native = @(
    'security-check.ps1', 'securityScript -Repository . -TaskId x', '& $securityScript -Repository . -TaskId x'
    'pwsh -NoProfile -File C:\factory\scripts\security-check.ps1 -Repository . -TaskId x'
    'pwsh -NoProfile -ExecutionPolicy Bypass -File "C:\my factory\scripts\security-check.ps1" -Repository .'
    'pwsh -Command "& ''C:/factory/scripts/security-check.ps1'' -Repository . -TaskId x"'
    'cd app && pwsh scripts/security-check.ps1'
    'pwsh -nop -File C:\factory\scripts\security-check.ps1 -Repository .'
    'pwsh -NoProfile -File C:\my factory\scripts\security-check.ps1 -Repository . -TaskId x'
    '"C:\Program Files\PowerShell\7\pwsh.exe" -NoLogo -ep Bypass -File "C:\my factory\scripts\security-check.ps1" -Repository "C:\my app" -TaskId x 2>&1'
    'powershell.exe -Command "cd C:\app; & \"C:\factory\scripts\security-check.ps1\" -Repository (Get-Location) -TaskId x"'
    "pwsh -File $PluginRoot\scripts\security-check.ps1"
)
foreach ($command in $native) { Assert-Outcome (Test-FactorySecurityCheckCommand $command) "Native check was not recognized: $command" }
$unrelated = @(
    '', 'vendor/bin/phpunit tests/Unit/SecurityTest.php', 'composer security', 'npm run test:security'
    'pwsh tests/run-tests.ps1 -Only security-check', 'pwsh -File tests/security-check.tests.ps1'
    'Invoke-ScriptAnalyzer scripts/security-check.ps1', 'pwsh -File tools/security-check.ps1', 'node my-security-check.ps1.js'
    'pwsh -Command "[Parser]::ParseFile(''scripts/security-check.ps1'', [ref]$null, [ref]$null)"'
    'pwsh -Command "Invoke-ScriptAnalyzer ''C:\factory\scripts\security-check.ps1''"', 'Security check (security-check.ps1)'
    'composer test && pwsh -File scripts/security-check.ps1 -TaskId x', 'composer test; & $securityScript -Repository . -TaskId x'
    'pwsh -Command "composer test; & ''C:\factory\scripts\security-check.ps1'' -Repository . -TaskId x"'
    'pwsh -File scripts/security-check.ps1 -Repository . -TaskId x; composer test', 'pwsh -File scripts/security-check.ps1 -TaskId x | Out-Null'
    'pwsh -File tests/x.tests.ps1 -Script scripts/security-check.ps1 -TaskId 5'
    'pwsh -File C:\app\x.tests.ps1 -Script C:\factory\scripts\security-check.ps1 -TaskId 5'
    'pwsh -File C:\app\lint.ps1 ./scripts/security-check.ps1 -TaskId 5'
    'pwsh -File tools/scripts/security-check.ps1 -TaskId x', 'pwsh -File C:\app\tools\scripts\security-check.ps1'
)
foreach ($command in $unrelated) { Assert-Outcome (-not (Test-FactorySecurityCheckCommand $command)) "Unrelated check was taken for the native one: $command" }

$repository = Join-Path $Root 'outcome'
$null = New-Item -ItemType Directory -Path $repository
$null = Invoke-OutcomeGit init -q
$null = Invoke-OutcomeGit commit -q --allow-empty -m first
$first = Invoke-OutcomeGit rev-parse HEAD
$context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
$config = Read-FactoryJson $context.configPath
$config.repo = 'outcome'; $config.nativeScheduler.enabled = $false
$claim = [pscustomobject]@{ command = 'pwsh -File C:\factory\scripts\security-check.ps1 -Repository . -TaskId outcome'; status = 'passed'; summary = 'exit 0' }
$unit = [pscustomobject]@{ command = 'phpunit tests/SecurityTest.php'; status = 'passed'; summary = 'ok' }
$fixture = [pscustomobject]@{
    id = 'outcome'; title = 'Security outcome'; brief = 'Fixture'; status = 'awaiting-review'; runId = 'run'; attempts = 1
    branch = 'factory-worker/outcome'; worktree = $repository; commit = $first; review = $null; approval = $null; backgroundSession = $null
    createdAt = Get-FactoryUtcTimestamp; updatedAt = Get-FactoryUtcTimestamp
    workerResult = [pscustomobject]@{ status = 'completed'; commit = $first; notes = 'done'; tests = @($claim) }
}
Set-OutcomeState { param($state) $state.tasks = @($fixture) }

# A worker claim alone is not evidence, with or without a Factory record.
$evidence = Get-FactoryCheckEvidence (Get-OutcomeTask) @($claim)
Assert-Outcome ($evidence.passed -eq 0 -and $evidence.failed -eq 0 -and $evidence.security.scope -eq 'missing') 'A claim without a Factory record counted as a pass.'
foreach ($case in @(
    @{ command = ''; when = ''; reason = 'not-configured'; summary = 'not configured for this repo' }
    @{ command = 'composer security'; when = 'composer.json has scripts.security'; reason = 'command-not-present'; summary = 'command not present yet' }
)) {
    Set-OutcomeCommand $case.command $case.when
    $text = Invoke-OutcomeCheck
    Assert-Outcome ($text.exitCode -eq 0 -and $text.stdout.Trim() -ceq "Security: $($case.summary)") "The default skip output changed: $($text.output)"
    $json = (Invoke-OutcomeCheck '-Json').stdout | ConvertFrom-Json
    Assert-Outcome ($json.version -eq 1 -and $json.security.status -eq 'skipped' -and $json.security.reason -eq $case.reason) 'The structured outcome lost the skip reason.'
    $row = Invoke-GoogleWorkerSecurityCheck $context (Get-OutcomeTask)
    Assert-Outcome ($row.status -eq 'skipped' -and $row.summary -ceq "Security: $($case.summary)") 'The Google worker reported a skip as a pass.'
    $task = Get-OutcomeTask
    Assert-Outcome ($task.security.commit -ceq $first -and $task.security.attempt -eq 1) 'The outcome was not tied to its commit and attempt.'
    $evidence = Get-FactoryCheckEvidence $task @($claim, [pscustomobject]$row)
    Assert-Outcome ($evidence.passed -eq 0 -and $evidence.failed -eq 0 -and $evidence.security.scope -eq 'current') 'A skipped check counted as passed or failed.'
    $blockers = (Get-FactoryDirectApprovalReadiness $config (Read-FactoryJson $context.statePath) $task).blockers
    Assert-Outcome ($blockers -contains 'the worker result contains no passed checks') 'A false security pass satisfied direct approval.'
    $evidence = Get-FactoryCheckEvidence $task @($claim, $unit)
    Assert-Outcome ($evidence.passed -eq 1 -and $evidence.checks[0].command -ceq $unit.command -and -not $evidence.securityFailed) 'A skip blocked other passed checks.'
    $task.workerResult.tests = @($claim, $unit)
    $blockers = (Get-FactoryDirectApprovalReadiness $config (Read-FactoryJson $context.statePath) $task).blockers
    Assert-Outcome (-not ($blockers -match 'check')) 'An optional skip blocked an eligible task.'
    $view = Get-OutcomeInspect
    Assert-Outcome ($view.Contains("Security (Factory): skipped - $($case.summary)") -and $view -match 'Worker claim, not Factory verification: security check reported passed' -and
        $view -notmatch 'Test: passed') "Inspect presented a skip as a pass: $view"
}

# Factory recorded a skip above. A wrapped run of the native script is not
# labelled as the claim, but it earns no pass either. Reconciliation accepts
# any row status, so an unknown one is a failure. Readiness and operator-direct
# approval must both refuse.
$noPass = 'requires at least one passed worker check'
$cases = @(
    'pwsh -NoProfile -File "C:/f/scripts/security-check.ps1" -Repository . -TaskId x 2>&1 | tail -5'
    'pwsh -NoProfile -File "C:/f/scripts/security-check.ps1" -Repository . -TaskId x; echo $LASTEXITCODE'
    'pwsh -NoProfile -File "C:/f/scripts/security-check.ps1" -Repository . -TaskId x > out.txt'
    '& "$securityScript" -Repository . -TaskId x'
    'bash -c "pwsh -File scripts/security-check.ps1 -Repository . -TaskId x"'
    '$env:CLAUDE_FACTORY_PLUGIN_ROOT/scripts/security-check.ps1'
    'pwsh -File SCRIPTS/Security-Check.PS1 -Repository . | Out-Null'
) | ForEach-Object { @{ row = [pscustomobject]@{ command = $_; status = 'passed'; summary = 'exit 0' }; failed = 0; error = $noPass } }
$cases += @{ row = [pscustomobject]@{ name = 'securityScript'; command = 'factory gate'; status = 'passed'; summary = 'exit 0' }; failed = 0; error = $noPass }
$cases += 'error', 'fail', '' | ForEach-Object {
    @{ row = [pscustomobject]@{ command = 'phpunit'; status = $_; summary = 'fixture' }; more = @($unit); failed = 1; error = 'worker result with failed tests' }
}
$cases += @{ row = [pscustomobject]@{ command = $claim.command; status = 'error'; summary = 'exit 1' }; more = @($unit); failed = 1; error = 'worker result with failed tests' }
# A test filter or the repository's own file of that name keeps its credit.
foreach ($command in 'vendor/bin/phpunit --filter SecurityScriptTest', 'pwsh -File tests/security-check.ps1', 'bash -c "pwsh -File .\tools\security-check.ps1 | tail -5"', 'pwsh -File "C:\my app\tests\security-check.ps1"',
    '& ("tests\security-check.ps1")', "pwsh -File te''sts\security-check.ps1", 'pwsh -File:"C:/app/tests/security-check.ps1"',
    'pwsh -Command "& \"C:\my app\tests\security-check.ps1\""', 'composer test', 'pwsh -File tests/run-tests.ps1 -Only quality-gates') {
    $evidence = Get-FactoryCheckEvidence (Get-OutcomeTask) @([pscustomobject]@{ command = $command; status = 'passed'; summary = 'ok' })
    Assert-Outcome ($evidence.workerPassed -eq 1) "An unrelated check lost its pass: $command"
}
foreach ($command in 'cd scripts; pwsh -File security-check.ps1 | tail', 'bash -c "./security-check.ps1"', 'pwsh -File $dir/security-check.ps1 | tail', 'bash -c "%TOOLS%\security-check.ps1"',
    'pwsh -File tests/security-check.ps1; pwsh -File C:/f/scripts/security-check.ps1', 'echo ${securityScript}',
    'pwsh -File C:\p\scripts.\security-check.ps1 | tail -1', 'pwsh -File C:\p\scripts..\security-check.ps1 | tail -1', 'pwsh -File C:\p\scr""ipts\security-check.ps1 | tail -1',
    "pwsh -File C:\p\scr''ipts\security-check.ps1 | tail -1", 'pwsh -File C:\p\scr`ipts\security-check.ps1 | tail -1', 'pwsh -File C:\p\scr""ipts.\security-check.ps1 | tail -1',
    'pwsh -Command "& C:\p\scr\"\"ipts\security-check.ps1 | tail -1"', 'pwsh -File C:\p\scripts\security""-check.ps1 | tail -1',
    'pwsh -File C:\p\"scripts"\security-check.ps1 | tail -1', 'pwsh -File C:\p\"scripts\security-check.ps1" | tail -1', "pwsh -File C:\p\'scripts'\security-check.ps1 | tail -1",
    'pwsh -File C:\p\`scripts\security-check.ps1 | tail -1', 'C:\p\"\"scripts\security-check.ps1', 'pwsh -Command "& C:\p\`scr\"\"ipts\security-check.ps1 | tail -1"',
    'pwsh -File scripts\SECURI~1.PS1 | tail -1', 'pwsh -File C:\p\scripts\secu""ri~2.ps1 | tail -1') {
    $evidence = Get-FactoryCheckEvidence (Get-OutcomeTask) @([pscustomobject]@{ command = $command; status = 'passed'; summary = 'ok' })
    Assert-Outcome ($evidence.workerPassed -eq 0) "A wrapped Factory scan earned a pass: $command"
}
$reviewPath = Join-Path $context.sessionsPath 'outcome-review.json'
Write-FactoryJsonAtomic $reviewPath ([pscustomobject]@{ commit = $first; verdict = 'approved'; summary = 'Direct fixture approval.' })
Set-OutcomeState { param($state) $state.tasks[0].workerResult.tests = @($cases[0].row, $unit) }
$view = Get-OutcomeInspect
Assert-Outcome ($view -match 'Test: passed \(no pass credit: names the Factory security check\) \S+ pwsh' -and $view -match 'Test: passed \S+ phpunit') "Inspect showed a wrapped scan as a plain pass: $view"
foreach ($case in $cases) {
    $tests = @($case.row) + @($case['more'] | Where-Object { $_ })
    Set-OutcomeState { param($state) $state.tasks[0].workerResult.tests = $tests }
    $task = Get-OutcomeTask
    $evidence = Get-FactoryCheckEvidence $task $task.workerResult.tests
    $label = "$($case.row.command) [$($case.row.status)]"
    Assert-Outcome ($evidence.security.status -eq 'skipped' -and $evidence.passed -eq $tests.Count - 1 -and $evidence.failed -eq $case.failed) "Evidence miscounted: $label"
    $blockers = (Get-FactoryDirectApprovalReadiness $config (Read-FactoryJson $context.statePath) $task).blockers
    $expected = if ($case.failed) { 'the worker result contains failed checks' } else { 'the worker result contains no passed checks' }
    Assert-Outcome ($blockers -contains $expected) "Readiness accepted: $label"
    $refused = ''
    try { $null = & (Join-Path $PluginRoot 'scripts/record-review.ps1') -Repository $repository -TaskId outcome -ReviewPath $reviewPath -Mode operator-direct }
    catch { $refused = $_.Exception.Message }
    Assert-Outcome ($refused.Contains($case.error)) "Operator-direct did not refuse with '$($case.error)': $label. $refused"
}

Set-OutcomeCommand "Write-Output '$sentinel'; Write-Output 'Summary: clean'; exit 0"
$row = Invoke-GoogleWorkerSecurityCheck $context (Get-OutcomeTask)
Assert-Outcome ($row.status -eq 'passed' -and $row.summary -ceq 'Security: Summary: clean') 'The Google worker lost a real pass.'
Set-OutcomeState { param($state) $state.tasks[0].workerResult.tests = @($unit) }
$view = Get-OutcomeInspect
Assert-Outcome ($view.Contains('Security (Factory): passed - Summary: clean') -and $view -match 'Test: passed .*SecurityTest' -and
    $view -notmatch 'Worker claim' -and -not $view.Contains($sentinel)) "Inspect lost the pass or an unrelated test: $view"
Assert-Outcome ((Get-FactoryCheckEvidence (Get-OutcomeTask) @()).passed -eq 1) 'A current Factory pass was not counted.'

# A failed worker row blocks approval even next to a current Factory pass or
# skip, and whether or not it is recognized as a claim.
foreach ($status in 'passed', 'skipped') {
    foreach ($command in @($claim.command, 'composer test && pwsh -File scripts/security-check.ps1 -TaskId x',
        'pwsh -File tests/x.tests.ps1 -Script scripts/security-check.ps1 -TaskId 5')) {
        $task = Get-OutcomeTask
        $task.security.status = $status
        $task.workerResult.tests = @($unit, [pscustomobject]@{ command = $command; status = 'failed'; summary = 'exit 1' })
        $evidence = Get-FactoryCheckEvidence $task $task.workerResult.tests
        $blockers = (Get-FactoryDirectApprovalReadiness $config (Read-FactoryJson $context.statePath) $task).blockers
        Assert-Outcome ($evidence.failed -eq 1 -and $evidence.checks[1].command -ceq $command -and
            $blockers -contains 'the worker result contains failed checks') "A $status Factory record hid a failed row: $command"
    }
}
Assert-Outcome (-not [IO.File]::ReadAllText($context.statePath).Contains($sentinel)) 'Raw scanner output reached Factory state.'

# New attempts and new commits retire the evidence, whatever the worker claims.
$task = Get-OutcomeTask
$task.attempts = 2
Assert-Outcome ((Get-FactorySecurityOutcome $task).scope -eq 'stale' -and (Get-FactoryCheckEvidence $task @($claim)).passed -eq 0) 'A retry kept the earlier pass.'
$null = Invoke-OutcomeGit commit -q --allow-empty -m second
$second = Invoke-OutcomeGit rev-parse HEAD
Set-OutcomeState { param($state) $state.tasks[0].commit = $second; $state.tasks[0].workerResult.commit = $second; $state.tasks[0].workerResult.tests = @($claim) }
$view = Get-OutcomeInspect
Assert-Outcome ($view.Contains("Security (Factory): stale - the 'passed' result for commit $($first.Substring(0, 8)), attempt 1 does not cover") -and
    (Get-FactoryCheckEvidence (Get-OutcomeTask) @($claim)).passed -eq 0) "A stale pass certified a new HEAD: $view"

# During rework the retained commit is older than the one just scanned.
$task = Get-OutcomeTask
$task.security.commit = 'c' * 40; $task.status = 'running'
Set-FactoryProperty $task 'reworkRequestedAt' (Get-FactoryUtcTimestamp)
Assert-Outcome ((Get-FactorySecurityOutcome $task).scope -eq 'pending' -and (Get-FactoryCheckEvidence $task @()).passed -eq 0) 'An unaccepted scan certified the retained commit.'

# A dirty checkout is not the commit, so its scan stays unbound.
[IO.File]::WriteAllText((Join-Path $repository 'dirty.txt'), 'dirty')
Assert-Outcome ((Invoke-OutcomeCheck).exitCode -eq 0 -and (Get-FactorySecurityOutcome (Get-OutcomeTask)).scope -eq 'unbound') 'A scan of uncommitted files certified HEAD.'
$null = Invoke-OutcomeGit config status.showUntrackedFiles no
Assert-Outcome (-not (Invoke-OutcomeGit status --porcelain) -and (Invoke-OutcomeCheck).exitCode -eq 0 -and
    (Get-FactorySecurityOutcome (Get-OutcomeTask)).scope -eq 'unbound') 'Repository Git settings hid uncommitted files from the scan.'
$null = Invoke-OutcomeGit config --unset status.showUntrackedFiles
[IO.File]::Delete((Join-Path $repository 'dirty.txt'))
Set-OutcomeCommand "Set-Content -LiteralPath dirty.txt -Value changed; Write-Output 'Summary: clean'; exit 0"
Assert-Outcome ((Invoke-OutcomeCheck).exitCode -eq 0 -and (Get-OutcomeTask).security.status -eq 'passed' -and
    (Get-FactorySecurityOutcome (Get-OutcomeTask)).scope -eq 'unbound') 'A scan that changed the checkout certified HEAD.'
[IO.File]::Delete((Join-Path $repository 'dirty.txt'))
# Index flags hide a change to a tracked file from git status.
Set-OutcomeCommand "Write-Output 'Summary: clean'; exit 0"
[IO.File]::WriteAllText((Join-Path $repository 'tracked.txt'), 'committed')
$null = Invoke-OutcomeGit add tracked.txt
$null = Invoke-OutcomeGit commit -q -m tracked
foreach ($flag in 'assume-unchanged', 'skip-worktree') {
    $null = Invoke-OutcomeGit update-index "--$flag" tracked.txt
    [IO.File]::WriteAllText((Join-Path $repository 'tracked.txt'), 'hidden change')
    Assert-Outcome (-not (Invoke-OutcomeGit status --porcelain) -and (Invoke-OutcomeCheck).exitCode -eq 0 -and
        (Get-FactorySecurityOutcome (Get-OutcomeTask)).scope -eq 'unbound') "A file marked $flag was scanned as the commit."
    $null = Invoke-OutcomeGit update-index "--no-$flag" tracked.txt
    $null = Invoke-OutcomeGit checkout -q -- tracked.txt
}
$null = Invoke-OutcomeGit reset -q --hard $second

Set-OutcomeCommand "Write-Output '$sentinel'; Write-Output 'Security: vulnerable dependency'; exit 7"
$red = Invoke-OutcomeCheck '-Json'
$json = $red.stdout | ConvertFrom-Json
Assert-Outcome ($red.exitCode -eq 1 -and $json.security.status -eq 'failed' -and $json.security.exitCode -eq 7 -and -not $red.output.Contains($sentinel)) 'A failing scan lost its exit code or leaked raw output.'
$refused = ''
try { $null = Invoke-GoogleWorkerSecurityCheck $context (Get-OutcomeTask) } catch { $refused = $_.Exception.Message }
Assert-Outcome ($refused -ceq 'Google worker: security check failed.') 'The Google worker accepted a failing scan.'
$task = Get-OutcomeTask
$evidence = Get-FactoryCheckEvidence $task @($claim, $unit)
$blockers = (Get-FactoryDirectApprovalReadiness $config (Read-FactoryJson $context.statePath) $task).blockers
Assert-Outcome ($evidence.securityFailed -and ($blockers -match 'last Factory security check failed')) 'A worker claim overruled a failing scan.'

# A later commit or attempt without a new scan does not clear the failure.
foreach ($change in @({ param($t) $t.commit = $first; $t.workerResult.commit = $first }, { param($t) $t.attempts = 3 })) {
    $later = Get-OutcomeTask
    & $change $later
    $blockers = (Get-FactoryDirectApprovalReadiness $config (Read-FactoryJson $context.statePath) $later).blockers
    Assert-Outcome ((Get-FactorySecurityOutcome $later).scope -eq 'stale' -and ($blockers -match 'last Factory security check failed')) 'A stale failure stopped blocking direct approval.'
}
# An unbound pass or skip, also one after another, leaves the finding in the
# commit open.
$dirty = Join-Path $repository 'dirty.txt'
[IO.File]::WriteAllText($dirty, 'dirty')
foreach ($case in @(
    @{ command = "Write-Output 'Summary: clean'; exit 0"; when = ''; status = 'passed' }
    @{ command = 'composer security'; when = 'composer.json has scripts.security'; status = 'skipped' }
)) {
    Set-OutcomeCommand $case.command $case.when
    $json = (Invoke-OutcomeCheck '-Json').stdout | ConvertFrom-Json
    $later = Get-OutcomeTask
    $blockers = (Get-FactoryDirectApprovalReadiness $config (Read-FactoryJson $context.statePath) $later).blockers
    Assert-Outcome ($json.security.status -eq $case.status -and -not $json.security.commit -and $json.security.unresolvedFailure -and
        (Get-FactoryCheckEvidence $later @($unit)).securityFailed -and ($blockers -match 'last Factory security check failed')) "An unbound $($case.status) record cleared a failed scan."
}
Assert-Outcome ((Get-OutcomeInspect).Contains('an earlier failed scan is not cleared')) 'Inspect hid the failure that an unbound record left open.'
[IO.File]::Delete($dirty)
# A clean scan of another commit, such as the base, leaves it open as well,
# also when a second one follows. During rework it counts until the result.
$null = Invoke-OutcomeGit checkout -q --detach $first
foreach ($round in 1, 2) {
    $null = Invoke-OutcomeCheck
    $later = Get-OutcomeTask
    $outcome = Get-FactorySecurityOutcome $later
    Assert-Outcome ($later.security.clearedFailure -and $outcome.scope -eq 'stale' -and $outcome.unresolvedFailure -and
        (Get-FactoryCheckEvidence $later @($unit)).securityFailed) "A scan of another commit cleared a failed scan (round $round)."
}
$blockers = (Get-FactoryDirectApprovalReadiness $config (Read-FactoryJson $context.statePath) $later).blockers
Assert-Outcome (($blockers -match 'cleared only for another commit or attempt; the current commit needs a new scan') -and
    -not ($blockers -match 'commit the fix')) "A failure cleared elsewhere asked for a fix, not a scan: $($blockers -join '; ')"
Assert-Outcome ((Get-OutcomeInspect).Contains('does not cover the current commit and attempt; an earlier failed scan is not cleared')) 'Inspect hid the failure that a scan of another commit left open.'
$later.status = 'running'; Set-FactoryProperty $later 'reworkRequestedAt' (Get-FactoryUtcTimestamp)
Assert-Outcome (-not (Get-FactorySecurityOutcome $later).unresolvedFailure) 'A clean scan during rework did not clear the failure.'
$null = Invoke-OutcomeGit checkout -q --detach $second
# The same skip on the delivered commit clears it, then the finding returns.
$null = Invoke-OutcomeCheck
Assert-Outcome (-not (Get-FactoryCheckEvidence (Get-OutcomeTask) @()).securityFailed -and
    (Get-FactorySecurityOutcome (Get-OutcomeTask)).scope -eq 'current') 'A scan of a clean commit did not clear the failure.'
Set-OutcomeCommand "Write-Output '$sentinel'; Write-Output 'Security: vulnerable dependency'; exit 7"
$null = Invoke-OutcomeCheck

$view = Get-OutcomeInspect
Assert-Outcome ($view.Contains('Security (Factory): failed - Security: vulnerable dependency') -and -not $view.Contains($sentinel)) "Inspect hid the failure: $view"
Assert-Outcome (-not [IO.File]::ReadAllText($context.statePath).Contains($sentinel)) 'A failing scan wrote raw output to Factory state.'

# Records written before this change stay readable but certify nothing.
$task.security = [pscustomobject]@{ status = 'skipped'; summary = 'not configured for this repo'; exitCode = 0 }
$legacy = Get-FactorySecurityOutcome $task
Assert-Outcome ($legacy.scope -eq 'unbound' -and $legacy.reason -eq 'not-configured' -and
    (Format-FactorySecurityOutcome $legacy) -match '^skipped - not configured for this repo \(unbound record') 'An older record lost its status or scope.'
$task.security = [pscustomobject]@{ status = 'passed'; summary = 'Summary: clean'; exitCode = 0 }
Assert-Outcome ((Get-FactoryCheckEvidence $task @($claim)).passed -eq 0) 'An unbound pass certified a result.'
Write-Output 'Recorded security outcomes passed (skips, pass, failure, claims, stale and unbound records, Google adapter).'

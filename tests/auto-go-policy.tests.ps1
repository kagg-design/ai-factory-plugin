#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')

function Assert-AutoGoPolicy { param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

# Two owning projects share one runtime home; only the project that opts in
# may turn a low-risk approved review into automatic GO.
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-auto-go-policy-' + [Guid]::NewGuid().ToString('N'))
$savedHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'runtime'
try {
    $projects = @{}
    foreach ($name in @('enabled', 'default')) {
        $repository = Join-Path $fixture $name
        $null = New-Item -ItemType Directory -Path $repository -Force
        & git -C $repository init -q
        & git -C $repository -c user.name=Fixture -c user.email=fixture@example.test -c commit.gpgsign=false commit -q --allow-empty -m base
        if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the auto-go policy fixture.' }
        $context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize) | ConvertFrom-Json -DateKind String
        $config = Read-FactoryJson $context.configPath
        Assert-AutoGoPolicy ($config.orchestrator.autoGoApprovedReviews -is [bool] -and -not $config.orchestrator.autoGoApprovedReviews) 'Auto-go is not off by default.'
        if ($name -eq 'enabled') {
            $config.orchestrator.autoGoApprovedReviews = $true
            Write-FactoryJsonAtomic $context.configPath $config
        }
        $base = (& git -C $repository rev-parse HEAD).Trim()
        $projects[$name] = [pscustomobject]@{ repository = $repository; context = $context; base = $base }
    }
    Assert-AutoGoPolicy ($projects.enabled.context.configPath -cne $projects.default.context.configPath) 'The projects share one private config.'

    $commit = 'a' * 40
    function New-PolicyTask { param([bool]$Required, $Project = $projects.enabled)
        [pscustomobject]@{
            id = 'policy-task'; title = 'Policy task'; status = 'awaiting-review'; publicationMode = 'direct'
            commit = $commit; updatedAt = Get-FactoryUtcTimestamp; worktree = $Project.repository
            workerResult = [pscustomobject]@{ commit = $commit; tests = @([pscustomobject]@{ status = 'passed' }) }
            review = [pscustomobject]@{
                verdict = 'approved'; commit = $commit; summary = 'Approved'; mode = 'ai'; baseCommit = $Project.base
                humanCall = if ($Required) {
                    [pscustomobject]@{ required = $true; reason = 'Changes secrets handling.'; categories = @('security')
                        plan = 'Publish after approval.'; risks = @('Credential exposure.'); rollback = 'Revert the commit.' }
                } else { [pscustomobject]@{ required = $false; reason = ''; categories = @(); plan = ''; risks = @(); rollback = ''; policyVersion = 1 } }
            }
            approval = $null; integration = $null; production = $null
        }
    }
    function Get-PolicyEvent { param($Project, [bool]$Required, $Config = $null)
        $state = Read-FactoryJson $Project.context.statePath
        $state.tasks = @(New-PolicyTask $Required $Project)
        if ($null -eq $Config) { $Config = Read-FactoryJson $Project.context.configPath }
        @(Get-FactoryOperatorActionEvents -State $state -Config $Config | Where-Object taskId -eq 'policy-task')[0]
    }
    function Invoke-PolicyGo { param($Project, [bool]$Required)
        $mutex = Enter-FactoryMutex -ProjectKey $Project.context.projectKey
        try {
            $state = Read-FactoryJson $Project.context.statePath
            $state.tasks = @(New-PolicyTask $Required $Project)
            Write-FactoryJsonAtomic $Project.context.statePath $state
        } finally { Exit-FactoryMutex $mutex }
        Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/task-action.ps1'),
            '-Repository', $Project.repository, '-Action', 'go', '-TaskId', 'policy-task', '-AutoGo') -TimeoutSeconds 120
    }

    Assert-AutoGoPolicy ((Get-PolicyEvent $projects.enabled $false).kind -eq 'auto-go') 'The opted-in project did not auto-go a low-risk review.'
    Assert-AutoGoPolicy ((Get-PolicyEvent $projects.default $false).kind -eq 'awaiting-approval') 'A project without opt-in produced auto-go.'
    Assert-AutoGoPolicy ((Get-PolicyEvent $projects.enabled $true).kind -eq 'my-call') 'A My Call review produced auto-go.'
    $stringFlag = Read-FactoryJson $projects.enabled.context.configPath
    $stringFlag.orchestrator.autoGoApprovedReviews = 'true'
    Assert-AutoGoPolicy ((Get-PolicyEvent $projects.enabled $false $stringFlag).kind -eq 'awaiting-approval') 'A non-boolean auto-go flag enabled automatic GO.'

    # Only the evaluated contract qualifies: verdict, exact commit, ai mode, the
    # current policy version, an explicit empty categories list and a base commit.
    $enabledConfig = Read-FactoryJson $projects.enabled.context.configPath
    $eligible = New-PolicyTask $false
    Assert-AutoGoPolicy (Test-FactoryAutoGoEligible -Config $enabledConfig -Task $eligible) 'A complete low-risk review was not eligible.'
    foreach ($mutation in @(
        { param($t) $t.review.humanCall = [pscustomobject]@{ required = $false; reason = '' } },
        { param($t) $t.review.humanCall.PSObject.Properties.Remove('categories') },
        { param($t) $t.review.humanCall.policyVersion = 0 },
        { param($t) $t.review.humanCall.policyVersion = '1' },
        { param($t) $t.review.PSObject.Properties.Remove('humanCall') },
        { param($t) $t.review.verdict = 'changes-required' },
        { param($t) $t.review.commit = 'b' * 40 },
        { param($t) $t.review.mode = 'operator-direct' },
        { param($t) $t.review.baseCommit = '' },
        { param($t) $t.review.baseCommit = 'f' * 40 },
        { param($t) $t.worktree = Join-Path $fixture 'missing' }
    )) {
        $copy = $eligible | ConvertTo-Json -Depth 10 | ConvertFrom-Json -DateKind String
        & $mutation $copy
        Assert-AutoGoPolicy (-not (Test-FactoryAutoGoEligible -Config $enabledConfig -Task $copy)) "An ineligible review passed the auto-go gate: $mutation"
    }
    # The plugin identity comes from the review base, not from the worker tree:
    # a later commit that removes MANIFEST.json does not make it low-risk.
    $plugin = Join-Path $fixture 'plugin'
    $null = New-Item -ItemType Directory -Path $plugin -Force
    & git -C $plugin init -q
    [IO.File]::WriteAllText((Join-Path $plugin 'MANIFEST.json'), '{"name":"ai-factory-plugin"}')
    & git -C $plugin add MANIFEST.json
    & git -C $plugin -c user.name=Fixture -c user.email=fixture@example.test -c commit.gpgsign=false commit -q -m base
    $pluginBase = (& git -C $plugin rev-parse HEAD).Trim()
    & git -C $plugin rm -q MANIFEST.json
    & git -C $plugin -c user.name=Fixture -c user.email=fixture@example.test -c commit.gpgsign=false commit -q -m 'rename manifest'
    Assert-AutoGoPolicy ((Test-FactoryPluginRepository -RepositoryRoot $plugin -BaseCommit $pluginBase) -and
        -not (Test-FactoryPluginRepository -RepositoryRoot $plugin) -and
        -not (Test-FactoryPluginRepository -RepositoryRoot $projects.enabled.repository -BaseCommit $projects.enabled.base) -and
        (Test-FactoryPluginRepository -RepositoryRoot $PluginRoot)) 'The Factory plugin identity did not follow the review base.'
    $pluginTask = New-PolicyTask $false
    $pluginTask.worktree = $plugin; $pluginTask.review.baseCommit = $pluginBase
    Assert-AutoGoPolicy (-not (Test-FactoryAutoGoEligible -Config $enabledConfig -Task $pluginTask)) 'A Factory plugin change passed the auto-go gate.'

    # A git timeout while reading the review base fails closed (treated as the
    # plugin) and never breaks the project's status or attention events.
    $nativeProcess = ${function:Invoke-FactoryNativeProcess}
    function Invoke-FactoryNativeProcess {
        if ((@($args | ForEach-Object { $_ }) -join ' ') -match 'cat-file') { throw 'git timed out after 30 seconds.' }
        & $nativeProcess @args
    }
    try {
        Assert-AutoGoPolicy (Test-FactoryPluginRepository -RepositoryRoot $projects.enabled.repository -BaseCommit $projects.enabled.base) 'A git timeout did not fail closed as the plugin.'
        Assert-AutoGoPolicy ((Get-PolicyEvent $projects.enabled $false).kind -eq 'awaiting-approval') 'A git timeout broke or bypassed the auto-go gate.'
    } finally { Set-Item -Path function:Invoke-FactoryNativeProcess -Value $nativeProcess }

    $refusedDefault = Invoke-PolicyGo $projects.default $false
    $refusedMyCall = Invoke-PolicyGo $projects.enabled $true
    foreach ($refused in @($refusedDefault, $refusedMyCall)) {
        Assert-AutoGoPolicy ($refused.exitCode -ne 0 -and $refused.output -match 'Automatic go requires') "Automatic go was not refused: $($refused.output)"
    }
    Assert-AutoGoPolicy ($null -eq (Get-FactoryTask (Read-FactoryJson $projects.enabled.context.statePath) 'policy-task').approval) 'A refused My Call auto-go recorded approval.'
    foreach ($view in @('status', 'inspect')) {
        $arguments = @('-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'), $view)
        if ($view -eq 'inspect') { $arguments += 'policy-task' }
        $shown = Invoke-FactoryNativeProcess -Command pwsh -Arguments ($arguments + @('-Repository', $projects.enabled.repository, '-NoReconcile')) -TimeoutSeconds 120
        Assert-AutoGoPolicy ($shown.exitCode -eq 0 -and $shown.stdout -match 'My Call: Changes secrets handling' -and $shown.stdout -match 'My Call plan: Publish after approval' -and
            $shown.stdout -match 'My Call risk: Credential exposure' -and $shown.stdout -match 'My Call rollback: Revert the commit') "factory $view hid the My Call plan, risks or rollback: $($shown.output)"
    }
    $passed = Invoke-PolicyGo $projects.enabled $false
    Assert-AutoGoPolicy ($passed.exitCode -ne 0 -and $passed.output -notmatch 'Automatic go requires' -and
        $passed.output -match 'integration plan') "A low-risk review in the opted-in project did not pass the auto-go gate: $($passed.output)"
    Write-Output 'Auto-go policy passed (per-project opt-in, default off, strict flag, My Call never automatic).'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}

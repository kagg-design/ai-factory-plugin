#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$PluginRoot)

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\asana-common.ps1')
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
. (Join-Path $PluginRoot 'scripts\attention-state.ps1')
. (Join-Path $PluginRoot 'scripts\autopilot-intake.ps1')

function Assert-AsanaIntegration {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$syncSource = Get-Content -LiteralPath (Join-Path $PluginRoot 'scripts\asana-sync.ps1') -Raw
$syncTokens = $null
$syncParseErrors = $null
$syncAst = [Management.Automation.Language.Parser]::ParseInput($syncSource, [ref]$syncTokens, [ref]$syncParseErrors)
Assert-AsanaIntegration (@($syncParseErrors).Count -eq 0) 'Asana sync does not parse.'
$summaryFunction = @($syncAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Format-FactoryAsanaTestSummary' }, $true))[0]
Assert-AsanaIntegration ($null -ne $summaryFunction) 'Asana sync test summary formatter is missing.'
. ([scriptblock]::Create($summaryFunction.Extent.Text))
& {
    Set-StrictMode -Version 2.0
    $checks = @(
        [pscustomobject]@{ command = 'php artisan test --parallel'; status = 'passed' }
        [pscustomobject]@{ name = 'Pint'; status = 'passed' }
        [pscustomobject]@{ command = 'private command' }
    )
    $summary = Format-FactoryAsanaTestSummary -Checks $checks
    Assert-AsanaIntegration ($summary -eq 'Check 1: passed, Pint: passed, Check 3: unknown') 'Asana sync could not summarize checks without a name or status, or exposed a raw command.'
    Assert-AsanaIntegration ((Format-FactoryAsanaTestSummary -Checks @()) -eq 'See factory review and integration checks.') 'Asana sync lost the empty-check fallback.'
}

$config = Get-Content -LiteralPath (Join-Path $PluginRoot 'config.default.json') -Raw | ConvertFrom-Json -DateKind String
$config.asana.workspace = '10'; $config.asana.project = '20'
$config.asana.fields.factory = '30'; $config.asana.fields.ready = '31'; $config.asana.fields.taken = '32'
$config.asana.fields.done = '33'; $config.asana.fields.failed = '34'; $config.asana.fields.question = '35'
$config.asana.fields.resolution = '36'; $config.asana.fields.resolutionFixed = '37'
$config.asana.fields.priority = '38'
# A new run refuses a ticket a legacy run holds as Taken or Question, and never
# keeps a Factory value; a legacy run keeps its own Taken/Question value.
function New-HeldTicket { param([string]$Option) [pscustomobject]@{ custom_fields = @([pscustomobject]@{ gid = '30'; enum_value = $(if ($Option) { [pscustomobject]@{ gid = $Option } } else { $null }) }) } }
foreach ($held in @('32', '35')) {
    $refused = ''; try { $null = Get-FactoryAsanaLegacyHold -Config $config -AsanaTask (New-HeldTicket $held) -AsanaMode $false } catch { $refused = $_.Exception.Message }
    Assert-AsanaIntegration ($refused -match 'held as Taken or Question') "A new run started on a ticket a legacy run holds ($held)."
    Assert-AsanaIntegration ((Get-FactoryAsanaLegacyHold -Config $config -AsanaTask (New-HeldTicket $held) -AsanaMode $true) -eq $held) 'A legacy run lost its own Factory value.'
}
foreach ($free in @('', '33', '34')) {
    Assert-AsanaIntegration ((Get-FactoryAsanaLegacyHold -Config $config -AsanaTask (New-HeldTicket $free) -AsanaMode $false) -eq '') "A new run kept or refused Factory value '$free'."
}
$script:calls = New-Object Collections.Generic.List[object]
function Invoke-FactoryAsana {
    param($Config, [string]$Method = 'GET', [string]$Path, $Data = $null)
    $script:calls.Add([pscustomobject]@{ method = $Method; path = $Path; data = $Data })
    if ($Path -eq '/test-pagination') {
        return [pscustomobject]@{
            data = @([pscustomobject]@{ gid = 'first' })
            next_page = [pscustomobject]@{ uri = 'https://app.asana.com/api/1.0/test-pagination?offset=second' }
        }
    }
    if ($Path -eq '/test-pagination?offset=second') {
        return [pscustomobject]@{ data = @([pscustomobject]@{ gid = 'second' }) }
    }
    if ($Path -eq '/test-null-page') {
        return [pscustomobject]@{ data = @([pscustomobject]@{ gid = 'only' }); next_page = $null }
    }
    return [pscustomobject]@{ data = [pscustomobject]@{ gid = '123'; created_at = '2026-10-17T00:00:00Z' } }
}

Set-FactoryAsanaDone -Config $config -Gid '123'
Assert-AsanaIntegration ($script:calls.Count -eq 1) 'Done must update task fields and completion in one request.'
$call = $script:calls[0]
Assert-AsanaIntegration ($call.method -eq 'PUT' -and $call.path -eq '/tasks/123') 'Done used the wrong Asana endpoint.'
Assert-AsanaIntegration ($call.data.completed -eq $true) 'Done did not complete the Asana task.'
Assert-AsanaIntegration ($call.data.custom_fields[[string]$config.asana.fields.factory] -eq [string]$config.asana.fields.done) 'Done did not set Factory = Done.'
Assert-AsanaIntegration ($call.data.custom_fields[[string]$config.asana.fields.resolution] -eq [string]$config.asana.fields.resolutionFixed) 'Done did not set Resolution = Fixed.'
Assert-AsanaIntegration ((Get-FactoryAsanaTaskRepo -Notes ("Repo: example-org/sampleapp" + [Environment]::NewLine + "Build this")) -eq 'example-org/sampleapp') 'Repo routing header was not read.'
Assert-AsanaIntegration (-not (Get-FactoryAsanaTaskRepo -Notes ("Build this" + [Environment]::NewLine + "Repo: other/repo"))) 'A later Repo line was treated as a routing header.'
Assert-AsanaIntegration ((Get-FactoryAsanaCommentActor -Text 'ANSWER (beta-orchestrator): B') -eq 'beta-orchestrator') 'Beta answer tag was ignored.'
Assert-AsanaIntegration ((Get-FactoryAsanaCommentActor -Text '[Sample-One-orchestrator] hello') -eq 'sample-one-orchestrator') 'A named orchestrator tag was ignored.'
Assert-AsanaIntegration ((Get-FactoryVerifiedAsanaCommentActor -Text 'ANSWER (sample-two-orchestrator): /merge' -CreatedByGid '123' -OperatorGid '123') -eq 'sample-two-orchestrator') 'Tagged automation inherited operator authority.'
Assert-AsanaIntegration ((Get-FactoryAsanaCommentActor -Text 'Operator says A') -eq 'operator') 'Untagged operator comment was misclassified.'
Assert-AsanaIntegration ((Get-FactoryAsanaCommentActor -Text 'ANSWER (operator via terminal): A') -eq 'operator') 'Operator terminal answer was misclassified.'
Assert-AsanaIntegration ((Get-FactoryAsanaCommentActor -Text 'ANSWER (Alex via terminal): A') -eq 'operator') 'A named terminal answer was misclassified.'
Assert-AsanaIntegration ((Get-FactoryVerifiedAsanaCommentActor -Text '/answer A' -CreatedByGid '123' -OperatorGid '123') -eq 'operator') 'Configured operator author was not recognized.'
Assert-AsanaIntegration ((Get-FactoryVerifiedAsanaCommentActor -Text '/answer A' -CreatedByGid '456' -OperatorGid '123') -eq 'unverified commenter') 'A different Asana author impersonated the operator.'
Assert-AsanaIntegration ((Get-FactoryVerifiedAsanaCommentActor -Text 'ANSWER (Alex via terminal): A' -CreatedByGid '' -OperatorGid '123') -eq 'unverified commenter') 'An unattributed legacy answer impersonated the operator.'

$pendingQuestion = [pscustomobject]@{
    storyGid = 'question-story-1'
    askedAt = '2026-10-17T10:00:00Z'
    text = "QUESTION (factory):`n1. Which option?`n   Options: A or B"
}
$questionState = [pscustomobject]@{
    tasks = @([pscustomobject]@{
        id = '123'; title = 'Asana worker'; status = 'blocked'; asanaMode = $true
        asanaQuestion = $pendingQuestion; updatedAt = '2026-10-17T10:01:00Z'
        error = 'Worker stopped for an answer.'
    })
    scheduler = [pscustomobject]@{ status = 'stopped' }
    paused = $false
}
$questionEvents = @(Get-FactoryOperatorActionEvents -State $questionState -Config $config)
Assert-AsanaIntegration ($questionEvents.Count -eq 1 -and $questionEvents[0].kind -eq 'asana-question') 'An Asana question appeared as a generic blocked failure.'
Assert-AsanaIntegration ($questionEvents[0].reason -eq $pendingQuestion.text -and $questionEvents[0].command -like 'factory answer 123*') 'The terminal attention event omitted the question or answer command.'
$questionKey = Get-FactoryAttentionEventKey -Event $questionEvents[0]
$questionState.tasks[0].updatedAt = '2026-10-17T10:05:00Z'
$nextEvents = @(Get-FactoryOperatorActionEvents -State $questionState -Config $config)
Assert-AsanaIntegration ((Get-FactoryAttentionEventKey -Event $nextEvents[0]) -eq $questionKey) 'A routine state update repeated the same Asana question.'
$questionState.tasks[0].asanaQuestion = $null
$closedEvents = @(Get-FactoryOperatorActionEvents -State $questionState -Config $config)
Assert-AsanaIntegration ($closedEvents[0].kind -eq 'blocked') 'A resolved Asana question remained an active terminal question.'

& {
    Set-StrictMode -Version 2.0
    $fieldWithoutValue = [pscustomobject]@{ gid = [string]$config.asana.fields.factory; name = 'Factory' }
    $taskWithoutValue = [pscustomobject]@{ custom_fields = @($fieldWithoutValue) }
    Assert-AsanaIntegration ((Get-FactoryAsanaField -Task $taskWithoutValue -Gid ([string]$config.asana.fields.factory)) -eq '') 'An unset Asana field failed under strict mode.'
}

& {
    Set-StrictMode -Version 2.0
    $onePage = @(Get-FactoryAsanaPages -Config $config -Path '/test-one-page')
    Assert-AsanaIntegration ($onePage.Count -eq 1 -and $onePage[0].gid -eq '123') 'A final Asana page without next_page failed.'
    $nullPage = @(Get-FactoryAsanaPages -Config $config -Path '/test-null-page')
    Assert-AsanaIntegration ($nullPage.Count -eq 1 -and $nullPage[0].gid -eq 'only') 'A null Asana next_page failed.'
    $twoPages = @(Get-FactoryAsanaPages -Config $config -Path '/test-pagination')
    Assert-AsanaIntegration (($twoPages.gid -join ',') -eq 'first,second') 'Asana pagination skipped a page.'
}

$source = Get-Content -LiteralPath (Join-Path $PluginRoot 'scripts\asana-poller.ps1') -Raw
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$parseErrors)
Assert-AsanaIntegration (@($parseErrors).Count -eq 0) 'Asana poller does not parse.'
foreach ($name in @('Get-AsanaPriorityRank', 'Get-AutopilotTickets')) {
    $functionAst = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true))[0]
    Assert-AsanaIntegration ($null -ne $functionAst) "Missing poller function $name."
    . ([scriptblock]::Create($functionAst.Extent.Text))
}
& {
    Set-StrictMode -Version 2.0
    $priorityWithoutValue = [pscustomobject]@{ custom_fields = @([pscustomobject]@{ name = 'Priority' }) }
    Assert-AsanaIntegration ((Get-AsanaPriorityRank -Task $priorityWithoutValue) -eq 3) 'An unset Priority field failed under strict mode.'
}

function New-ReadyFixture {
    param([string]$Gid, [string]$Priority, [string]$CreatedAt, [bool]$Completed = $false)
    $customFields = @()
    if ($Priority) {
        $customFields += [pscustomobject]@{
            gid = 'priority-field'; name = 'Priority'
            enum_value = [pscustomobject]@{ gid = 'priority-option'; name = $Priority }
        }
    }
    return [pscustomobject]@{ gid = $Gid; created_at = $CreatedAt; completed = $Completed; custom_fields = $customFields }
}

$script:readyFixtures = @(
    (New-ReadyFixture -Gid '1' -Priority 'Low' -CreatedAt '2026-10-15T00:00:00Z'),
    (New-ReadyFixture -Gid '2' -Priority 'High' -CreatedAt '2026-10-16T00:00:00Z'),
    (New-ReadyFixture -Gid '3' -Priority '' -CreatedAt '2026-10-14T00:00:00Z'),
    (New-ReadyFixture -Gid '4' -Priority 'Medium' -CreatedAt '2026-10-13T00:00:00Z'),
    (New-ReadyFixture -Gid '5' -Priority 'High' -CreatedAt '2026-10-12T00:00:00Z'),
    (New-ReadyFixture -Gid '6' -Priority 'High' -CreatedAt '2026-10-11T00:00:00Z' -Completed $true)
)
$script:searchFailure = $false
$script:seenPaths = New-Object Collections.Generic.List[string]
function Get-FactoryAsanaPages {
    param($Config, [string]$Path)
    $script:seenPaths.Add($Path)
    if ($script:searchFailure -and $Path -like '/workspaces/*') { throw 'Search unavailable.' }
    return $script:readyFixtures
}

$ordered = @(Get-AutopilotTickets -Config $config | ForEach-Object { [string]$_.gid })
Assert-AsanaIntegration (($ordered -join ',') -eq '5,2,4,1,3') 'Board tickets were not sorted by priority then creation time.'
Assert-AsanaIntegration ($script:seenPaths[0] -like '/workspaces/*/tasks/search*') 'Poller did not use Asana search.'
Assert-AsanaIntegration ($script:seenPaths[0] -notmatch 'custom_fields\.30|\.value=31') 'The board listing still filters on the retired Factory field.'
$script:searchFailure = $true
$script:seenPaths.Clear()
$ordered = @(Get-AutopilotTickets -Config $config | ForEach-Object { [string]$_.gid })
Assert-AsanaIntegration (($ordered -join ',') -eq '5,2,4,1,3') 'Fallback task query changed the ticket ordering.'
Assert-AsanaIntegration ($script:seenPaths[1] -like '/projects/*/tasks*') 'Poller did not fall back to project tasks.'

$rockSource = Get-Content -LiteralPath (Join-Path $PluginRoot 'rock-cycle.ps1') -Raw
$rockAst = [Management.Automation.Language.Parser]::ParseInput($rockSource, [ref]$tokens, [ref]$parseErrors)
Assert-AsanaIntegration (@($parseErrors).Count -eq 0) 'Rock launcher does not parse.'
foreach ($name in @('ConvertTo-RockTimestamp', 'Get-RockLockStatus', 'Test-RockAfter', 'Get-RockInstancePaths', 'Get-RockPauseControl', 'Test-RockEpicUrl', 'Select-RockOrchestrators', 'Write-RockStateAtomic')) {
    $functionAst = @($rockAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true))[0]
    Assert-AsanaIntegration ($null -ne $functionAst) "Missing rock launcher function $name."
    . ([scriptblock]::Create($functionAst.Extent.Text))
}
$stateTestDir = Join-Path ([IO.Path]::GetTempPath()) ("rock-state-test-$([Guid]::NewGuid().ToString('N'))")
$stateTestPath = Join-Path $stateTestDir 'state.json'
try {
    Write-RockStateAtomic -Path $stateTestPath -Value ([ordered]@{ lastRunEnd = '2026-10-17T10:00:00Z'; lastDailyRun = '2026-10-17' })
    $firstState = [IO.File]::ReadAllText($stateTestPath) | ConvertFrom-Json -DateKind String
    Assert-AsanaIntegration ((ConvertTo-RockTimestamp -Value $firstState.lastRunEnd) -eq (ConvertTo-RockTimestamp -Value '2026-10-17T10:00:00Z')) 'Rock state could not be written without a factory mutex.'
    Write-RockStateAtomic -Path $stateTestPath -Value ([ordered]@{ lastRunEnd = '2026-10-17T11:00:00Z'; lastDailyRun = '2026-10-17' })
    $secondState = [IO.File]::ReadAllText($stateTestPath) | ConvertFrom-Json -DateKind String
    Assert-AsanaIntegration ((ConvertTo-RockTimestamp -Value $secondState.lastRunEnd) -eq (ConvertTo-RockTimestamp -Value '2026-10-17T11:00:00Z')) 'Rock state replacement failed.'
} finally {
    foreach ($path in @($stateTestPath, "$stateTestPath.previous.bak")) {
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
    if ([IO.Directory]::Exists($stateTestDir)) { [IO.Directory]::Delete($stateTestDir) }
}
$lockFile = Join-Path ([IO.Path]::GetTempPath()) ("rock-lock-test-$([Guid]::NewGuid().ToString('N')).json")
try {
    Assert-AsanaIntegration ((Get-RockLockStatus -Path $lockFile -StaleMinutes 60) -eq 'absent') 'An absent rock lock was treated as busy.'
    [IO.File]::WriteAllText($lockFile, (@{ pid = $PID; startedAt = [DateTimeOffset]::UtcNow.ToString('o') } | ConvertTo-Json -EscapeHandling EscapeHtml))
    Assert-AsanaIntegration ((Get-RockLockStatus -Path $lockFile -StaleMinutes 60) -eq 'busy') 'A live rock lock was ignored.'
    [IO.File]::WriteAllText($lockFile, (@{ pid = 2147483647; startedAt = [DateTimeOffset]::UtcNow.ToString('o') } | ConvertTo-Json -EscapeHandling EscapeHtml))
    Assert-AsanaIntegration ((Get-RockLockStatus -Path $lockFile -StaleMinutes 60) -eq 'stale') 'A dead rock lock was not reclaimed.'
} finally { Remove-Item -LiteralPath $lockFile -Force -ErrorAction SilentlyContinue }
$boundary = [DateTimeOffset]::Parse('2026-10-17T10:00:00Z')
Assert-AsanaIntegration (Test-RockAfter -Value '2026-10-17T10:00:01Z' -Boundary $boundary) 'A new Asana change was missed.'
Assert-AsanaIntegration (-not (Test-RockAfter -Value '2026-10-17T10:00:00Z' -Boundary $boundary)) 'The last run boundary retriggered a cycle.'
$firstPaths = Get-RockInstancePaths -StateRoot ([IO.Path]::GetTempPath()) -Name 'alpha' -EpicGid '9000000000000017'
$secondPaths = Get-RockInstancePaths -StateRoot ([IO.Path]::GetTempPath()) -Name 'beta' -EpicGid '9000000000000019'
Assert-AsanaIntegration ($firstPaths.stateDir -ne $secondPaths.stateDir) 'Different epics share rock state.'
Assert-AsanaIntegration ($firstPaths.mutexName -ne $secondPaths.mutexName) 'Different epics share a rock mutex.'
Assert-AsanaIntegration ($firstPaths.stateDir -like '*\alpha') 'Rock state directory does not use the orchestrator name.'
$rockConfig = Get-Content -LiteralPath (Join-Path $PluginRoot 'rock-cycle.example.json') -Raw | ConvertFrom-Json -DateKind String
Assert-AsanaIntegration ('mcp__claude_ai_Asana__get_task' -in @($rockConfig.allowedTools)) 'Claude.ai Asana read tool is missing from the allowlist.'
Assert-AsanaIntegration ('mcp__claude_ai_Asana__add_comment' -in @($rockConfig.allowedTools)) 'Claude.ai Asana comment tool is missing from the allowlist.'
$rockOrchestrators = @(
    [pscustomobject]@{ name = 'alpha'; epicGid = '100'; epicUrl = 'https://app.asana.com/1/1/project/2/task/100' },
    [pscustomobject]@{ name = 'beta'; epicGid = '200'; epicUrl = 'https://app.asana.com/1/1/project/2/task/200' }
)
Assert-AsanaIntegration (@($rockConfig.orchestrators).Count -eq 0 -and -not $rockConfig.operatorGid) 'The distributed ROCK example contains operator data.'
foreach ($orchestrator in $rockOrchestrators) {
    Assert-AsanaIntegration (Test-RockEpicUrl -Url $orchestrator.epicUrl -EpicGid $orchestrator.epicGid) "Bad epic URL for $($orchestrator.name)."
}
$sharedDependents = @(
    [pscustomobject]@{ gid = '100' },
    [pscustomobject]@{ gid = '200' }
)
$selected = Select-RockOrchestrators -Orchestrators $rockOrchestrators -TaskGid '9000000000000016' -Dependents $sharedDependents
Assert-AsanaIntegration ((@($selected.items).name -join ',') -eq 'alpha,beta' -and -not $selected.fallback) 'Shared task did not wake both orchestrators.'
$selected = Select-RockOrchestrators -Orchestrators $rockOrchestrators -TaskGid 'alpha-only' -Dependents @([pscustomobject]@{ gid = '100' })
Assert-AsanaIntegration ((@($selected.items).name -join ',') -eq 'alpha') 'Alpha-only task woke beta.'
$selected = Select-RockOrchestrators -Orchestrators $rockOrchestrators -TaskGid 'unknown' -Dependents @()
Assert-AsanaIntegration (@($selected.items).Count -eq 2 -and $selected.fallback) 'Unknown task did not fall back to change checks for both.'
$selected = Select-RockOrchestrators -Orchestrators $rockOrchestrators -EpicName 'beta'
Assert-AsanaIntegration ((@($selected.items).name -join ',') -eq 'beta') 'Explicit -Epic selected the wrong orchestrator.'
$stories = @(
    [pscustomobject]@{ gid = '1'; created_at = '2026-10-17T09:00:00Z'; created_by = [pscustomobject]@{ gid = '9000000000000009' }; text = '/pause' },
    [pscustomobject]@{ gid = '2'; created_at = '2026-10-17T10:00:00Z'; created_by = [pscustomobject]@{ gid = '9000000000000009' }; text = '[beta-orchestrator] /resume' }
)
Assert-AsanaIntegration ((Get-RockPauseControl -Stories $stories -OperatorGid '9000000000000009') -eq 'paused') 'Tagged orchestrator control changed pause state.'
$stories += [pscustomobject]@{ gid = '3'; created_at = '2026-10-17T11:00:00Z'; created_by = [pscustomobject]@{ gid = '9000000000000009' }; text = '/resume' }
Assert-AsanaIntegration ((Get-RockPauseControl -Stories $stories -OperatorGid '9000000000000009') -eq 'resumed') 'Untagged operator resume was ignored.'

$config.launcher.path = Join-Path $PluginRoot 'rock-cycle.ps1'
$script:launchArgs = New-Object Collections.Generic.List[string]
function ConvertTo-FactoryWindowsArgument { param([string]$Value) return '"' + $Value + '"' }
function Start-Process {
    param([string]$FilePath, [string]$WindowStyle, [string]$ArgumentList, [switch]$PassThru)
    $script:launchArgs.Add($ArgumentList)
    return [pscustomobject]@{ Id = 1 }
}
Start-FactoryRockCycle -Config $config -Reason 'Done' -Gid '123'
Assert-AsanaIntegration ($script:launchArgs.Count -eq 1) 'Factory wake-up started multiple rock launchers.'
Assert-AsanaIntegration ($script:launchArgs[0] -like '*-Task*123*' -and $script:launchArgs[0] -notlike '*-EpicGid*') 'Factory wake-up did not delegate task selection to rock-cycle.'

foreach ($scriptName in @('rock-cycle.ps1', 'install-rock-cycle-task.ps1')) {
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = (Get-Process -Id $PID).Path
    $scriptPath = Join-Path $PluginRoot $scriptName
    $startInfo.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -ConfigPath "{1}"' -f $scriptPath, (Join-Path $PluginRoot 'missing-rock-config.json')
    $startInfo.WorkingDirectory = [IO.Path]::GetTempPath()
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($startInfo)
    $output = $process.StandardOutput.ReadToEnd() + $process.StandardError.ReadToEnd()
    $process.WaitForExit()
    Assert-AsanaIntegration ($process.ExitCode -ne 0 -and $output -match 'Rock config not found') "$scriptName failed before checking its config path."
}

$answerTestRoot = Join-Path ([IO.Path]::GetTempPath()) ("factory-asana-answer-$([Guid]::NewGuid().ToString('N'))")
$answerRepo = Join-Path $answerTestRoot 'repo'
$answerWorktree = Join-Path $answerTestRoot 'worker'
$previousFactoryHome = $env:CLAUDE_FACTORY_HOME
$previousTestToken = [Environment]::GetEnvironmentVariable('FACTORY_ASANA_TEST_TOKEN')
try {
    New-Item -ItemType Directory -Path $answerRepo -Force | Out-Null
    New-Item -ItemType Directory -Path $answerWorktree -Force | Out-Null
    & git -C $answerRepo init -q
    if ($LASTEXITCODE -ne 0) { throw 'Could not create isolated Asana answer test repository.' }
    $env:CLAUDE_FACTORY_HOME = Join-Path $answerTestRoot 'runtime'
    [Environment]::SetEnvironmentVariable('FACTORY_ASANA_TEST_TOKEN', 'unit-test-token')
    $answerContext = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $answerRepo -Initialize | ConvertFrom-Json -DateKind String
    $answerConfig = Read-FactoryJson -Path $answerContext.configPath
    $answerConfig.asana.tokenEnv = 'FACTORY_ASANA_TEST_TOKEN'
    $answerConfig.asana.operatorGid = '456'
    $answerConfig.asana.workspace = '10'; $answerConfig.asana.project = '20'
    $answerConfig.asana.fields.factory = '30'
    $answerConfig.asana.fields.question = '31'
    $answerConfig.asana.fields.taken = '32'
    Write-FactoryJsonAtomic -Path $answerContext.configPath -Value $answerConfig
    $answerMutex = Enter-FactoryMutex -ProjectKey ([string]$answerContext.projectKey)
    try {
        $answerState = Read-FactoryJson -Path $answerContext.statePath
        Set-FactoryProperty -Target $answerState -Name 'tasks' -Value @([pscustomobject]@{
            id = '123'; title = 'Asana question'; status = 'blocked'; asanaMode = $true
            worktree = $answerWorktree; brief = 'Finish the Asana task.'; attempts = 1
            commit = $null; workerResult = [pscustomobject]@{ status = 'blocked' }
            asanaState = 'Question'; asanaQuestion = [pscustomobject]@{
                storyGid = 'question-story-1'; askedAt = '2026-10-17T10:00:00Z'
                text = 'QUESTION (factory): A or B?'; lastPolledAt = '2026-10-17T10:05:00Z'
            }
        })
        Write-FactoryJsonAtomic -Path $answerContext.statePath -Value $answerState
    } finally { Exit-FactoryMutex -Mutex $answerMutex }

    $global:FactoryAsanaAnswerTest = [pscustomobject]@{
        factoryValue = [string]$answerConfig.asana.fields.question
        comments = New-Object Collections.Generic.List[object]
        posts = 0
    }
    function Invoke-RestMethod {
        param($Uri, $Method, $Headers, $ErrorAction, $ContentType, $Body)
        $requestPath = ([uri]$Uri).AbsolutePath
        if ($requestPath -eq '/api/1.0/tasks/123' -and $Method -eq 'GET') {
            return [pscustomobject]@{ data = [pscustomobject]@{
                name = 'Asana question'; permalink_url = 'https://app.asana.com/0/project/123'
                custom_fields = @([pscustomobject]@{
                    gid = [string]$answerConfig.asana.fields.factory
                    enum_value = [pscustomobject]@{ gid = [string]$global:FactoryAsanaAnswerTest.factoryValue }
                })
            } }
        }
        if ($requestPath -eq '/api/1.0/tasks/123/stories' -and $Method -eq 'GET') {
            return [pscustomobject]@{ data = @($global:FactoryAsanaAnswerTest.comments.ToArray()) }
        }
        if ($requestPath -eq '/api/1.0/tasks/123/stories' -and $Method -eq 'POST') {
            $payload = $Body | ConvertFrom-Json -DateKind String
            $global:FactoryAsanaAnswerTest.posts++
            $comment = [pscustomobject]@{
                gid = "answer-$($global:FactoryAsanaAnswerTest.posts)"; text = [string]$payload.data.text
                created_by = [pscustomobject]@{ gid = '456' }
                created_at = '2026-10-17T10:06:00Z'; resource_subtype = 'comment_added'
            }
            $global:FactoryAsanaAnswerTest.comments.Add($comment)
            return [pscustomobject]@{ data = $comment }
        }
        if ($requestPath -eq '/api/1.0/tasks/123' -and $Method -eq 'PUT') {
            $payload = $Body | ConvertFrom-Json -DateKind String
            $field = [string]$answerConfig.asana.fields.factory
            $global:FactoryAsanaAnswerTest.factoryValue = [string]$payload.data.custom_fields.$field
            return [pscustomobject]@{ data = [pscustomobject]@{} }
        }
        if ($requestPath -eq '/api/1.0/sections/42/addTask' -and $Method -eq 'POST') { return [pscustomobject]@{ data = [pscustomobject]@{} } }
        throw "Unexpected isolated Asana request: $Method $requestPath"
    }
    $firstAnswer = @(& (Join-Path $PluginRoot 'factory.ps1') answer '123' --text 'A' -Repository $answerRepo -NoReconcile)
    Assert-AsanaIntegration ($global:FactoryAsanaAnswerTest.posts -eq 1 -and $global:FactoryAsanaAnswerTest.factoryValue -eq [string]$answerConfig.asana.fields.taken) 'Terminal answer did not post once and return Asana to Taken.'
    $answerState = Read-FactoryJson -Path $answerContext.statePath
    Assert-AsanaIntegration ($answerState.tasks[0].asanaState -eq 'Taken' -and $null -eq $answerState.tasks[0].asanaQuestion.lastPolledAt) 'Terminal answer did not request an immediate Asana sync.'
    $secondAnswer = @(& (Join-Path $PluginRoot 'factory.ps1') answer '123' --text 'A' -Repository $answerRepo -NoReconcile)
    Assert-AsanaIntegration ($global:FactoryAsanaAnswerTest.posts -eq 1 -and ($secondAnswer -join ' ') -match 'already posted') 'Repeating a terminal answer posted a duplicate comment.'
    $answerTaskScript = Join-Path $PluginRoot 'scripts\answer-task.ps1'
    $directAnswerError = ''
    try { $null = & $answerTaskScript -Repository $answerRepo -TaskId '123' -Text 'A' -Mode auto }
    catch { $directAnswerError = $_.Exception.Message }
    Assert-AsanaIntegration ($directAnswerError -match 'Use factory answer') 'Direct answer bypassed the pending Asana question.'
    $syncOutput = @(& (Join-Path $PluginRoot 'scripts\asana-sync.ps1') -Repository $answerRepo)
    $resumedState = Read-FactoryJson -Path $answerContext.statePath
    Assert-AsanaIntegration ($resumedState.tasks[0].status -eq 'queued' -and $null -eq $resumedState.tasks[0].asanaQuestion -and
        (Test-Path -LiteralPath (Join-Path $answerWorktree 'FACTORY-DECISIONS.md'))) 'Asana sync could not resume a worker with a blocked FACTORY_RESULT.'

    # DONE reports the recorded scan. A worker's claimed pass is not listed.
    $answerConfig.asana.fields.done = '33'; $answerConfig.asana.fields.resolution = '36'; $answerConfig.asana.fields.resolutionFixed = '37'
    $answerConfig.asana.sections.done = '42'
    Write-FactoryJsonAtomic -Path $answerContext.configPath -Value $answerConfig
    foreach ($case in @(
        @{ status = 'skipped'; summary = 'not configured for this repo'; commit = 'a' * 40; expected = 'Security: skipped - not configured for this repo (commit aaaaaaaa, attempt 1)' }
        @{ status = 'passed'; summary = 'Summary: clean'; commit = 'c' * 40; expected = "Security: stale - the 'passed' result for commit cccccccc, attempt 1 does not cover the current commit and attempt" }
    )) {
        $global:FactoryAsanaAnswerTest.comments.Clear()
        $answerMutex = Enter-FactoryMutex -ProjectKey ([string]$answerContext.projectKey)
        try {
            $doneState = Read-FactoryJson -Path $answerContext.statePath
            $doneState.tasks = @([pscustomobject]@{
                id = '123'; title = 'Asana done'; status = 'done'; asanaMode = $true; asanaSyncedState = ''; attempts = 1; commit = 'a' * 40
                security = [pscustomobject]@{ status = $case.status; summary = $case.summary; exitCode = 0; commit = $case.commit; attempt = 1 }
                workerResult = [pscustomobject]@{ commit = 'a' * 40; tests = @(
                    [pscustomobject]@{ name = 'Unit'; command = 'phpunit'; status = 'passed' }
                    [pscustomobject]@{ name = 'Claimed scan'; command = 'security-check.ps1'; status = 'passed' }) }
            })
            Write-FactoryJsonAtomic -Path $answerContext.statePath -Value $doneState
        } finally { Exit-FactoryMutex -Mutex $answerMutex }
        $null = & (Join-Path $PluginRoot 'scripts\asana-sync.ps1') -Repository $answerRepo
        $done = [string]$global:FactoryAsanaAnswerTest.comments[0].text
        Assert-AsanaIntegration ($global:FactoryAsanaAnswerTest.comments.Count -eq 1 -and $done.Contains("Tests: Unit: passed`n$($case.expected)`n") -and
            -not $done.Contains('Claimed scan')) "DONE misreported the security check: $done"
    }
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousFactoryHome
    [Environment]::SetEnvironmentVariable('FACTORY_ASANA_TEST_TOKEN', $previousTestToken)
    Remove-Item Function:\Invoke-RestMethod -ErrorAction SilentlyContinue
    Remove-Variable -Name FactoryAsanaAnswerTest -Scope Global -ErrorAction SilentlyContinue
    $resolvedTemp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    $resolvedAnswerRoot = [IO.Path]::GetFullPath($answerTestRoot)
    if ($resolvedAnswerRoot.StartsWith($resolvedTemp, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $resolvedAnswerRoot)) {
        Remove-Item -LiteralPath $resolvedAnswerRoot -Recurse -Force
    }
}

Write-Host 'Asana integration tests passed (fields, routing, rock selection, terminal questions and worker resume).' -ForegroundColor Green

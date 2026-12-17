#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')

function Assert-LocalIntake {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-local-file-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixtureRoot 'repository'
$inputDirectory = Join-Path $fixtureRoot 'specifications'
$savedRuntime = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'runtime'

function Invoke-LocalNew {
    param([string[]]$Tokens = @(), [string]$Directory = $inputDirectory, [string]$ShellCommand = 'pwsh')
    return Invoke-FactoryNativeProcess -Command $ShellCommand -WorkingDirectory $Directory -Arguments (@(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PluginRoot 'factory.ps1'),
        'new', '-Repository', $repository
    ) + $Tokens)
}

function Invoke-DirectPowerShellFactory {
    param([string]$Arguments)
    $factory = (Join-Path $PluginRoot 'factory.ps1').Replace("'", "''")
    $repo = $repository.Replace("'", "''")
    # PowerShell treats everything following an unquoted -- as positional.
    $command = "& '$factory' -Repository '$repo' $Arguments"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    return Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-EncodedCommand', $encoded) -WorkingDirectory $inputDirectory
}

function Get-AddedLocalTask {
    param($Result)
    Assert-LocalIntake ($Result.exitCode -eq 0) "Local intake failed: $($Result.output)"
    $id = [regex]::Match($Result.stdout, 'local:[0-9]{8}-[0-9]{6}-[0-9a-f]{8}').Value
    Assert-LocalIntake ([bool]$id) "Intake did not print a task ID: $($Result.output)"
    $matches = @((Read-FactoryJson $context.statePath).tasks | Where-Object { $_.id -eq $id })
    Assert-LocalIntake ($matches.Count -eq 1) 'Intake did not create exactly one matching task.'
    return $matches[0]
}

try {
    New-Item -ItemType Directory -Path $repository, $inputDirectory -Force | Out-Null
    & git init --quiet $repository
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the local intake fixture.' }
    $context = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $config.nativeScheduler.enabled = $false
    $config.nativeScheduler.startWithOrchestrator = $false
    Write-FactoryJsonAtomic $context.configPath $config

    $before = [IO.File]::ReadAllText($context.statePath)
    $help = Invoke-DirectPowerShellFactory 'new --help'
    Assert-LocalIntake ($help.exitCode -eq 0 -and $help.stdout -match 'factory new \[--auto\]' -and $help.stdout -notmatch 'Local task added') "new --help did not show usage: $($help.output)"
    Assert-LocalIntake ([IO.File]::ReadAllText($context.statePath) -ceq $before) 'new --help changed the task ledger.'
    # Help and invalid options must resolve before project discovery or intake.
    $entry = Join-Path $PluginRoot 'factory.ps1'
    $noProject = @('-NoProfile', '-File', $entry, '-Repository', $inputDirectory)
    foreach ($topic in @('new', 'add', 'status', 'wait', 'reject')) {
        $help = Invoke-FactoryNativeProcess pwsh ($noProject + @($topic, '--help'))
        Assert-LocalIntake ($help.exitCode -eq 0 -and $help.stdout -match "factory $topic\b") "No offline help for $topic --help: $($help.output)"
    }
    foreach ($case in @(
        @{ tokens = @('new', '--typo'); usage = '--auto' },
        @{ tokens = @('new', 'some text', '--typo'); usage = '--auto' },
        @{ tokens = @('new', '--limit', '3'); usage = '--auto'; option = '--limit' },
        @{ tokens = @('add', '--typo'); usage = '--file' },
        @{ tokens = @('add', '--file', 'missing.json', '--typo'); usage = '--force' }
    )) {
        $result = Invoke-FactoryNativeProcess pwsh ($noProject + $case.tokens)
        $option = if ($case.ContainsKey('option')) { $case.option } else { '--typo' }
        Assert-LocalIntake ($result.exitCode -ne 0 -and $result.output.Contains($option) -and $result.output.Contains($case.usage)) "Bad option did not list valid options: $($case.tokens) => $($result.output)"
    }
    $invalid = Invoke-DirectPowerShellFactory 'new --auto --typo'
    Assert-LocalIntake ($invalid.exitCode -ne 0 -and $invalid.output -match '--typo' -and $invalid.output -match '--auto') 'PowerShell accepted a typo after --auto.'
    Assert-LocalIntake ([IO.File]::ReadAllText($context.statePath) -ceq $before) 'Invalid options changed the task ledger.'

    $task = Get-AddedLocalTask (Invoke-DirectPowerShellFactory 'new -- --help')
    Assert-LocalIntake ($task.brief -ceq '--help' -and $task.startMode -eq 'interactive') 'PowerShell lost a literal --help.'
    $task = Get-AddedLocalTask (Invoke-DirectPowerShellFactory 'new --auto -- --typo --force')
    Assert-LocalIntake ($task.brief -ceq '--typo --force' -and $task.startMode -eq 'auto') 'PowerShell did not stop option parsing after --.'
    $task = Get-AddedLocalTask (Invoke-LocalNew -Tokens @('--', '--auto', '-Keep', '--help'))
    Assert-LocalIntake ($task.brief -ceq '--auto -Keep --help' -and $task.startMode -eq 'interactive') 'pwsh -File changed literal options into switches.'
    $task = Get-AddedLocalTask (Invoke-LocalNew -Tokens @('--', '--force'))
    Assert-LocalIntake ($task.brief -ceq '--force') 'The enqueue process interpreted literal text as a switch.'

    # Simulate the sessionless interval while the launcher prepares a worktree.
    # The test process stands in for the launcher. No agent executable is used.
    $worktree = Join-Path $context.worktreeRoot 'preparing'
    $null = New-Item -ItemType Directory -Path $worktree
    $marker = Join-Path $worktree 'keep.txt'
    [IO.File]::WriteAllText($marker, 'preparing')
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $launch = Get-FactoryTask $state $task.id
        $launch.worktree = $worktree
        $launch.status = 'starting'
        $launch.launchStartedAt = [DateTime]::UtcNow.AddMinutes(-10).ToString('o')
        $launch.launchProcessId = $PID
        $launch.launchProcessStartTimeUtc = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $stub = Join-Path $fixtureRoot 'no-agent.exe'
    $reject = @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/reject-task.ps1'),
        '-Repository', $repository, '-TaskId', $task.id, '-ClaudeCommand', $stub, '-CodexCommand', $stub)
    foreach ($reconcile in @($false, $true)) {
        if ($reconcile) {
            # The CLI reconciles first. A timeout alone cannot prove that the launcher exited.
            $null = & (Join-Path $PluginRoot 'scripts/reconcile-worker-sessions.ps1') -Repository $repository -ProjectContext $context -ClaudeCommand $stub -CodexCommand $stub
            $timedOut = Get-FactoryTask (Read-FactoryJson $context.statePath) $task.id
            Assert-LocalIntake ($timedOut.status -eq 'failed' -and $timedOut.launchProcessId -eq $PID) 'Timeout did not preserve the live launcher identity.'
        }
        $before = [IO.File]::ReadAllText($context.statePath)
        $result = Invoke-FactoryNativeProcess pwsh ($reject + '-Yes')
        Assert-LocalIntake ($result.exitCode -ne 0 -and $result.output -match 'active launcher') "Reject did not refuse a live launcher: $($result.output)"
        Assert-LocalIntake ([IO.File]::ReadAllText($context.statePath) -ceq $before -and [IO.File]::ReadAllText($marker) -ceq 'preparing') 'Reject disturbed a preparing task.'
    }
    $timedOut.launchProcessStartTimeUtc = [DateTime]::UtcNow.AddDays(-1).ToString('o')
    Assert-LocalIntake (-not (Test-FactoryTaskLauncherActive -Task $timedOut)) 'A reused PID was mistaken for a live launcher.'

    $specPath = Join-Path $inputDirectory 'TASK-REPORTS-UI-011.md'
    # Avoid source-file encoding assumptions in Windows PowerShell 5.1 tests.
    $unicode = -join ([char[]]@(0x0417, 0x0430, 0x0434, 0x0430, 0x0447, 0x0430))
    $spec = "`r`n# A heading that must not become the title`r`n  $unicode `"quoted`" ``code`` `$variable  `r`n`r`n"
    [IO.File]::WriteAllText($specPath, $spec, $script:FactoryUtf8NoBom)
    $sourceBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($specPath))

    $result = Invoke-LocalNew -Tokens @($specPath)
    $task = Get-AddedLocalTask $result
    Assert-LocalIntake ($task.title -ceq 'TASK-REPORTS-UI-011') 'The default title did not come from the filename stem.'
    Assert-LocalIntake ($task.brief -ceq $spec) 'File contents or whitespace were changed.'
    Assert-LocalIntake ($task.startMode -eq 'interactive' -and $task.status -eq 'queued') 'File intake changed the default planning mode.'
    Assert-LocalIntake ($task.source.adapter -eq 'local' -and -not $task.agentId) 'File intake did not use the native local task path.'
    Assert-LocalIntake ($result.stdout -notmatch 'The worker will ask what') 'A file task was reported as an empty worker.'
    $shortCode = ($task.id -split '-')[-1]
    $separator = ' ' + [char]0x00B7 + ' '
    $label = Get-FactoryOrchestratorAlias -Config $config -Context $context
    $workerPrefix = $label + $separator
    Assert-LocalIntake ((Get-FactoryWorkerSessionName -TaskId $task.id -Title $task.title -Config $config -Context $context) -ceq ($workerPrefix + $shortCode + $separator + 'task-reports-ui-011')) 'File intake did not produce the expected project-labelled worker name.'

    $customTitle = "$unicode reports UI"
    $task = Get-AddedLocalTask (Invoke-LocalNew -Tokens @($specPath, $customTitle))
    Assert-LocalIntake ($task.title -ceq $customTitle -and $task.brief -ceq $spec) 'The optional title changed the file brief or was lost.'

    $relativeFile = "spec [011] $unicode.v2.md"
    [IO.File]::WriteAllText((Join-Path $inputDirectory $relativeFile), $spec, $script:FactoryUtf8NoBom)
    $task = Get-AddedLocalTask (Invoke-LocalNew -Tokens @(".\$relativeFile"))
    Assert-LocalIntake ($task.title -ceq "spec [011] $unicode.v2" -and $task.brief -ceq $spec) 'Relative/literal paths, Unicode or multi-dot filename stems failed.'
    if (Get-Command pwsh -ErrorAction SilentlyContinue) {
        $task = Get-AddedLocalTask (Invoke-LocalNew -ShellCommand 'pwsh' -Tokens @(".\$relativeFile", $customTitle))
        Assert-LocalIntake ($task.title -ceq $customTitle -and $task.brief -ceq $spec) 'PowerShell 7 changed the file path, title or contents.'
    }

    $longStem = 'TASK-REPORTS-UI-011-' + ('long-description-' * 5).TrimEnd('-')
    $longNamePath = Join-Path $inputDirectory "$longStem.md"
    [IO.File]::WriteAllText($longNamePath, $spec, $script:FactoryUtf8NoBom)
    $task = Get-AddedLocalTask (Invoke-LocalNew -Tokens @($longNamePath))
    $workerName = Get-FactoryWorkerSessionName -TaskId $task.id -Title $task.title -Config $config -Context $context
    Assert-LocalIntake ($task.title -ceq $longStem -and $workerName.StartsWith($workerPrefix) -and $workerName.Length -le 64) 'A long filename escaped the compact worker-name cap.'

    $task = Get-AddedLocalTask (Invoke-LocalNew -Tokens @('--auto', $specPath, 'Immediate work'))
    Assert-LocalIntake ($task.startMode -eq 'auto' -and $task.title -eq 'Immediate work' -and $task.brief -ceq $spec) 'File-first --auto intake failed.'
    $directSpec = $specPath.Replace("'", "''")
    $task = Get-AddedLocalTask (Invoke-DirectPowerShellFactory "new --auto '$directSpec' 'Direct PowerShell'")
    Assert-LocalIntake ($task.startMode -eq 'auto' -and $task.title -eq 'Direct PowerShell' -and $task.brief -ceq $spec) 'In-process PowerShell treated --auto as a task title.'
    $task = Get-AddedLocalTask (Invoke-DirectPowerShellFactory "new --auto 'Fix the direct invocation'")
    Assert-LocalIntake ($task.startMode -eq 'auto' -and $task.title -eq 'Fix the direct invocation') 'In-process PowerShell lost inline --auto text.'
    $missingIntake = (Join-Path $inputDirectory 'missing-intake.json').Replace("'", "''")
    $missingImport = Invoke-DirectPowerShellFactory "add --file '$missingIntake'"
    Assert-LocalIntake ($missingImport.exitCode -ne 0 -and $missingImport.output -match 'Normalized intake does not exist') 'In-process PowerShell did not route --file to normalized intake.'
    $missingValue = Invoke-DirectPowerShellFactory 'add --file'
    Assert-LocalIntake ($missingValue.exitCode -ne 0 -and $missingValue.output -match 'requires one task.json path') 'Bare --file did not identify the missing value.'
    $task = Get-AddedLocalTask (Invoke-LocalNew -Tokens @($specPath, '-Auto'))
    Assert-LocalIntake ($task.startMode -eq 'auto' -and $task.title -eq 'TASK-REPORTS-UI-011') 'PowerShell -Auto file intake failed.'

    # Native intake must pass the path, not the file text, through process argv.
    # Quotes expand to more than the Windows 32767-character command-line limit.
    $longPath = Join-Path $inputDirectory 'large.txt'
    $longSpec = ('"' * 18000) + "`r`n"
    [IO.File]::WriteAllText($longPath, $longSpec, $script:FactoryUtf8NoBom)
    $task = Get-AddedLocalTask (Invoke-LocalNew -Tokens @($longPath))
    Assert-LocalIntake ($task.brief -ceq $longSpec) 'Large file content was truncated or passed through the command line.'
    $asanaSizedPath = Join-Path $inputDirectory 'asana-sized.md'
    $asanaSizedSpec = 'x' * 24585
    [IO.File]::WriteAllText($asanaSizedPath, $asanaSizedSpec, $script:FactoryUtf8NoBom)
    $task = Get-AddedLocalTask (Invoke-LocalNew -Tokens @($asanaSizedPath))
    Assert-LocalIntake ($task.brief -ceq $asanaSizedSpec) 'A groomed Asana-sized specification exceeded the intake limit.'
    Assert-LocalIntake ([Convert]::ToBase64String([IO.File]::ReadAllBytes($specPath)) -ceq $sourceBytes) 'Intake modified or consumed the source file.'

    $task = Get-AddedLocalTask (Invoke-LocalNew -Tokens @('Update README.md'))
    Assert-LocalIntake ($task.title -eq 'Update README.md' -and $task.brief -eq 'Update README.md') 'Inline task text was mistaken for a path.'
    $task = Get-AddedLocalTask (Invoke-LocalNew -Tokens @('--auto', 'Fix the profile export'))
    Assert-LocalIntake ($task.startMode -eq 'auto' -and $task.title -eq 'Fix the profile export') 'Inline automatic task compatibility broke.'
    $task = Get-AddedLocalTask (Invoke-LocalNew)
    Assert-LocalIntake ($task.title -eq 'Untitled local task' -and $task.startMode -eq 'interactive') 'Intentionally blank workers no longer work.'

    $emptyPath = Join-Path $inputDirectory 'empty.md'
    [IO.File]::WriteAllText($emptyPath, " `r`n`t", $script:FactoryUtf8NoBom)
    $oversizePath = Join-Path $inputDirectory 'too-large.md'
    [IO.File]::WriteAllText($oversizePath, ('x' * 50001), $script:FactoryUtf8NoBom)
    $invalidUtf8Path = Join-Path $inputDirectory 'invalid-utf8.md'
    [IO.File]::WriteAllBytes($invalidUtf8Path, [byte[]]@(0xFF, 0x80))
    $before = [IO.File]::ReadAllText($context.statePath)
    $invalidCases = @(
        @{ tokens = @((Join-Path $inputDirectory 'missing.md')); message = 'does not exist' },
        @{ tokens = @('missing.md'); message = 'does not exist' },
        @{ tokens = @($inputDirectory); message = 'not a file' },
        @{ tokens = @($emptyPath); message = 'empty' },
        @{ tokens = @($oversizePath); message = '50000' },
        @{ tokens = @($invalidUtf8Path); message = 'Unable to translate|Unable to decode' },
        @{ tokens = @('old title', $specPath); message = 'file goes first' },
        @{ tokens = @($specPath, 'unquoted', 'title'); message = 'Quote the title' },
        @{ tokens = @('--auto'); message = 'requires text or a file' },
        @{ tokens = @('--'); message = 'requires literal task text' }
    )
    foreach ($case in $invalidCases) {
        $result = Invoke-LocalNew -Tokens $case.tokens
        Assert-LocalIntake ($result.exitCode -ne 0 -and $result.output -match $case.message) "Invalid input did not fail clearly: $($case.tokens -join ' | ') => $($result.output)"
        Assert-LocalIntake ([IO.File]::ReadAllText($context.statePath) -ceq $before) 'Invalid file intake changed the task ledger.'
    }

    Write-Host 'Local intake tests passed (help, options, literal text, rejection during launch, file-first title, verbatim UTF-8, relative paths, auto, large specs, invalid input and blank tasks).'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedRuntime
    # Only isolated fixture state is created; no scheduler or real worker runs.
    # Retain it in the OS temporary directory for failure inspection.
}

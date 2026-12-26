#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
$savedPath = $env:PATH
. (Join-Path $PSScriptRoot 'worker-mcp.helpers.ps1')

function Invoke-ClaudeFixture {
    param([string]$Script, [string[]]$Arguments = @())
    return Invoke-FactoryNativeProcess pwsh (@('-NoProfile', '-File', (Join-Path $PluginRoot $Script)) + $Arguments) -WorkingDirectory $repository -TimeoutSeconds 120
}
function ConvertFrom-ClaudeDoctor {
    param($Run)
    Assert-WorkerMcp ($Run.exitCode -eq 0) "Doctor failed: $($Run.output)"
    $doctor = $Run.stdout | ConvertFrom-Json -DateKind String
    $checks = @{}
    foreach ($check in $doctor.checks) { $checks[$check.name] = $check }
    return [pscustomobject]@{ checks = $checks; failed = @($doctor.checks | Where-Object { $_.severity -eq 'required' -and -not $_.passed } | ForEach-Object name) -join ',' }
}

try {
    $native = Join-Path ([IO.Directory]::CreateDirectory((Join-Path $fixture 'win get')).FullName) 'claude.exe'
    $explicit = Join-Path ([IO.Directory]::CreateDirectory((Join-Path $fixture 'my tools')).FullName) 'chosen claude.exe'
    [IO.File]::Copy($env:CLAUDE_FACTORY_CLAUDE_COMMAND, $explicit)
    [IO.File]::Move($env:CLAUDE_FACTORY_CLAUDE_COMMAND, $native)
    $shim = Join-Path ([IO.Directory]::CreateDirectory((Join-Path $fixture 'nvs')).FullName) 'claude.ps1'
    $shimSentinel = Join-Path $fixture 'shim-started'
    [IO.File]::WriteAllText($shim, "[IO.File]::WriteAllText('$shimSentinel', 'started')")
    $base = @($savedPath.Split(';') | Where-Object {
        $dir = $_.Trim('"')
        $dir -and -not @('claude', 'claude.exe', 'claude.cmd', 'claude.bat', 'claude.ps1' | Where-Object { [IO.File]::Exists([IO.Path]::Combine($dir, $_)) }).Count
    })
    $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $null
    $env:PATH = (@((Split-Path -Parent $shim), (Split-Path -Parent $native)) + $base) -join ';'
    $calls = $env:CLAUDE_FACTORY_TEST_EXECUTABLE_LOG = Join-Path $fixture 'executables.tsv'
    Set-McpFixture ($common + @{
        nativeScheduler = [pscustomobject]@{ enabled = $false; startWithOrchestrator = $false }
        reviewer = [pscustomobject]@{ runtime = 'claude'; model = 'fixture' }
    })

    $doctorArguments = @('-Repository', $repository, '-CodexCommand', $env:CLAUDE_FACTORY_CODEX_COMMAND)
    $doctor = ConvertFrom-ClaudeDoctor (Invoke-ClaudeFixture 'scripts/factory-doctor.ps1' $doctorArguments)
    $detail = $doctor.checks.claudeExecutable.detail
    Assert-WorkerMcp (-not $doctor.failed) "A shadowing shim still fails doctor: $($doctor.failed)"
    Assert-WorkerMcp ($doctor.checks.claudeExecutable.passed -and $detail -ceq "$native, version $env:CLAUDE_FACTORY_TEST_VERSION (PATH; orchestrator, worker, reviewer)") "Doctor hides the selected executable or its version: $detail"
    $warning = $doctor.checks.claudeShims
    Assert-WorkerMcp (-not $warning.passed -and $warning.severity -eq 'warning' -and $warning.detail.Contains($shim)) "Doctor does not warn about the ignored shim: $($warning.detail)"
    Assert-WorkerMcp ($doctor.checks.reviewer.detail.Contains($native)) 'The reviewer check names another client.'

    $started = Start-McpWorker
    Assert-WorkerMcp ($started.run.exitCode -eq 0 -and $started.task.backgroundSession.id -eq 'test1234') "The worker did not start: $($started.run.output)"
    $rows = @(Get-FactoryClaudeAgentRows -ClaudeCommand claude)
    Assert-WorkerMcp (@($rows | Where-Object { (Get-FactoryNestedValue $_ 'id') -eq 'test1234' }).Count -eq 1) 'The session lookup did not find the started worker.'

    $start = Invoke-ClaudeFixture 'factory.ps1' @('start', '-Repository', $repository)
    Assert-WorkerMcp ($start.exitCode -eq 0 -and $start.stdout.Contains("Claude CLI: $native")) "The orchestrator did not start: $($start.output)"

    $nativeCalls = @([IO.File]::ReadAllLines($calls) | ForEach-Object { , $_.Split("`t") })
    $used = @($nativeCalls | ForEach-Object { $_[0] } | Sort-Object -Unique)
    Assert-WorkerMcp (($used -join '|') -ceq $native) "Factory used more than the intended executable: $($used -join ', ')"
    foreach ($operation in '^--version', '^agents --json', '^mcp list', '--agent factory:worker .*--bg', '--remote-control .*--bg', '^attach ') {
        Assert-WorkerMcp (@($nativeCalls | Where-Object { $_[1] -match $operation }).Count -gt 0) "The native executable was not used for '$operation'."
    }

    # Only a shim is left. Implicit calls stop with one cause, while an explicit
    # path still works, unless that client hangs. The commands are independent,
    # so run them together.
    $env:PATH = (@(Split-Path -Parent $shim) + $base) -join ';'
    [IO.File]::WriteAllText($calls, '')
    $hangCalls = Join-Path $fixture 'hang.tsv'
    $runs = @{}
    @(
        @{ name = 'explicit'; script = 'scripts/factory-doctor.ps1'; arguments = $doctorArguments + @('-ClaudeCommand', $explicit) }
        @{ name = 'hang'; script = 'scripts/factory-doctor.ps1'; arguments = $doctorArguments + @('-ClaudeCommand', $explicit)
            environment = @{ CLAUDE_FACTORY_TEST_VERSION = 'hang'; CLAUDE_FACTORY_TEST_EXECUTABLE_LOG = $hangCalls } }
        @{ name = 'terminal'; script = 'factory.ps1'; arguments = @('doctor') + $doctorArguments }
        @{ name = 'start'; script = 'factory.ps1'; arguments = @('start', '-Repository', $repository) }
    ) | ForEach-Object -ThrottleLimit 4 -Parallel {
        . (Join-Path $using:PluginRoot 'scripts/factory-common.ps1')
        $arguments = @('-NoProfile', '-File', (Join-Path $using:PluginRoot $_.script)) + $_.arguments
        $environment = if ($_['environment']) { $_['environment'] } else { @{} }
        @{ name = $_.name; run = Invoke-FactoryNativeProcess pwsh $arguments -WorkingDirectory $using:repository -TimeoutSeconds 120 -Environment $environment }
    } | ForEach-Object { $runs[$_.name] = $_.run }
    $doctor = ConvertFrom-ClaudeDoctor $runs.explicit
    Assert-WorkerMcp (-not $doctor.failed -and $doctor.checks.claudeExecutable.detail.StartsWith($explicit) -and -not $doctor.checks.ContainsKey('claudeShims')) 'Doctor did not use the explicit executable.'
    $doctor = ConvertFrom-ClaudeDoctor $runs.hang
    $detail = $doctor.checks.claudeExecutable.detail
    Assert-WorkerMcp ($doctor.failed -ceq 'claudeExecutable' -and $detail.StartsWith("$explicit did not answer --version: ") -and $detail.Contains('timed out after 30 seconds')) "Doctor does not explain a client that hangs: $($doctor.failed): $detail"
    $hung = @([IO.File]::ReadAllLines($hangCalls) | ForEach-Object { $_.Split("`t")[1] }) -join '|'
    Assert-WorkerMcp ($hung -ceq '--version') "Doctor called the hanging client again: $hung"
    $terminal = $runs.terminal
    $lines = $terminal.stdout -split '\r?\n'
    $failures = @($lines | Where-Object { $_.StartsWith('[FAIL]') })
    Assert-WorkerMcp ($terminal.exitCode -eq 2 -and $failures.Count -eq 1 -and $failures[0].StartsWith('[FAIL] claudeExecutable: ') -and
        $failures[0].Contains($shim) -and $failures[0].Contains('CLAUDE_FACTORY_CLAUDE_COMMAND')) "Doctor reports several causes or no remedy: $($terminal.output)"
    foreach ($name in 'claudeVersion', 'workerAgentResolution', 'agentView', 'reviewer', 'asanaConnector') {
        Assert-WorkerMcp ($lines -ccontains "[SKIP] ${name}: not checked; fix claudeExecutable first") "Doctor reports $name separately: $($terminal.output)"
    }
    $start = $runs.start
    Assert-WorkerMcp ($start.exitCode -ne 0 -and $start.output.Contains($shim)) "Start does not explain the shim: $($start.output)"
    $failed = Start-McpWorker
    Assert-WorkerMcp ($failed.run.exitCode -ne 0 -and $failed.run.output.Contains('claude.exe')) "The worker launch does not explain the shim: $($failed.run.output)"
    $used = @([IO.File]::ReadAllLines($calls) | ForEach-Object { $_.Split("`t")[0] } | Sort-Object -Unique)
    Assert-WorkerMcp (($used -join '|') -ceq $explicit -and -not [IO.File]::Exists($shimSentinel)) "Factory started a client without a usable selection: $($used -join ', ')"

    Write-Output 'Doctor, orchestrator, worker and session lookup agree on the native Claude executable.'
} finally {
    $env:PATH = $savedPath
    Restore-McpEnvironment
    Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
}
if ($env:PATH -cne $savedPath) { throw 'The fixture changed the process PATH.' }

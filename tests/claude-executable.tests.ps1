#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
$savedPath = $env:PATH
$savedDirectory = [Environment]::CurrentDirectory
. (Join-Path $PSScriptRoot 'worker-mcp.helpers.ps1')
. (Join-Path $PluginRoot 'scripts/reviewer.ps1')

function Get-ClaudeFailure {
    param([string]$Command, [bool]$OnWindows = $true)
    try { $null = Get-FactoryClaudeExecutable $Command $OnWindows } catch { return $_.Exception.Message }
    throw "Factory accepted an unusable Claude command: '$Command' with PATH $env:PATH"
}
function Assert-ClaudePath {
    param([string]$Command, [string]$Expected, [string]$Case)
    $found = Get-FactoryClaudeExecutable $Command
    Assert-WorkerMcp ($found.path -ceq $Expected) "$Case selected '$($found.path)' instead of '$Expected'."
    return $found
}

try {
    # The fixture has its own claude.exe. Keep it as the explicit selection and
    # give discovery separate folders, including one with a space in its name.
    $explicit = Join-Path ([IO.Directory]::CreateDirectory((Join-Path $fixture 'my tools')).FullName) 'chosen claude.exe'
    $native = Join-Path ([IO.Directory]::CreateDirectory((Join-Path $fixture 'win get')).FullName) 'claude.exe'
    $second = Join-Path ([IO.Directory]::CreateDirectory((Join-Path $fixture 'second')).FullName) 'claude.exe'
    foreach ($copy in $explicit, $native, $second) { [IO.File]::Copy($env:CLAUDE_FACTORY_CLAUDE_COMMAND, $copy) }
    $shims = [IO.Directory]::CreateDirectory((Join-Path $fixture 'nvs')).FullName
    $shimSentinel = Join-Path $fixture 'shim-started'
    $shim = Join-Path $shims 'claude.ps1'
    [IO.File]::WriteAllText($shim, "[IO.File]::WriteAllText('$shimSentinel', 'ps1')")
    [IO.File]::WriteAllText((Join-Path $shims 'claude.cmd'), "@echo cmd>`"$shimSentinel`"")
    [IO.File]::WriteAllText((Join-Path $shims 'claude'), 'echo sh')
    # Another name has a batch file in front of its native executable.
    [IO.File]::Copy((Join-Path $shims 'claude.cmd'), (Join-Path $shims 'mycl.cmd'))
    $named = Join-Path (Split-Path -Parent $second) 'mycl.exe'
    [IO.File]::Copy($second, $named)
    $base = @($savedPath.Split(';') | Where-Object {
        $dir = $_.Trim('"')
        $dir -and -not @('claude', 'claude.exe', 'claude.cmd', 'claude.bat', 'claude.ps1' | Where-Object { [IO.File]::Exists([IO.Path]::Combine($dir, $_)) }).Count
    })
    $folder = { param($File) Split-Path -Parent $File }
    $shadowed = (@($shims, (& $folder $native), (& $folder $second)) + $base) -join ';'
    $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $null

    $env:PATH = $shadowed
    $found = Assert-ClaudePath 'claude' $native 'A shim first on PATH'
    Assert-WorkerMcp ($found.source -ceq 'PATH' -and ($found.skippedShims -join '|') -ceq $shim) "The ignored shim is not reported: $($found.skippedShims)"
    $env:PATH = (@("`"$(& $folder $second)`"", $shims, (& $folder $native)) + $base) -join ';'
    $found = Assert-ClaudePath '' $second 'The first of several native candidates'
    Assert-WorkerMcp (-not $found.skippedShims.Count) 'A shim behind the native executable was reported.'

    # A relative entry would follow the current folder of each process.
    [Environment]::CurrentDirectory = $fixture
    $env:PATH = (@((Split-Path -Leaf (& $folder $native)), (& $folder $second)) + $base) -join ';'
    $null = Assert-ClaudePath 'claude' $second 'A relative PATH entry'

    # The current folder can be a repository with a planted program. A chosen
    # name must not find it through a relative entry either.
    $planted = [IO.Directory]::CreateDirectory((Join-Path $fixture 'checkout')).FullName
    foreach ($name in 'claude.exe', 'mycl.exe') { [IO.File]::Copy($second, (Join-Path $planted $name)) }
    [Environment]::CurrentDirectory = $planted
    Push-Location -LiteralPath $planted
    try {
        foreach ($relative in '.', '.\', '..\checkout') {
            $env:PATH = (@($relative, (& $folder $second)) + $base) -join ';'
            $null = Assert-ClaudePath 'claude.exe' $second "The name claude.exe with '$relative' on PATH"
            foreach ($name in 'mycl', 'mycl.exe') { $null = Assert-ClaudePath $name $named "The name $name with '$relative' on PATH" }
            $env:PATH = (@($relative) + $base) -join ';'
            foreach ($name in 'claude.exe', 'mycl', "$($planted.Substring(0, 2))claude.exe") {
                Assert-WorkerMcp ((Get-ClaudeFailure $name) -match 'No other installation was tried') "The name $name with only '$relative' on PATH is not refused."
            }
        }
    } finally {
        Pop-Location
        [Environment]::CurrentDirectory = $savedDirectory
    }

    $env:PATH = $shadowed
    $null = Assert-ClaudePath $explicit $explicit 'An explicit path with spaces'
    $null = Assert-ClaudePath $explicit.Substring(0, $explicit.Length - 4) $explicit 'An explicit path without an extension'
    $null = Assert-ClaudePath 'mycl' $named 'An explicit name behind a batch file'
    $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $explicit
    $null = Assert-ClaudePath 'claude' $explicit 'The environment override'
    $null = Assert-ClaudePath $second $second 'A path passed over the environment override'
    $null = Assert-ClaudePath 'claude.exe' $native 'A name passed over the environment override'
    foreach ($bad in (Join-Path $fixture 'absent claude.exe'), $shim, (Join-Path $shims 'claude'), (Join-Path $shims 'claude.cmd'), 'claude.cmd', 'mycl.cmd') {
        $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $bad
        foreach ($command in $bad, 'claude') {
            $message = Get-ClaudeFailure $command
            Assert-WorkerMcp ($message.Contains($bad) -and $message -match 'No other installation was tried' -and
                $message -match 'full path of claude\.exe') "An unusable explicit path is not explained: $message"
            # cmd.exe would run the text after the quote as a second command.
            $refused = $false
            try { $null = Invoke-FactoryNativeProcess -Claude $command @('-p', "`" & echo injected>`"$shimSentinel`" & `"") } catch { $refused = $_.Exception.Message -ceq $message }
            Assert-WorkerMcp ($refused -and -not [IO.File]::Exists($shimSentinel)) "Factory started '$bad' instead of refusing it."
        }
    }
    $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $null
    Assert-WorkerMcp ((Get-ClaudeFailure 'missing-claude-name') -match "'missing-claude-name'.*No other installation") 'A missing explicit name fell back to discovery.'

    # Other systems have no .exe rule, but a bad choice has the same remedy.
    Assert-WorkerMcp ((Get-FactoryClaudeExecutable $explicit $false).path -ceq $explicit) 'The non-Windows branch changed an explicit path.'
    Assert-WorkerMcp ((Get-ClaudeFailure 'missing-claude-name' $false) -match "'missing-claude-name' \(explicit Claude command\).*No other installation was tried.*full path of claude, or") 'A bad explicit command has no remedy outside Windows.'

    $env:PATH = $base -join ';'
    Assert-WorkerMcp ((Get-ClaudeFailure 'claude' $false) -match 'was not found on PATH.*CLAUDE_FACTORY_CLAUDE_COMMAND') 'An absent Claude has no remedy outside Windows.'
    Assert-WorkerMcp ((Get-ClaudeFailure 'claude') -match 'was not found: PATH has no claude\.exe') 'An absent Claude is not explained.'
    $env:PATH = (@($shims) + $base) -join ';'
    $message = Get-ClaudeFailure 'claude'
    Assert-WorkerMcp ($message.Contains($shim) -and $message -match 'CLAUDE_FACTORY_CLAUDE_COMMAND') "A shim-only PATH has no remedy: $message"

    # The native call keeps its contract after the executable is selected.
    $env:PATH = $shadowed
    $calls = $env:CLAUDE_FACTORY_TEST_EXECUTABLE_LOG = Join-Path $fixture 'executables.tsv'
    $argv = $env:CLAUDE_FACTORY_TEST_ARGV_FILE = Join-Path $fixture 'argv.txt'
    $env:FACTORY_TEST_REMOVED = 'inherited'
    $arguments = @('--print', 'two words', '{"mcpServers":{}}', 'C:\with space\', '')
    $run = Invoke-FactoryNativeProcess -Claude claude $arguments -WorkingDirectory $shims -StandardInputText 'review text' -TimeoutSeconds 30 `
        -Environment @{ FACTORY_TEST_REMOVED = $null; FACTORY_TEST_ADDED = 'set' }
    Assert-WorkerMcp ($run.stdout -ceq "cwd=$shims;removed=;added=set;stdin=review text") "The native call changed its folder, input or environment: $($run.output)"
    Assert-WorkerMcp (([IO.File]::ReadAllLines($argv) -join '|') -ceq ($arguments -join '|')) 'The native call changed its argument boundaries.'
    $env:CLAUDE_FACTORY_TEST_HELP = 'hang'
    $run = Invoke-FactoryNativeProcess -Claude claude @('--help') -TimeoutSeconds 1 -KillProcessTreeOnTimeout -ReturnOnTimeout
    Assert-WorkerMcp $run.timedOut 'The native call ignored its timeout.'
    $env:CLAUDE_FACTORY_TEST_HELP = $null
    $review = Invoke-FactoryReviewerModel ([pscustomobject]@{ allowedProviders = @('claude') }) ([pscustomobject]@{ runtime = 'claude'; model = 'fixture' }) 'diff text' 'claude' ''
    Assert-WorkerMcp ($review -match 'diff text') 'The reviewer did not reach the native client.'
    Assert-WorkerMcp (-not [IO.File]::Exists($shimSentinel)) 'Factory started a script shim.'
    $env:CLAUDE_FACTORY_TEST_ARGV_FILE = $env:FACTORY_TEST_REMOVED = $null

    Write-Output 'Claude executable selection checks passed.'
} finally {
    $env:PATH = $savedPath
    [Environment]::CurrentDirectory = $savedDirectory
    Restore-McpEnvironment
    Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
}
if ($env:PATH -cne $savedPath -or $env:CLAUDE_FACTORY_TEST_EXECUTABLE_LOG) { throw 'The fixture changed the process environment.' }

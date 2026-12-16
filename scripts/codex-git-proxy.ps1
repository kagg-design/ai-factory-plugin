#requires -Version 7.6
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$GitArguments = @()
)

$ErrorActionPreference = "Stop"
$realGit = [string]$env:CLAUDE_FACTORY_REAL_GIT
$worktree = [string]$env:CLAUDE_FACTORY_WORKTREE
if (-not $realGit -or -not (Test-Path -LiteralPath $realGit -PathType Leaf)) {
    [Console]::Error.WriteLine("Factory Git proxy has no verified real Git executable.")
    exit 2
}
if (-not $worktree -or -not (Test-Path -LiteralPath $worktree -PathType Container)) {
    [Console]::Error.WriteLine("Factory Git proxy has no verified worker worktree.")
    exit 2
}

$verb = ""
$verbIndex = -1
for ($index = 0; $index -lt $GitArguments.Count; $index++) {
    $value = [string]$GitArguments[$index]
    if ($value -eq "-C" -or $value -eq "--git-dir" -or $value -eq "--work-tree") {
        $index++
        continue
    }
    if ($value.StartsWith("-c")) {
        if ($value -eq "-c") { $index++ }
        continue
    }
    if ($value.StartsWith("-")) { continue }
    $verb = $value.ToLowerInvariant()
    $verbIndex = $index
    break
}

$blocked = $verb -in @("push", "merge", "rebase")
if ($verb -eq "worktree" -and $verbIndex + 1 -lt $GitArguments.Count) {
    $blocked = ([string]$GitArguments[$verbIndex + 1]).ToLowerInvariant() -in @("remove", "prune")
}
if ($verb -eq "branch") {
    $blocked = @($GitArguments | Where-Object { [string]$_ -in @("-d", "-D", "--delete") }).Count -gt 0
}
if ($verb -in @("switch", "checkout")) {
    $blocked = @($GitArguments | Where-Object { [string]$_ -match '^(?i:develop|development|master|main)$' }).Count -gt 0
}
if ($blocked) {
    [Console]::Error.WriteLine("Factory Git proxy blocked '$verb'; publication and shared-branch operations belong to the factory pipeline.")
    exit 2
}

if ($verb -in @('reset', 'cherry-pick')) {
    try {
        . (Join-Path $PSScriptRoot 'factory-common.ps1')
        if ($verbIndex -ne 0 -or -not (Test-FactorySamePath (Get-Location).Path $worktree)) {
            throw "Run the worker git $verb command directly from its worktree."
        }
        $context = (& (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $worktree) | ConvertFrom-FactoryProjectContextOutput
        $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
        try {
            $state = Read-FactoryJson $context.statePath
            $task = Get-FactoryTask -State $state -TaskId $env:CLAUDE_FACTORY_TASK_ID
            $branch = (& $realGit -C $worktree branch --show-current | Out-String).Trim()
            if ($branch -cnotlike 'factory-worker/*' -or $branch -cne [string]$task.branch -or -not (Test-FactorySamePath $task.worktree $worktree)) {
                throw 'Cannot verify the worker branch and worktree.'
            }
            $config = Read-FactoryJson $context.configPath
            if ($verb -eq 'reset') {
                Assert-FactoryWorkerReset -Task $task -Config $config -Arguments @($GitArguments | Select-Object -Skip 1) -Git $realGit
            } else {
                $conflict = Get-FactoryWorkerSyncConflict $task $config
                if ($null -eq $conflict -or $GitArguments.Count -ne 2 -or
                    ($GitArguments[1] -cnotmatch '^[a-f0-9]{40}$' -and $GitArguments[1] -cnotin @('--continue', '--skip', '--abort'))) {
                    throw 'Cherry-pick during sync conflict recovery requires a full commit SHA or --continue, --skip, or --abort.'
                }
                $base = Invoke-FactoryNativeProcess $realGit @('-C', $worktree, 'merge-base', "refs/remotes/$($conflict.baseRef)", 'HEAD') -TimeoutSeconds 10
                if ($base.exitCode -ne 0 -or $base.stdout -cne [string]$conflict.baseCommit) {
                    throw 'Cherry-pick requires the worker branch to be on the recorded sync conflict base.'
                }
            }
            & $realGit @GitArguments
            exit $LASTEXITCODE
        } finally { Exit-FactoryMutex -Mutex $mutex }
    } catch {
        [Console]::Error.WriteLine("Factory Git proxy blocked '$verb': $($_.Exception.Message)")
        exit 2
    }
}

& $realGit @GitArguments
exit $LASTEXITCODE

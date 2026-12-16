#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
function Assert-AbsorbedChange { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-rework-absorbed-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixtureRoot 'repository'
$worktree = Join-Path $fixtureRoot 'worker'
try {
    & git init -b develop $repository | Out-Null
    Assert-AbsorbedChange ($LASTEXITCODE -eq 0) 'Could not initialize the disposable repository.'
    & git -C $repository config user.name 'Factory Fixture'
    & git -C $repository config user.email 'fixture@example.invalid'
    & git -C $repository config commit.gpgsign false
    & git -C $repository config core.autocrlf false
    foreach ($path in @('absorbed.txt', 'conflict.txt', 'lost.txt')) {
        Set-Content -LiteralPath (Join-Path $repository $path) -Value 'original'
    }
    & git -C $repository add absorbed.txt conflict.txt lost.txt
    & git -C $repository commit -m 'initial base' | Out-Null
    $oldBase = (& git -C $repository rev-parse HEAD).Trim()

    & git -C $repository worktree add -b factory-worker/absorbed $worktree develop | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'absorbed.txt') -Value 'task content'
    Set-Content -LiteralPath (Join-Path $worktree 'conflict.txt') -Value 'task side'
    & git -C $worktree commit -am 'task changes absorbed and conflicting files' | Out-Null
    $retained = (& git -C $worktree rev-parse HEAD).Trim()
    Set-Content -LiteralPath (Join-Path $worktree 'lost.txt') -Value 'lost task content'
    & git -C $worktree commit -am 'task changes another file' | Out-Null
    $retainedWithLostFile = (& git -C $worktree rev-parse HEAD).Trim()

    Set-Content -LiteralPath (Join-Path $repository 'absorbed.txt') -Value 'task content'
    Set-Content -LiteralPath (Join-Path $repository 'conflict.txt') -Value 'development side'
    & git -C $repository commit -am 'develop absorbs one edit and conflicts on another' | Out-Null
    $newBase = (& git -C $repository rev-parse HEAD).Trim()
    Assert-AbsorbedChange (Test-FactoryReworkBaseConflict -Worktree $worktree -RetainedCommit $retained -BaseCommit $newBase) 'The fixture must exercise conflict recovery.'

    & git -C $worktree reset --hard $newBase | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'conflict.txt') -Value 'resolved task side'
    & git -C $worktree commit -am 'resolve conflict on new base' | Out-Null
    $head = (& git -C $worktree rev-parse HEAD).Trim()
    $series = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $head -BaseRef $newBase
    $derived = @(Get-FactoryChangedFiles -Worktree $worktree -Commit $head -BaseCommit $newBase)
    Assert-AbsorbedChange ($derived.Count -eq 1 -and $derived[0] -ceq 'conflict.txt') 'The replacement must omit the absorbed path from its diff.'

    $task = [pscustomobject]@{
        worktree = $worktree; commit = $retained; reworkRequestedAt = Get-FactoryUtcTimestamp
        workerResult = [pscustomobject]@{
            status = 'completed'; commit = $retained; baseCommit = $oldBase
            changedFiles = @('absorbed.txt', 'conflict.txt')
        }
    }
    Assert-FactoryReworkConflictFiles -Task $task -Series $series -DerivedFiles $derived

    $task.commit = $retainedWithLostFile
    $task.workerResult.commit = $retainedWithLostFile
    $task.workerResult.changedFiles = @('absorbed.txt', 'conflict.txt', 'lost.txt')
    $failure = try {
        Assert-FactoryReworkConflictFiles -Task $task -Series $series -DerivedFiles $derived
        ''
    } catch { $_.Exception.Message }
    Assert-AbsorbedChange ($failure -match 'Conflict recovery dropped a task-changed file') "A truly lost task edit was accepted: $failure"

    Write-Output 'Conflict recovery accepts absorbed content and rejects a lost edit.'
} finally {
    $resolvedRoot = [IO.Path]::GetFullPath($fixtureRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
    if ($resolvedRoot.StartsWith($tempRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolvedRoot) -like 'factory-rework-absorbed-*') {
        Remove-Item -LiteralPath $resolvedRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

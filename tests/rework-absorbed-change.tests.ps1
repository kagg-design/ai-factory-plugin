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
    & git -C $repository config core.quotePath true
    foreach ($path in @('absorbed.txt', 'conflict.txt', 'lost.txt')) {
        Set-Content -LiteralPath (Join-Path $repository $path) -Value 'original'
    }
    Set-Content -LiteralPath (Join-Path $repository 'parallel.txt') -Value @('top', 'middle', 'bottom')
    & git -C $repository add absorbed.txt conflict.txt lost.txt parallel.txt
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
    $runner = 'rūnner [1].txt'
    Set-Content -LiteralPath (Join-Path $worktree $runner) -Value 'task runner'
    & git -C $worktree add --all
    & git -C $worktree commit -m 'task adds a runner' | Out-Null
    $withRunner = (& git -C $worktree rev-parse HEAD).Trim()
    $runnerPath = & git -C $worktree diff --name-only $retainedWithLostFile $withRunner
    Assert-AbsorbedChange ($runnerPath.StartsWith('"')) 'The fixture needs a Git-quoted path.'
    Set-Content -LiteralPath (Join-Path $worktree 'conflict.txt') -Value 'development side'
    & git -C $worktree commit -am 'task eventually agrees with development on the first file' | Out-Null
    $withConvergedEdit = (& git -C $worktree rev-parse HEAD).Trim()
    Set-Content -LiteralPath (Join-Path $worktree 'parallel.txt') -Value @('top', 'middle', 'task')
    & git -C $worktree commit -am 'task edits the last line' | Out-Null
    $withParallelEdit = (& git -C $worktree rev-parse HEAD).Trim()

    Set-Content -LiteralPath (Join-Path $repository 'absorbed.txt') -Value 'task content'
    Set-Content -LiteralPath (Join-Path $repository 'conflict.txt') -Value 'development side'
    Set-Content -LiteralPath (Join-Path $repository $runner) -Value 'development runner'
    Set-Content -LiteralPath (Join-Path $repository 'parallel.txt') -Value @('development', 'middle', 'bottom')
    & git -C $repository add --all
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

    # Keep development's rewrite of conflict.txt and replay the other task edit.
    # absorbed.txt already matches the old task and needs no conflict exception.
    & git -C $worktree reset --hard $newBase | Out-Null
    & git -C $worktree cherry-pick $retainedWithLostFile | Out-Null
    Assert-AbsorbedChange ($LASTEXITCODE -eq 0) 'Could not replay the independent edit.'
    $replacement = (& git -C $worktree rev-parse HEAD).Trim()
    $replay = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $replacement -BaseRef $newBase
    $files = @(Get-FactoryChangedFiles -Worktree $worktree -Commit $replacement -BaseCommit $newBase)
    Assert-AbsorbedChange ($files.Count -eq 1 -and $files[0] -ceq 'lost.txt') 'Only the independent edit should remain.'
    $marker = [pscustomobject]@{
        baseRef = 'origin/develop'; baseCommit = $newBase; retainedCommit = $retainedWithLostFile
        conflicts = @('conflict.txt'); failedAt = Get-FactoryUtcTimestamp
    }
    Set-FactoryProperty $task 'syncConflict' $marker
    $resolved = @(Assert-FactoryReworkConflictFiles -Task $task -Series $replay -DerivedFiles $files)
    Assert-AbsorbedChange ($resolved.Count -eq 1 -and $resolved[0] -ceq 'conflict.txt') 'Only the recorded base-side resolution should be audited.'

    Set-Content -LiteralPath (Join-Path $worktree 'lost.txt') -Value 'original'
    Set-Content -LiteralPath (Join-Path $worktree 'other.txt') -Value 'other work'
    & git -C $worktree add lost.txt other.txt
    & git -C $worktree commit -m 'omit the independent task edit too' | Out-Null
    $drop = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit (& git -C $worktree rev-parse HEAD) -BaseRef $newBase
    $dropFiles = @(Get-FactoryChangedFiles -Worktree $worktree -Commit $drop.head -BaseCommit $newBase)
    Assert-AbsorbedChange (($dropFiles -join ',') -ceq 'other.txt') 'The negative fixture must omit both task edits.'
    foreach ($case in @(
        @{ reason = 'also dropped a nonconflict'; paths = @('conflict.txt'); base = $newBase; series = $drop; files = $dropFiles },
        @{ reason = 'wrong path case'; paths = @('Conflict.txt'); base = $newBase; series = $replay; files = $files },
        @{ reason = 'stale marker'; paths = @('conflict.txt'); base = $oldBase; series = $replay; files = $files },
        @{ reason = 'unchanged on development'; paths = @('lost.txt'); base = $newBase; series = $series; files = $derived },
        @{ reason = 'nonzero net change'; paths = @('conflict.txt','lost.txt'); base = $newBase; series = $series; files = @('lost.txt') }
    )) {
        $marker.conflicts = $case.paths
        $marker.baseCommit = $case.base
        $failure = try {
            $null = Assert-FactoryReworkConflictFiles -Task $task -Series $case.series -DerivedFiles $case.files
            ''
        } catch { $_.Exception.Message }
        Assert-AbsorbedChange ($failure -match 'Conflict recovery dropped a task-changed file') "Invalid resolution accepted ($($case.reason)): $failure"
    }
    # Git quotes the second conflict in both the marker and the file lists.
    $task.commit = $task.workerResult.commit = $marker.retainedCommit = $withRunner
    $task.workerResult.changedFiles += $runnerPath
    $marker.conflicts = @('conflict.txt', $runnerPath)
    $resolved = @(Assert-FactoryReworkConflictFiles -Task $task -Series $replay -DerivedFiles $files)
    Assert-AbsorbedChange ($resolved.Count -eq 2 -and $resolved -ccontains 'conflict.txt' -and
        $resolved -ccontains $runnerPath) 'Both base-side resolutions must reach review, including the quoted filename.'

    # Prepare stops on the first commit, before the runner is added.
    $marker.conflicts = @('conflict.txt')
    $resolved = @(Assert-FactoryReworkConflictFiles -Task $task -Series $replay -DerivedFiles $files)
    Assert-AbsorbedChange ($resolved.Count -eq 2 -and $resolved -ccontains 'conflict.txt' -and
        $resolved -ccontains $runnerPath) 'Review lost the conflict from a later commit.'

    # The first stop is still valid when its file ultimately matches development.
    $task.commit = $task.workerResult.commit = $marker.retainedCommit = $withConvergedEdit
    $resolved = @(Assert-FactoryReworkConflictFiles -Task $task -Series $replay -DerivedFiles $files)
    Assert-AbsorbedChange ($resolved.Count -eq 1 -and $resolved[0] -ceq $runnerPath) 'Only the later conflict needed a base-side resolution.'

    # Both sides also edited parallel.txt, but their edits merge cleanly.
    $task.commit = $task.workerResult.commit = $marker.retainedCommit = $withParallelEdit
    $task.workerResult.changedFiles += 'parallel.txt'
    $failure = try {
        $null = Assert-FactoryReworkConflictFiles -Task $task -Series $replay -DerivedFiles $files
        ''
    } catch { $_.Exception.Message }
    Assert-AbsorbedChange ($failure -match 'Conflict recovery dropped a task-changed file') "A cleanly mergeable edit was lost: $failure"
    Write-Output 'Conflict recovery distinguishes absorbed changes, recorded base-side resolutions and lost edits.'
} finally {
    $resolvedRoot = [IO.Path]::GetFullPath($fixtureRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
    if ($resolvedRoot.StartsWith($tempRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolvedRoot) -like 'factory-rework-absorbed-*') {
        Remove-Item -LiteralPath $resolvedRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

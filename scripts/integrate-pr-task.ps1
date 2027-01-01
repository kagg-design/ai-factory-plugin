#requires -Version 7.6
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [Parameter(Mandatory = $true)][string]$TaskId,
    [string]$ClaudeCommand = '',
    [ValidateSet('merge', 'observe')][string]$PrAction = 'merge'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')
# Publication is the factory's native pipeline, whoever started it.
Set-FactoryEventActor -Actor factory
. (Join-Path $PSScriptRoot 'quality-gates.ps1')
. (Join-Path $PSScriptRoot 'test-evidence.ps1')

function Invoke-PrGit {
    param([string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess git (@('-C', [string]$context.repositoryRoot) + $Arguments) -TimeoutSeconds 60
    if ($run.exitCode -ne 0) { throw "Git failed: $($run.output)" }
    return ([string]$run.stdout).Trim()
}

function Get-PrRemoteBranchSha {
    param([string]$Remote, [string]$Branch)
    $line = Invoke-PrGit @('ls-remote', '--heads', $Remote, "refs/heads/$Branch")
    if ($line -notmatch '^([a-f0-9]{40})\s+refs/heads/') { throw "Could not read exact remote branch '$Remote/$Branch'." }
    return [string]$Matches[1]
}

function Invoke-PrApi {
    param([ValidateSet('GET', 'POST', 'PUT')][string]$Method, [string]$Endpoint, [string[]]$Fields = @())
    $arguments = @('api', '--hostname', 'github.com', '--method', $Method, $Endpoint)
    foreach ($field in $Fields) { $arguments += @('-f', $field) }
    $run = Invoke-FactoryNativeProcess gh $arguments -WorkingDirectory ([string]$context.repositoryRoot) -TimeoutSeconds 60
    if ($run.exitCode -ne 0) { throw "GitHub $Method $Endpoint failed: $($run.output)" }
    if (-not [string]$run.stdout) { throw "GitHub $Method $Endpoint returned no JSON." }
    return [string]$run.stdout | ConvertFrom-Json -DateKind String
}

function Get-PrPull {
    param([string]$Slug, [int]$Number)
    return Invoke-PrApi GET "repos/$Slug/pulls/$Number"
}

function Assert-PrPull {
    param($Pull, [string]$Slug, [string]$Head, [string]$Base, [string]$Branch)
    if ([string]$Pull.head.sha -cne $Head -or [string]$Pull.head.ref -cne $Branch -or
        [string]$Pull.head.repo.full_name -cne $Slug -or [string]$Pull.base.ref -cne $Base -or
        [string]$Pull.base.repo.full_name -cne $Slug) {
        throw "PR #$($Pull.number) no longer matches the recorded branch, target and exact head SHA."
    }
}

function Get-PrVerifiedTestMerge {
    param($Pull, [string]$Slug, [string]$Head)
    # GitHub can still report the test merge of an earlier head after a push.
    $merge = [string]$Pull.merge_commit_sha
    if ($merge -cnotmatch '^[a-f0-9]{40}$') { return '' }
    try { $candidate = Invoke-PrApi GET "repos/$Slug/commits/$merge" } catch { return '' }
    $parents = @($candidate.parents | ForEach-Object { [string]$_.sha })
    if ([string]$candidate.sha -ceq $merge -and $parents.Count -eq 2 -and $parents[1] -ceq $Head) { return $merge }
    return ''
}

function Save-PrArtifactArchive {
    param([string]$Slug, [long]$Id, [string]$Path)
    # The archive is binary, so its bytes go to the file without decoding.
    $start = [Diagnostics.ProcessStartInfo]::new([string](Get-Command gh -ErrorAction Stop).Source)
    foreach ($argument in @('api', '--hostname', 'github.com', '--method', 'GET', "repos/$Slug/actions/artifacts/$Id/zip")) { $start.ArgumentList.Add($argument) }
    $start.WorkingDirectory = [string]$context.repositoryRoot
    $start.UseShellExecute = $false; $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true; $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    $process = $null
    $file = [IO.File]::Create($Path)
    try {
        $process = [Diagnostics.Process]::Start($start)
        $process.StandardInput.Close()
        $null = $process.StandardError.ReadToEndAsync()
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $buffer = [byte[]]::new(65536)
        while ($true) {
            $read = $process.StandardOutput.BaseStream.ReadAsync($buffer, 0, $buffer.Length)
            if (-not $read.Wait([Math]::Max(1, 60000 - [int]$clock.ElapsedMilliseconds))) { throw 'The download timed out.' }
            if ($read.Result -eq 0) { break }
            $file.Write($buffer, 0, $read.Result)
            if ($file.Length -gt 10MB) { throw 'The archive exceeds 10 MB.' }
        }
        if (-not $process.WaitForExit(5000) -or $process.ExitCode -ne 0) { throw 'The download failed.' }
    } finally {
        $file.Dispose()
        if ($process) {
            if (-not $process.HasExited) { try { $process.Kill($true) } catch { } }
            $process.Dispose()
        }
    }
}

function Expand-PrTestReports {
    param([string]$Archive, [string]$Directory)
    # Entry names never become paths, and declared sizes are not trusted.
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        $entries = @($zip.Entries | Where-Object { $_.FullName -match '\.xml$' })
        if ($entries.Count -gt 50) { throw 'The archive holds more than 50 XML files.' }
        $buffer = [byte[]]::new(65536)
        $total = 0L
        for ($i = 0; $i -lt $entries.Count; $i++) {
            $source = $entries[$i].Open()
            $target = [IO.File]::Create((Join-Path $Directory "$i.xml"))
            try {
                while (($read = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $target.Write($buffer, 0, $read)
                    $total += $read
                    if ($target.Length -gt 20MB -or $total -gt 50MB) { throw 'The unpacked XML exceeds 20 MB per file or 50 MB in total.' }
                }
            } finally { $target.Dispose(); $source.Dispose() }
        }
    } finally { $zip.Dispose() }
}

function Get-PrTestResults {
    param([string]$Slug, [string]$Head, [string[]]$Tests, [string[]]$Artifacts)
    # Only artifact names from private config are read. Their content is data.
    $runSet = Invoke-PrApi GET "repos/$Slug/actions/runs?head_sha=$Head&per_page=100"
    if ([int]$runSet.total_count -gt 100) { throw 'More than 100 workflow runs exist for this commit.' }
    $latest = @($runSet.workflow_runs | Where-Object { [string]$_.head_sha -ceq $Head -and [string]$_.event -in @('pull_request', 'push') } |
        Group-Object { "$($_.workflow_id) $($_.event)" } | ForEach-Object { $_.Group | Sort-Object { [long]$_.id } -Descending | Select-Object -First 1 })
    $results = @(); $warnings = @(); $found = @()
    foreach ($run in $latest) {
        foreach ($name in $Artifacts) {
            $directory = ''
            # One bad artifact must not discard results that were already read.
            try {
                $set = Invoke-PrApi GET "repos/$Slug/actions/runs/$($run.id)/artifacts?name=$([uri]::EscapeDataString($name))&per_page=100"
                # A job uploads its report before the whole run completes. An upload
                # from before the latest attempt is stale. Two uploads are ambiguous.
                $uploads = @($set.artifacts | Where-Object { [string]$_.name -ceq $name -and -not $_.expired })
                if ($uploads.Count -ne 1 -or [string]$uploads[0].workflow_run.head_sha -cne $Head -or
                    (ConvertTo-FactoryUtcDateTime $uploads[0].created_at) -lt (ConvertTo-FactoryUtcDateTime $run.run_started_at)) { continue }
                $found += $name
                if ([long]$uploads[0].size_in_bytes -gt 10MB) { throw 'The archive exceeds 10 MB.' }
                $directory = [IO.Directory]::CreateTempSubdirectory('factory-ci-results-').FullName
                $archive = Join-Path $directory 'artifact.zip'
                Save-PrArtifactArchive $Slug ([long]$uploads[0].id) $archive
                Expand-PrTestReports $archive $directory
                $results += @(Read-FactoryTestResults $directory ([string]$context.repositoryRoot) $Head $Tests 'ci' $Slug.Split('/')[1])
            } catch { $warnings += "Could not read test result artifact '$name' of run $($run.id): $($_.Exception.Message)" }
            finally {
                # A scanner can still hold the archive. That must not lose results.
                if ($directory) {
                    try { Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction Stop }
                    catch { $warnings += "Could not remove the temporary folder '$directory': $($_.Exception.Message)" }
                }
            }
        }
    }
    $missing = @($Artifacts | Where-Object { $found -cnotcontains $_ })
    return [pscustomobject]@{
        results = $results; warnings = $warnings
        pendingRuns = @(if ($missing.Count) { $latest | Where-Object { [string]$_.status -ne 'completed' } | ForEach-Object { [long]$_.id } })
    }
}

function Get-PrCheckDecision {
    param([string]$Slug, [string]$Head, [string]$MergeHead, [string[]]$Required, [int]$Number, [switch]$Handoff)
    if ($Required.Count -eq 0) {
        $run = Invoke-FactoryNativeProcess gh @('pr', 'checks', [string]$Number, '--repo', $Slug,
            '--json', 'name,bucket,state,workflow,event,link') -WorkingDirectory ([string]$context.repositoryRoot) -TimeoutSeconds 60
        if ($run.exitCode -notin @(0, 1, 8)) { throw "Could not read PR #$Number checks: $($run.output)" }
        if (-not ([string]$run.stdout).Trim()) {
            if ([string]$run.output -match 'no checks reported') {
                return [pscustomobject]@{failed=@();pending=@('No PR checks reported yet')}
            }
            throw "Could not read PR #$Number checks: $($run.output)"
        }
        try { $checks = @([string]$run.stdout | ConvertFrom-Json -DateKind String) }
        catch { throw "GitHub returned invalid checks for PR #$Number." }
        if ($checks.Count -eq 0) { return [pscustomobject]@{failed=@();pending=@('No PR checks reported yet')} }
        $failed = @($checks | Where-Object { [string]$_.bucket -in @('fail', 'cancel') } |
            ForEach-Object { "$($_.name)=$($_.state) $($_.link)" })
        $pending = @($checks | Where-Object { [string]$_.bucket -eq 'pending' } |
            ForEach-Object { [string]$_.name })
        $unknown = @($checks | Where-Object { [string]$_.bucket -notin @('pass', 'skipping', 'fail', 'cancel', 'pending') })
        if ($unknown.Count -gt 0) { throw "GitHub returned an unknown check state for PR #$Number." }
        if ($pending.Count -eq 0 -and $failed.Count -eq 0) {
            $prChecks = @($checks | Where-Object { [string]$_.event -eq 'pull_request' })
            # A team handoff can use push workflows or an external CI service.
            # Keep the existing merge policy strict for managed publication.
            if ($Handoff -and $prChecks.Count -eq 0) {
                if (-not @($checks | Where-Object bucket -eq 'pass').Count) { $pending += 'Waiting for a successful PR check' }
            } elseif ($prChecks.Count -eq 0) { $pending += 'Waiting for pull_request CI checks' }
            elseif (-not @($prChecks | Where-Object { [string]$_.bucket -eq 'pass' }).Count) {
                $failed += 'No successful pull_request CI check was reported.'
            }
        }
        $decision = [pscustomobject]@{failed=@($failed);pending=@($pending)}
        if ($Handoff) {
            Set-FactoryProperty $decision 'passed' @($checks | Where-Object bucket -eq 'pass' | ForEach-Object { [string]$_.name })
            $labels = @{pass='passed';skipping='skipped';fail='failed';cancel='cancelled';pending='pending'}
            Set-FactoryProperty $decision 'jobs' @($checks | ForEach-Object {
                [pscustomobject]@{name=[string]$_.name;status=$labels[[string]$_.bucket];link=[string]$_.link}
            })
        }
        return $decision
    }
    $observed = New-Object Collections.Generic.List[object]
    $checkShas = @($MergeHead, $Head | Where-Object { $_ -match '^[a-f0-9]{40}$' } | Select-Object -Unique)
    foreach ($sha in $checkShas) {
        $checkSet = Invoke-PrApi GET "repos/$Slug/commits/$sha/check-runs?per_page=100"
        if ([int]$checkSet.total_count -gt 100) { throw "More than 100 check runs exist for '$sha'." }
        $statuses = Invoke-PrApi GET "repos/$Slug/commits/$sha/statuses?per_page=100"
        $statusRows = @($statuses)
        if ($statusRows.Count -ge 100) { throw "At least 100 commit statuses exist for '$sha'." }
        $observed.Add([pscustomobject]@{sha=$sha;runs=@($checkSet.check_runs);statuses=$statusRows})
    }
    $pending = New-Object Collections.Generic.List[string]
    $failed = New-Object Collections.Generic.List[string]
    $missing = New-Object Collections.Generic.List[string]
    $jobs = New-Object Collections.Generic.List[object]
    foreach ($name in $Required) {
        $matchingRuns = @()
        $matchingStatuses = @()
        foreach ($snapshot in $observed) {
            $matchingRuns = @($snapshot.runs | Where-Object { [string]$_.name -ceq $name } | Sort-Object started_at, id -Descending)
            $matchingStatuses = @($snapshot.statuses | Where-Object { [string]$_.context -ceq $name } | Sort-Object created_at, id -Descending)
            if ($matchingRuns.Count -gt 0 -or $matchingStatuses.Count -gt 0) { break }
        }
        if ($matchingRuns.Count -gt 0 -and $matchingStatuses.Count -gt 0) {
            throw "Required check '$name' is ambiguous between a check run and a commit status."
        }
        if ($matchingRuns.Count -gt 0) {
            $check = $matchingRuns[0]
            $jobStatus = if ([string]$check.status -ne 'completed') { 'pending' } elseif ([string]$check.conclusion -eq 'success') { 'passed' } else { [string]$check.conclusion }
            $jobs.Add([pscustomobject]@{name=$name;status=$jobStatus;link=[string](Get-FactoryNestedValue $check 'html_url')})
            if ([string]$check.status -ne 'completed') { $pending.Add($name); continue }
            if ([string]$check.conclusion -ne 'success') { $failed.Add("$name=$($check.conclusion)") }
        } elseif ($matchingStatuses.Count -gt 0) {
            $check = $matchingStatuses[0]
            $jobStatus = if ([string]$check.state -eq 'success') { 'passed' } else { [string]$check.state }
            $jobs.Add([pscustomobject]@{name=$name;status=$jobStatus;link=[string](Get-FactoryNestedValue $check 'target_url')})
            if ([string]$check.state -eq 'pending') { $pending.Add($name); continue }
            if ([string]$check.state -ne 'success') { $failed.Add("$name=$($check.state) $($check.target_url)".Trim()) }
        } else {
            $pending.Add($name); $missing.Add($name)
            $jobs.Add([pscustomobject]@{name=$name;status='not reported';link=''})
        }
    }
    $decision = [pscustomobject]@{ failed = @($failed); pending = @($pending); missing = @($missing) }
    if ($Handoff) { Set-FactoryProperty $decision 'jobs' $jobs.ToArray() }
    return $decision
}

function Get-PrMasterSnapshot {
    param([string]$Slug, [string]$Sha)
    $statusSet = Invoke-PrApi GET "repos/$Slug/commits/$Sha/status?per_page=100"
    $workflowSet = Invoke-PrApi GET "repos/$Slug/actions/runs?head_sha=$Sha&event=push&branch=master&per_page=100"
    if ([int]$statusSet.total_count -gt 100 -or [int]$workflowSet.total_count -gt 100) {
        throw "More than 100 GitHub workflows or statuses exist for master commit '$Sha'."
    }
    $runs = @($workflowSet.workflow_runs | Where-Object {
        [string]$_.head_sha -ceq $Sha -and [string]$_.head_branch -ceq 'master' -and [string]$_.event -ceq 'push'
    })
    return [pscustomobject]@{ statuses=@($statusSet.statuses); workflows=$runs }
}

function New-PrMasterVerification {
    param([string]$Slug, [string]$Base)
    $baseline = Get-PrMasterSnapshot $Slug $Base
    return [pscustomobject]@{
        startedAt=Get-FactoryUtcTimestamp
        expectedStatuses=@($baseline.statuses | ForEach-Object { [string]$_.context } | Where-Object { $_ } | Sort-Object -Unique)
        expectedWorkflows=@($baseline.workflows | ForEach-Object { [int]$_.workflow_id } | Where-Object { $_ -gt 0 } | Sort-Object -Unique)
    }
}

function Get-PrPushPaths {
    param([string]$WorkflowText)
    # Only a simple block-style positive paths filter is sufficient proof that
    # GitHub will omit a push run. Unknown YAML and glob syntax remain gated.
    $lines = $WorkflowText -split "`r?`n"
    $onLines = @(for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^(?:on|''on''|"on"):\s*(?:#.*)?$') { $i }
    })
    if ($onLines.Count -ne 1) { return @() }
    $pushLine = -1
    $pushIndent = 0
    $eventIndent = 0
    for ($i = $onLines[0] + 1; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^\s*(?:#.*)?$') { continue }
        if ($line -match '^\S') { break }
        if ($line -notmatch '^( +)') { return @() }
        $indent = $Matches[1].Length
        if ($eventIndent -eq 0) { $eventIndent = $indent }
        if ($line -match '^( +)push:\s*(?:#.*)?$') {
            if ($indent -ne $eventIndent) { return @() }
            if ($pushLine -ge 0) { return @() }
            $pushLine = $i
            $pushIndent = $indent
        }
    }
    if ($pushLine -lt 0) { return @() }
    $pathsLine = -1
    $pathsIndent = 0
    $filterIndent = 0
    for ($i = $pushLine + 1; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^\s*(?:#.*)?$') { continue }
        if ($line -notmatch '^( +)') { break }
        $indent = $Matches[1].Length
        if ($indent -le $pushIndent) { break }
        if ($filterIndent -eq 0) { $filterIndent = $indent }
        if ($line -match '^ +paths-ignore:') { return @() }
        if ($line -match '^( +)paths:\s*(?:#.*)?$') {
            if ($indent -ne $filterIndent) { return @() }
            if ($pathsLine -ge 0) { return @() }
            $pathsLine = $i
            $pathsIndent = $indent
        }
    }
    if ($pathsLine -lt 0) { return @() }
    $patterns = New-Object Collections.Generic.List[string]
    for ($i = $pathsLine + 1; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^\s*(?:#.*)?$') { continue }
        if ($line -notmatch '^( +)' -or $Matches[1].Length -le $pathsIndent) { break }
        if ($line -notmatch '^ +-\s+(.+?)\s*$') { return @() }
        $pattern = [string]$Matches[1]
        if (($pattern.StartsWith("'") -and $pattern.EndsWith("'")) -or
            ($pattern.StartsWith('"') -and $pattern.EndsWith('"'))) {
            $pattern = $pattern.Substring(1, $pattern.Length - 2)
        }
        if (-not $pattern -or $pattern.StartsWith('!') -or $pattern.EndsWith('/') -or
            $pattern -cnotmatch '^[a-zA-Z0-9_./*? -]+$' -or $pattern.Contains(' ')) { return @() }
        $patterns.Add($pattern)
    }
    return @($patterns.ToArray())
}

function Test-PrPathPattern {
    param([string]$Path, [string]$Pattern)
    $expression = New-Object Text.StringBuilder
    $null = $expression.Append('^')
    for ($i = 0; $i -lt $Pattern.Length; $i++) {
        if ($Pattern[$i] -eq '*' -and $i + 1 -lt $Pattern.Length -and $Pattern[$i + 1] -eq '*') {
            if ($i + 2 -lt $Pattern.Length -and $Pattern[$i + 2] -eq '/') {
                $null = $expression.Append('(?:.*/)?')
                $i += 2
            } else {
                $null = $expression.Append('.*')
                $i++
            }
        } elseif ($Pattern[$i] -eq '*') {
            $null = $expression.Append('[^/]*')
        } elseif ($Pattern[$i] -eq '?') {
            $null = $expression.Append('[^/]')
        } else {
            $null = $expression.Append([regex]::Escape([string]$Pattern[$i]))
        }
    }
    $null = $expression.Append('$')
    return [regex]::IsMatch($Path, $expression.ToString(), [Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Test-PrMissingWorkflowExcludedByPaths {
    param([string]$Slug, [int]$WorkflowId, [string]$Base, [string]$Sha)
    if ($Base -cnotmatch '^[a-f0-9]{40}$' -or $Sha -cnotmatch '^[a-f0-9]{40}$') { return $false }
    try {
        $workflow = Invoke-PrApi GET "repos/$Slug/actions/workflows/$WorkflowId"
        $path = [string]$workflow.path
        if ([int]$workflow.id -ne $WorkflowId -or $path -cnotmatch '^\.github/workflows/[a-zA-Z0-9_.-]+\.ya?ml$') {
            return $false
        }
        $content = Invoke-PrGit @('show', "${Sha}:$path")
        $patterns = @(Get-PrPushPaths $content)
        if ($patterns.Count -eq 0) { return $false }
        $commitCount = [int](Invoke-PrGit @('rev-list', '--count', "$Base..$Sha"))
        if ($commitCount -gt 1000) { return $false }
        $diff = Invoke-PrGit @('diff', '--name-only', '--no-renames', $Base, $Sha, '--')
        $changed = @($diff -split "`r?`n" | Where-Object { $_ })
        if ($changed.Count -eq 0) { return $false }
        foreach ($file in $changed) {
            if ($file -match '^["\s]' -or $file -match '\\') { return $false }
            foreach ($pattern in $patterns) {
                if (Test-PrPathPattern $file $pattern) { return $false }
            }
        }
        return $true
    } catch {
        return $false
    }
}

function Get-PrMasterDecision {
    param([string]$Slug, [string]$Sha, $Verification, [string]$Base)
    $expectedStatuses = @($Verification.expectedStatuses)
    $expectedWorkflows = @($Verification.expectedWorkflows)
    if ($expectedStatuses.Count -eq 0 -and $expectedWorkflows.Count -eq 0) {
        return [pscustomobject]@{status='failed';reason='Previous master commit has no push workflows or statuses to use as the post-merge gate.'}
    }
    $snapshot = Get-PrMasterSnapshot $Slug $Sha
    $failed = New-Object Collections.Generic.List[string]
    $pending = New-Object Collections.Generic.List[string]
    $successful = 0
    $statusContexts = @($expectedStatuses + @($snapshot.statuses | ForEach-Object { [string]$_.context }) | Where-Object { $_ } | Select-Object -Unique)
    foreach ($contextName in $statusContexts) {
        $status = @($snapshot.statuses | Where-Object { [string]$_.context -ceq $contextName } | Sort-Object updated_at, id -Descending | Select-Object -First 1)
        if ($status.Count -eq 0) { $pending.Add("$contextName (not reported)"); continue }
        switch ([string]$status[0].state) {
            'success' { $successful++ }
            'pending' { $pending.Add($contextName) }
            default { $failed.Add("$contextName=$($status[0].state) $($status[0].target_url)") }
        }
    }
    $workflowIds = @($expectedWorkflows + @($snapshot.workflows | ForEach-Object { [int]$_.workflow_id }) | Where-Object { $_ -gt 0 } | Select-Object -Unique)
    foreach ($workflowId in $workflowIds) {
        $run = @($snapshot.workflows | Where-Object { [int]$_.workflow_id -eq $workflowId } | Sort-Object id -Descending | Select-Object -First 1)
        if ($run.Count -eq 0) {
            if (Test-PrMissingWorkflowExcludedByPaths $Slug $workflowId $Base $Sha) { continue }
            $pending.Add("GitHub Actions workflow $workflowId (not reported)")
            continue
        }
        $name = [string]$run[0].name
        if ([string]$run[0].status -ne 'completed') { $pending.Add($name); continue }
        switch ([string]$run[0].conclusion) {
            'success' { $successful++ }
            'neutral' { }
            'skipped' { }
            default { $failed.Add("$name=$($run[0].conclusion) $($run[0].html_url)") }
        }
    }
    if ($failed.Count -gt 0) { return [pscustomobject]@{status='failed';reason=($failed -join ', ')} }
    $elapsed = [DateTime]::UtcNow - (ConvertTo-FactoryUtcDateTime $Verification.startedAt)
    if ($pending.Count -gt 0) {
        $missing = @($pending | Where-Object { $_ -like '* (not reported)' })
        if ($missing.Count -gt 0 -and $elapsed.TotalMinutes -ge 10) {
            return [pscustomobject]@{status='failed';reason="Master checks did not appear within 10 minutes: $($missing -join ', ')"}
        }
        if ($elapsed.TotalMinutes -ge 60) {
            return [pscustomobject]@{status='failed';reason="Master checks did not finish within 60 minutes: $($pending -join ', ')"}
        }
        return [pscustomobject]@{status='waiting';reason=($pending -join ', ')}
    }
    if ($successful -eq 0) { return [pscustomobject]@{status='failed';reason='No master check completed successfully.'} }
    return [pscustomobject]@{status='ready';reason=''}
}

function Set-PrTaskState {
    param([string]$Status, [string]$ExpectedStatus, $Integration = $null, $Production = $null, $Pr = $null, [string]$ErrorText = '', [switch]$ClearApproval)
    $mutex = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey)
    try {
        $stateNow = Read-FactoryJson -Path ([string]$context.statePath)
        $taskNow = Get-FactoryTask -State $stateNow -TaskId $TaskId
        if ([string]$taskNow.commit -cne $commit -or (Get-FactoryPublicationMode -Config $null -Task $taskNow) -ne 'pr') {
            throw "Task '$TaskId' identity changed during PR publication."
        }
        if ($ExpectedStatus -and [string]$taskNow.status -cne $ExpectedStatus) {
            throw "Task '$TaskId' moved to '$($taskNow.status)' during PR publication."
        }
        if ($Status) { Set-FactoryProperty $taskNow 'status' $Status }
        if ($null -ne $Integration) { Set-FactoryProperty $taskNow 'integration' $Integration }
        if ($null -ne $Production) { Set-FactoryProperty $taskNow 'production' $Production }
        if ($null -ne $Pr) { Set-FactoryProperty $taskNow 'pr' $Pr }
        if ($ClearApproval) { Set-FactoryProperty $taskNow 'approval' $null }
        Set-FactoryProperty $taskNow 'error' $(if ($ErrorText) { $ErrorText } else { $null })
        Set-FactoryProperty $taskNow 'updatedAt' (Get-FactoryUtcTimestamp)
        Set-FactoryProperty $stateNow 'updatedAt' (Get-FactoryUtcTimestamp)
        Write-FactoryJsonAtomic -Path ([string]$context.statePath) -Value $stateNow
    } finally { Exit-FactoryMutex -Mutex $mutex }
}

function Confirm-PrMerge {
    param($Pull, [string]$Slug, [int]$Number, [string]$Head, [string]$Base, [string]$Branch, [string]$Remote)
    Assert-PrPull $Pull $Slug $Head $Base $Branch
    if (-not [bool]$Pull.merged) {
        if ([string]$Pull.state -ne 'open') { throw "PR #$Number was closed without merging." }
        $null = Invoke-PrApi PUT "repos/$Slug/pulls/$Number/merge" @("sha=$Head", 'merge_method=merge')
        $Pull = Get-PrPull $Slug $Number
        Assert-PrPull $Pull $Slug $Head $Base $Branch
    }
    $mergeCommit = [string]$Pull.merge_commit_sha
    if (-not [bool]$Pull.merged -or $mergeCommit -cnotmatch '^[a-f0-9]{40}$') {
        throw "PR #$Number merge was not confirmed by GitHub."
    }
    $null = Invoke-PrGit @('fetch', $Remote, $Base)
    foreach ($ancestor in @($Head, $mergeCommit)) {
        $result = Invoke-FactoryNativeProcess git @('-C', [string]$context.repositoryRoot, 'merge-base', '--is-ancestor', $ancestor, "$Remote/$Base") -TimeoutSeconds 20
        if ($result.exitCode -ne 0) { throw "PR #$Number merge '$mergeCommit' is not reachable from $Remote/$Base." }
    }
    return $mergeCommit
}

function Get-PrGate {
    param($Pull, [string]$Slug, [string]$Head, [string[]]$Checks)
    if ([bool]$Pull.draft) { return [pscustomobject]@{ status='waiting'; reason='PR is a draft.' } }
    $decision = Get-PrCheckDecision $Slug $Head ([string]$Pull.merge_commit_sha) $Checks ([int]$Pull.number)
    if ($decision.failed.Count -gt 0) { return [pscustomobject]@{ status='failed'; reason="CI failed for $Head`: $($decision.failed -join ', ')" } }
    if ($decision.pending.Count -gt 0) { return [pscustomobject]@{ status='waiting'; reason="Waiting for checks: $($decision.pending -join ', ')" } }
    if ($null -eq $Pull.mergeable -or [string]$Pull.mergeable_state -in @('unknown', 'blocked', 'behind', 'unstable')) {
        return [pscustomobject]@{ status='waiting'; reason="GitHub merge gate: $($Pull.mergeable_state)" }
    }
    if (-not [bool]$Pull.mergeable -or [string]$Pull.mergeable_state -ne 'clean') {
        return [pscustomobject]@{ status='blocked'; reason="PR cannot merge: $($Pull.mergeable_state)" }
    }
    return [pscustomobject]@{ status='ready'; reason='' }
}

function Get-PrPublicSnapshot {
    param($Pull, [string]$Head, [string]$BaseCommit)
    $mirrorCheck = $null
    try {
        if (Get-FactoryPublicSnapshotChecker $context.repositoryRoot $BaseCommit) {
            $number = [int]$Pull.number
            $merge = [string]$Pull.merge_commit_sha
            $wait = [pscustomobject]@{status='waiting'; reason="Waiting for PR #$number test merge of the reviewed base and head."}
            if ($merge -cnotmatch '^[0-9a-f]{40}$') { return $wait }
            # Keep the operator's FETCH_HEAD intact. A refreshed test merge
            # must match both reviewed parents and the SHA reported by the API.
            $ref = "refs/factory/public-snapshot/$([Guid]::NewGuid().ToString('N'))"
            try {
                $null = Invoke-PrGit @('fetch','--no-write-fetch-head','--no-tags','--no-recurse-submodules',
                    $remote, "refs/pull/$number/merge:$ref")
                $parents = Invoke-PrGit @('--no-replace-objects','rev-list','--parents','-1',$ref)
                if ($parents -cne "$merge $BaseCommit $Head") { return $wait }
                $mirrorCheck = Assert-FactoryPublicSnapshot $context.repositoryRoot $BaseCommit $merge
                if ((Get-PrRemoteBranchSha $remote $Pull.base.ref) -cne $BaseCommit) { return $wait }
            } finally {
                $null = Invoke-PrGit @('update-ref','-d',$ref)
            }
        }
    } catch [IO.InvalidDataException] {
        return [pscustomobject]@{status='denied'; reason=$_.Exception.Message}
    } catch {
        return [pscustomobject]@{status='snapshot-error'; reason="Public mirror validation pending: $($_.Exception.Message)"}
    }
    return [pscustomobject]@{ status='ready'; reason=''; publicMirrorCheck=$mirrorCheck }
}

function Invoke-PrSecurityGate {
    return Invoke-FactoryTaskSecurityCheck -Context $context -Config (Read-FactoryJson -Path ([string]$context.configPath)) -Task $task
}

function Request-PrRework {
    param([string]$Reason, [switch]$CiFailure)
    if (-not [string](Get-FactoryNestedValue (Get-FactoryNestedValue $task 'backgroundSession') 'id')) {
        Set-PrTaskState -ExpectedStatus 'approved' -Status 'blocked' -ErrorText "$Reason. No worker session is retained for automatic rework."
        return [ordered]@{ taskId=$TaskId; status='blocked'; reason=$Reason }
    }
    $reworkArguments = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'task-action.ps1'),
        '-Repository', [string]$context.repositoryRoot, '-Action', 'rework', '-TaskId', $TaskId,
        '-Instructions', $Reason
    )
    if ($CiFailure) { $reworkArguments += '-CiFailureRework' }
    $run = Invoke-FactoryNativeProcess pwsh $reworkArguments -TimeoutSeconds 120
    if ($run.exitCode -ne 0) { throw "CI failed, but automatic rework could not be queued: $($run.output)" }
    return [ordered]@{ taskId=$TaskId; status='rework'; reason=$Reason }
}

function Complete-PrCleanup {
    $run = Invoke-FactoryNativeProcess pwsh @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'cleanup-task.ps1'),
        '-Repository', [string]$context.repositoryRoot, '-TaskId', $TaskId, '-ClaudeCommand', $ClaudeCommand,
        '-FinalizePublication'
    ) -TimeoutSeconds 600
    if ($run.exitCode -ne 0) { throw "PRs were merged, but cleanup failed: $($run.output)" }
    return [string]$run.stdout | ConvertFrom-Json -DateKind String
}

$context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository -Initialize) |
    ConvertFrom-Json -DateKind String
$state = Read-FactoryJson -Path ([string]$context.statePath)
$task = Get-FactoryTask -State $state -TaskId $TaskId
$commit = [string]$task.commit
if ((Get-FactoryPublicationMode $null $task) -eq 'pr-only') {
    # Never enter the merge pipeline, even for an explicit integration request.
    if ($PrAction -ne 'observe' -or $task.status -notin @('pr-checks','pr-ready','pr-failed') -or
        -not (Test-FactoryTaskHasCurrentApprovedReview $task)) { throw 'PR-only delivery permits observation of the reviewed PR only.' }
    $pr = $task.pr
    $plan = $task.review.integrationPlan
    $hash = Assert-FactoryIntegrationPlan $plan $TaskId $commit
    if ($plan.version -ne 3 -or $plan.publicationMode -ne 'pr-only' -or $pr.commit -cne $commit -or
        $pr.branch -cne $task.branch -or $pr.base -cne $plan.developmentBranch -or [int]$pr.number -lt 1 -or
        $pr.repository -notmatch '^[a-z0-9_.-]+/[a-z0-9_.-]+$') { throw 'PR-only handoff identity changed.' }
    $slug = $pr.repository
    $next = 'pr-checks'
    $detail = ''
    $testGap = ''
    $evidence = $null
    try {
        $pull = Get-PrPull $slug $pr.number
        Assert-PrPull $pull $slug $commit $pr.base $pr.branch
        if ($pull.number -ne $pr.number -or $pull.state -ne 'open') { throw "Expected open PR #$($pr.number). Check its disposition on GitHub." }
        $testMerge = if ($plan.developmentChecks.Count) { Get-PrVerifiedTestMerge $pull $slug $commit } else { '' }
        $checks = Get-PrCheckDecision $slug $commit $testMerge @($plan.developmentChecks) $pr.number -Handoff
        # gh pr checks selects by number. Check the head again before binding results.
        $after = Get-PrPull $slug $pr.number
        Assert-PrPull $after $slug $commit $pr.base $pr.branch
        if ($after.number -ne $pr.number -or $after.state -ne 'open') { throw 'PR changed while reading CI.' }
        $evidence = [pscustomobject]@{
            commit=$commit;mergeCommit=$testMerge;testResults=@();pendingRuns=@();warning='';observedAt=Get-FactoryUtcTimestamp
            jobs=@(Get-FactoryNestedValue $checks 'jobs' @() | ForEach-Object {
                [pscustomobject]@{
                    name=ConvertTo-FactoryEvidenceText $_.name 200;status=ConvertTo-FactoryEvidenceText $_.status 40
                    link=ConvertTo-FactoryEvidenceText $_.link 1000
                }
            })
        }
        if ($checks.failed.Count) { $next = 'pr-failed'; $detail = $checks.failed -join ', ' }
        elseif ($checks.pending.Count) {
            $detail = $checks.pending -join ', '
            if ([DateTimeOffset]::UtcNow -gt [DateTimeOffset]::Parse($pr.openedAt).AddMinutes(60)) {
                $next = 'pr-failed'; $detail = "CI still unconfirmed after 60 minutes: $detail"
            }
        } else {
            $next = 'pr-ready'
            $passed = if ($plan.developmentChecks.Count) { $plan.developmentChecks } else { $checks.passed }
            $changedTests = @(Get-FactoryNestedValue $task.review 'changedTests' @())
            $artifacts = @(Get-FactoryNestedValue (Get-FactoryNestedValue (Read-FactoryJson $context.configPath) 'publication') 'testResultArtifacts' @())
            if ($changedTests.Count -and $artifacts.Count) {
                # Missing evidence is reported. It never changes the CI gate.
                try {
                    $read = Get-PrTestResults $slug $commit $changedTests $artifacts
                    $evidence.testResults = $read.results
                    $evidence.pendingRuns = $read.pendingRuns
                    $evidence.warning = ConvertTo-FactoryEvidenceText ($read.warnings -join ' ') 600
                } catch { $evidence.warning = ConvertTo-FactoryEvidenceText "Could not read CI test results: $($_.Exception.Message)" 600 }
            }
            Set-FactoryProperty $task.pr 'checks' ([pscustomobject]@{commit=$commit;evidence=$evidence})
            $testGap = ConvertTo-FactoryEvidenceText (Get-FactoryTestGap (Get-FactoryTestEvidence $task)) 900
            $detail = "Team owns merge. $testGap CI passed: $($passed -join ', ')" -replace ' {2,}', ' '
        }
    } catch { $next = 'pr-failed'; $detail = $_.Exception.Message }
    $detail = ConvertTo-FactoryEvidenceText $detail 1200
    $lock = Enter-FactoryMutex $context.projectKey
    try {
        $latest = Read-FactoryJson $context.statePath
        $current = Get-FactoryTask $latest $TaskId
        if ($current.status -ne $task.status -or $current.commit -cne $commit -or $current.pr.number -ne $pr.number -or
            $current.pr.openedAt -ne $pr.openedAt -or $current.review.integrationPlan.planHash -cne $hash -or
            $current.updatedAt -cne $task.updatedAt -or
            (Get-FactoryPublicationMode $null $current) -ne 'pr-only') { throw 'Task changed during PR observation.' }
        $current.status = $next
        $current.error = if ($next -eq 'pr-failed') { $detail } else { $null }
        $current.updatedAt = Get-FactoryUtcTimestamp
        Set-FactoryProperty $current.pr 'checks' ([pscustomobject]@{
            commit=$commit;status=$next;summary=$detail;testGap=$testGap;evidence=$evidence;observedAt=$current.updatedAt
        })
        $latest.updatedAt = $current.updatedAt
        Write-FactoryJsonAtomic $context.statePath $latest
    } finally { Exit-FactoryMutex $lock }
    [ordered]@{taskId=$TaskId;status=$next;url=$pr.url;commit=$commit;reason=$detail} | ConvertTo-Json -Depth 8
    return
}
if ((Get-FactoryPublicationMode -Config $null -Task $task) -ne 'pr' -or [string]$task.status -notin @('approved', 'integrating', 'production', 'blocked')) {
    throw "Task '$TaskId' is not ready for PR publication."
}
$review = Get-FactoryNestedValue $task 'review'
$plan = Get-FactoryNestedValue $review 'integrationPlan'
$approval = Get-FactoryNestedValue $task 'approval'
$planHash = Assert-FactoryIntegrationPlan -Plan $plan -TaskId $TaskId -Commit $commit
if ($plan.version -ne 2) { throw 'Merge requires a PR publication plan.' }
if ([string]$approval.commit -cne $commit -or [string]$approval.planHash -cne $planHash -or [string]$review.verdict -ne 'approved') {
    throw "Task '$TaskId' lacks current approval for its PR plan."
}
if (-not (Test-FactoryMergeGate -Context $context -Config (Read-FactoryJson -Path ([string]$context.configPath)) -Task $task)) {
    [ordered]@{taskId=$TaskId;status='merge-gate';next="factory merge $TaskId --yes"} | ConvertTo-Json -Depth 8
    return
}
$remote = [string]$plan.remote
$slug = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $task 'pr') 'repository')
$pr = Get-FactoryNestedValue $task 'pr'
if (-not $slug -or [int]$pr.number -lt 1 -or [string]$pr.commit -cne $commit) { throw "Task '$TaskId' has no open PR for its approved commit." }

# A failed promotion check can leave a task blocked after a later production
# merge includes its exact source commit. Only a recorded promotion PR that
# GitHub reports merged, with both its head and merge commit on the production
# branch, may re-enter the normal post-merge verification and cleanup path.
if ([string]$task.status -eq 'blocked') {
    $blockedIntegration = Get-FactoryNestedValue $task 'integration'
    $blockedProduction = Get-FactoryNestedValue $task 'production'
    $blockedSource = if ([string]$plan.productionMode -eq 'task-only') { $commit } else { [string]$blockedIntegration.mergeCommit }
    if (-not [string]$plan.productionBranch -or [string]$blockedIntegration.status -ne 'published' -or
        [string]$blockedIntegration.taskCommit -cne $commit -or $blockedSource -cnotmatch '^[a-f0-9]{40}$' -or
        [string]$blockedProduction.status -ne 'pr-open' -or [string]$blockedProduction.taskCommit -cne $commit -or
        [string]$blockedProduction.sourceCommit -cne $blockedSource -or [int]$blockedProduction.prNumber -lt 1 -or
        [string]$blockedProduction.branch -cne "factory-promote/$(ConvertTo-FactoryTaskArtifactName -TaskId $TaskId)" -or
        [string]$blockedProduction.targetBranch -cne [string]$plan.productionBranch) {
        throw "Task '$TaskId' has no recorded blocked promotion eligible for reconciliation."
    }
    $blockedPull = Get-PrPull $slug ([int]$blockedProduction.prNumber)
    Assert-PrPull $blockedPull $slug $blockedSource ([string]$plan.productionBranch) ([string]$blockedProduction.branch)
    if (-not [bool]$blockedPull.merged) {
        [ordered]@{taskId=$TaskId;status='pr-blocked';reason=[string]$task.error;url=[string]$blockedProduction.prUrl} | ConvertTo-Json -Depth 8
        return
    }
    $null = Confirm-PrMerge $blockedPull $slug ([int]$blockedProduction.prNumber) $blockedSource `
        ([string]$plan.productionBranch) ([string]$blockedProduction.branch) $remote
    Set-PrTaskState -ExpectedStatus 'blocked' -Status 'production'
    Set-FactoryProperty $task 'status' 'production'
}

if ([string]$task.status -in @('approved', 'integrating')) {
    $developmentMirror = $null
    $pull = Get-PrPull $slug ([int]$pr.number)
    Assert-PrPull $pull $slug $commit ([string]$plan.developmentBranch) ([string]$task.branch)
    if (-not [bool]$pull.merged) {
        $currentBase = Get-PrRemoteBranchSha $remote ([string]$plan.developmentBranch)
        if ($currentBase -cne [string]$plan.developmentBase) {
            # The task's own PR may have merged since the first PR read.
            $pull = Get-PrPull $slug ([int]$pr.number)
            Assert-PrPull $pull $slug $commit ([string]$plan.developmentBranch) ([string]$task.branch)
            if (-not [bool]$pull.merged) {
                $reason = "Development moved from reviewed base $($plan.developmentBase) to $currentBase. Run factory sync $TaskId and review again."
                Set-PrTaskState -ExpectedStatus ([string]$task.status) -Status 'held' -ErrorText $reason -ClearApproval
                [ordered]@{taskId=$TaskId;status='pr-stale';reason=$reason;url=[string]$pr.url} | ConvertTo-Json -Depth 8
                return
            }
        }
    }
    if (-not [bool]$pull.merged) {
        if ([string]$plan.productionBranch) {
            $currentProductionBase = Get-PrRemoteBranchSha $remote ([string]$plan.productionBranch)
            if ($currentProductionBase -cne [string]$plan.productionBase) {
                $reason = "Production moved from reviewed base $($plan.productionBase) to $currentProductionBase. Run factory sync $TaskId and review again."
                Set-PrTaskState -ExpectedStatus ([string]$task.status) -Status 'held' -ErrorText $reason -ClearApproval
                [ordered]@{taskId=$TaskId;status='pr-stale';reason=$reason;url=[string]$pr.url} | ConvertTo-Json -Depth 8
                return
            }
        }
        $gate = Get-PrGate $pull $slug $commit @($plan.developmentChecks)
        if ($gate.status -eq 'ready') { $gate = Get-PrPublicSnapshot $pull $commit $currentBase }
        if ($gate.status -ne 'ready' -and [string]$task.status -eq 'integrating') {
            Set-PrTaskState -ExpectedStatus 'integrating' -Status 'approved'
        }
        if ($gate.status -eq 'failed') { (Request-PrRework $gate.reason -CiFailure) | ConvertTo-Json -Depth 8; return }
        if ($gate.status -eq 'denied') { (Request-PrRework $gate.reason) | ConvertTo-Json -Depth 8; return }
        if ($gate.status -eq 'snapshot-error') {
            Set-PrTaskState -ExpectedStatus 'approved' -Status 'blocked' -ErrorText $gate.reason
            [ordered]@{taskId=$TaskId;status='blocked';reason=$gate.reason;url=[string]$pr.url} | ConvertTo-Json -Depth 8
            return
        }
        if ($gate.status -ne 'ready') { [ordered]@{taskId=$TaskId;status="pr-$($gate.status)";reason=$gate.reason;url=[string]$pr.url} | ConvertTo-Json -Depth 8; return }
        $developmentMirror = $gate.publicMirrorCheck
        if ($PrAction -eq 'observe') { [ordered]@{taskId=$TaskId;status='pr-ready';url=[string]$pr.url} | ConvertTo-Json -Depth 8; return }
        $security = Invoke-PrSecurityGate
        if ([int]$security.exitCode -ne 0) {
            if ([string]$task.status -eq 'integrating') { Set-PrTaskState -ExpectedStatus 'integrating' -Status 'approved' }
            (Request-PrRework "Security: $($security.summary)") | ConvertTo-Json -Depth 8
            return
        }
    }
    if ([string]$task.status -eq 'approved') { Set-PrTaskState -ExpectedStatus 'approved' -Status 'integrating' }
    $mergeCommit = Confirm-PrMerge $pull $slug ([int]$pr.number) $commit ([string]$plan.developmentBranch) ([string]$task.branch) $remote
    $integration = [pscustomobject]@{
        status='published';taskCommit=$commit;mergeCommit=$mergeCommit;branch=[string]$plan.developmentBranch
        prNumber=[int]$pr.number;prUrl=[string]$pr.url;publishedAt=Get-FactoryUtcTimestamp
    }
    if ($developmentMirror) { Set-FactoryProperty $integration 'publicMirrorCheck' $developmentMirror }
    Set-FactoryProperty $pr 'status' 'merged'
    Set-FactoryProperty $pr 'mergeCommit' $mergeCommit
    Set-FactoryProperty $pr 'mergedAt' (Get-FactoryUtcTimestamp)
    $nextStatus = if ([string]$plan.productionBranch) { 'production' } else { 'integrating' }
    Set-PrTaskState -ExpectedStatus 'integrating' -Status $nextStatus -Integration $integration -Pr $pr
    if (-not [string]$plan.productionBranch) {
        $cleanup = Complete-PrCleanup
        [ordered]@{taskId=$TaskId;status=[string]$cleanup.status;integration=$integration;cleanup=$cleanup} | ConvertTo-Json -Depth 20
        return
    }
    [ordered]@{taskId=$TaskId;status='production';integration=$integration} | ConvertTo-Json -Depth 12
    return
}

# Promotion starts from the exact development merge (or the reviewed task
# commit in task-only mode). The source SHA is immutable after branch creation.
$integration = Get-FactoryNestedValue $task 'integration'
if ([string]$integration.status -ne 'published' -or [string]$integration.taskCommit -cne $commit) {
    throw "Task '$TaskId' has no verified development publication."
}
$postMergeChecks = @(Get-FactoryNestedValue $plan 'developmentPostMergeChecks' @())
if ($postMergeChecks.Count -gt 0) {
    $developmentMerge = [string]$integration.mergeCommit
    if ($developmentMerge -cnotmatch '^[a-f0-9]{40}$') { throw "Task '$TaskId' has no exact development merge for its post-merge checks." }
    $verification = Get-FactoryNestedValue $integration 'postMergeVerification'
    if ($null -ne $verification) {
        if ([string]$verification.sha -cne $developmentMerge) { throw "Task '$TaskId' recorded post-merge checks for another development commit." }
    } else {
        $decision = Get-PrCheckDecision $slug $developmentMerge $developmentMerge $postMergeChecks 0
        $elapsed = [DateTime]::UtcNow - (ConvertTo-FactoryUtcDateTime ([string]$integration.publishedAt))
        $reason = ''
        if ($decision.failed.Count -gt 0) {
            $reason = "Development post-merge checks failed for $developmentMerge`: $($decision.failed -join ', ')."
        } elseif ($decision.missing.Count -gt 0 -and $elapsed.TotalMinutes -ge 10) {
            $reason = "Development post-merge checks did not appear within 10 minutes for $developmentMerge`: $($decision.missing -join ', ')."
        } elseif ($decision.pending.Count -gt 0 -and $elapsed.TotalMinutes -ge 60) {
            $reason = "Development post-merge checks did not finish within 60 minutes for $developmentMerge`: $($decision.pending -join ', ')."
        }
        if ($reason) {
            Set-PrTaskState -ExpectedStatus 'production' -Status 'blocked' -ErrorText $reason
            [ordered]@{taskId=$TaskId;status='blocked';reason=$reason} | ConvertTo-Json -Depth 8
            return
        }
        if ($decision.pending.Count -gt 0) {
            [ordered]@{taskId=$TaskId;status='pr-waiting';reason="Waiting for development post-merge checks on $developmentMerge`: $($decision.pending -join ', ')"} | ConvertTo-Json -Depth 8
            return
        }
        Set-FactoryProperty $integration 'postMergeVerification' ([pscustomobject]@{sha=$developmentMerge;passedAt=(Get-FactoryUtcTimestamp)})
        Set-PrTaskState -ExpectedStatus 'production' -Status 'production' -Integration $integration
    }
}
$source = if ([string]$plan.productionMode -eq 'task-only') { $commit } else { [string]$integration.mergeCommit }
$promotionBranch = "factory-promote/$(ConvertTo-FactoryTaskArtifactName -TaskId $TaskId)"
$production = Get-FactoryNestedValue $task 'production'
if ($null -ne $production -and [string]$production.sourceCommit -cne $source) {
    throw "Task '$TaskId' promotion source changed after its PR was recorded."
}
if ($null -eq $production) {
    $remoteLine = Invoke-PrGit @('ls-remote', '--heads', $remote, "refs/heads/$promotionBranch")
    if ($remoteLine) {
        if ($remoteLine -notmatch '^([a-f0-9]{40})\s+refs/heads/') { throw "Invalid promotion ref response for '$promotionBranch'." }
        if ([string]$Matches[1] -cne $source) { throw "Promotion branch '$promotionBranch' points to another commit." }
    } else {
        $null = Invoke-PrGit @('push', $remote, "${source}:refs/heads/$promotionBranch")
    }
    $owner = ($slug -split '/')[0]
    $headFilter = [Uri]::EscapeDataString("${owner}:$promotionBranch")
    $existingPulls = @(Invoke-PrApi GET "repos/$slug/pulls?state=all&head=$headFilter&per_page=100")
    if ($existingPulls.Count -gt 1) { throw "Multiple PRs use promotion branch '$promotionBranch'." }
    if ($existingPulls.Count -eq 1) {
        $created = $existingPulls[0]
        if ([string]$created.state -ne 'open') { throw "Prior promotion PR #$($created.number) is closed; inspect it before retrying." }
    } else {
        $created = Invoke-PrApi POST "repos/$slug/pulls" @(
            "title=Promote $TaskId to $($plan.productionBranch)", "head=$promotionBranch",
            "base=$($plan.productionBranch)", "body=Factory task: $TaskId`nDevelopment PR: $($pr.url)`nSource commit: $source"
        )
    }
    Assert-PrPull $created $slug $source ([string]$plan.productionBranch) $promotionBranch
    $production = [pscustomobject]@{
        status='pr-open';taskCommit=$commit;sourceCommit=$source;branch=$promotionBranch
        prNumber=[int]$created.number;prUrl=[string]$created.html_url;targetBranch=[string]$plan.productionBranch
        openedAt=Get-FactoryUtcTimestamp
    }
    Set-PrTaskState -ExpectedStatus 'production' -Status 'production' -Production $production
}
$promotion = Get-PrPull $slug ([int]$production.prNumber)
Assert-PrPull $promotion $slug $source ([string]$plan.productionBranch) $promotionBranch
if (-not [bool]$promotion.merged) {
    $currentProductionBase = Get-PrRemoteBranchSha $remote ([string]$plan.productionBranch)
    if ($currentProductionBase -cne [string]$plan.productionBase) {
        $reason = "Production moved from reviewed base $($plan.productionBase) to $currentProductionBase after development merged. Inspect the promotion PR."
        Set-PrTaskState -ExpectedStatus 'production' -Status 'blocked' -ErrorText $reason
        [ordered]@{taskId=$TaskId;status='blocked';reason=$reason;url=[string]$production.prUrl} | ConvertTo-Json -Depth 8
        return
    }
    $gate = Get-PrGate $promotion $slug $source @($plan.productionChecks)
    if ($gate.status -eq 'ready') { $gate = Get-PrPublicSnapshot $promotion $source $currentProductionBase }
    if ($gate.status -in @('failed','denied','snapshot-error')) {
        $reason = if ($gate.status -eq 'failed') { "Production PR CI failed: $($gate.reason)." } else { $gate.reason }
        Set-PrTaskState -ExpectedStatus 'production' -Status 'blocked' -ErrorText "$reason Development was already merged; inspect the promotion PR."
        [ordered]@{taskId=$TaskId;status='blocked';reason=$gate.reason;url=[string]$production.prUrl} | ConvertTo-Json -Depth 8
        return
    }
    if ($gate.status -ne 'ready') { [ordered]@{taskId=$TaskId;status="pr-$($gate.status)";reason=$gate.reason;url=[string]$production.prUrl} | ConvertTo-Json -Depth 8; return }
    if ($gate.publicMirrorCheck) { Set-FactoryProperty $production 'publicMirrorCheck' $gate.publicMirrorCheck }
    if ($PrAction -eq 'observe') { [ordered]@{taskId=$TaskId;status='pr-ready';url=[string]$production.prUrl} | ConvertTo-Json -Depth 8; return }
    $security = Invoke-PrSecurityGate
    if ([int]$security.exitCode -ne 0) {
        $reason = "Production PR security check failed: $($security.summary). Development was already merged; inspect the promotion PR."
        Set-PrTaskState -ExpectedStatus 'production' -Status 'blocked' -ErrorText $reason
        [ordered]@{taskId=$TaskId;status='blocked';reason=$reason;url=[string]$production.prUrl} | ConvertTo-Json -Depth 8
        return
    }
}
$releaseMerge = Confirm-PrMerge $promotion $slug ([int]$production.prNumber) $source ([string]$plan.productionBranch) $promotionBranch $remote
if ([string]$plan.productionBranch -ceq 'master' -and [string]$production.status -ne 'published') {
    $recordedMerge = [string](Get-FactoryNestedValue $production 'mergeCommit')
    if ($recordedMerge -and $recordedMerge -cne $releaseMerge) {
        throw "Task '$TaskId' recorded a different master merge commit."
    }
    if ($null -eq (Get-FactoryNestedValue $production 'verification')) {
        $verification = New-PrMasterVerification $slug ([string]$plan.productionBase)
        Set-FactoryProperty $production 'status' 'verifying'
        Set-FactoryProperty $production 'mergeCommit' $releaseMerge
        Set-FactoryProperty $production 'publishedAt' (Get-FactoryUtcTimestamp)
        Set-FactoryProperty $production 'verification' $verification
        Set-PrTaskState -ExpectedStatus 'production' -Status 'production' -Production $production
    }
    $decision = Get-PrMasterDecision $slug $releaseMerge $production.verification ([string]$plan.productionBase)
    if ($decision.status -eq 'failed') {
        $reason = "Master checks failed for $releaseMerge`: $($decision.reason). Code was already merged; inspect the check and fix through a new PR."
        Set-PrTaskState -ExpectedStatus 'production' -Status 'blocked' -Production $production -ErrorText $reason
        [ordered]@{taskId=$TaskId;status='blocked';reason=$reason;url=[string]$production.prUrl} | ConvertTo-Json -Depth 8
        return
    }
    if ($decision.status -ne 'ready') {
        [ordered]@{taskId=$TaskId;status='pr-waiting';reason="Waiting for master checks on $releaseMerge`: $($decision.reason)";url=[string]$production.prUrl} | ConvertTo-Json -Depth 8
        return
    }
    Set-FactoryProperty $production.verification 'passedAt' (Get-FactoryUtcTimestamp)
}
Set-FactoryProperty $production 'status' 'published'
Set-FactoryProperty $production 'mergeCommit' $releaseMerge
if (-not [string](Get-FactoryNestedValue $production 'publishedAt')) { Set-FactoryProperty $production 'publishedAt' (Get-FactoryUtcTimestamp) }
Set-PrTaskState -ExpectedStatus 'production' -Status 'production' -Production $production
$cleanup = Complete-PrCleanup
[ordered]@{taskId=$TaskId;status=[string]$cleanup.status;integration=$integration;production=$production;cleanup=$cleanup} | ConvertTo-Json -Depth 20

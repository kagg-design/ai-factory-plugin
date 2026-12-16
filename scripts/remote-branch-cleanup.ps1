#requires -Version 7.6
# Best-effort remote ref cleanup after a task has reached a terminal outcome.
# A failed check leaves the ref in place and returns a result for the operator.
if (-not (Get-Command Get-FactoryNestedValue -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'factory-common.ps1')
}

function Invoke-FactoryRemoteBranchCleanup {
    param(
        [Parameter(Mandatory = $true)][string]$RepositoryRoot,
        [Parameter(Mandatory = $true)][string]$Remote,
        [Parameter(Mandatory = $true)]$Task,
        [ValidateSet('published', 'rejected')][string]$Outcome
    )

    $claim = Get-FactoryNestedValue $Task 'pr'
    if ($null -eq $claim) { return }
    $taskId = [string](Get-FactoryNestedValue $Task 'id')
    $slug = [string](Get-FactoryNestedValue $claim 'repository')
    $workerBranch = [string](Get-FactoryNestedValue $claim 'branch')
    $descriptors = @([pscustomobject]@{
        kind = 'worker'
        branch = $workerBranch
        expectedSha = [string](Get-FactoryNestedValue $Task 'commit')
        claimSha = [string](Get-FactoryNestedValue $claim 'commit')
        base = [string](Get-FactoryNestedValue $claim 'base')
        number = Get-FactoryNestedValue $claim 'number'
        validName = ($workerBranch -clike 'factory-worker/*' -and $workerBranch -ceq [string](Get-FactoryNestedValue $Task 'branch'))
    })
    $production = Get-FactoryNestedValue $Task 'production'
    if ($null -ne $production -and [string](Get-FactoryNestedValue $production 'branch')) {
        $promotionBranch = [string](Get-FactoryNestedValue $production 'branch')
        $descriptors += [pscustomobject]@{
            kind = 'promotion'
            branch = $promotionBranch
            expectedSha = [string](Get-FactoryNestedValue $production 'sourceCommit')
            claimSha = [string](Get-FactoryNestedValue $production 'sourceCommit')
            base = [string](Get-FactoryNestedValue $production 'targetBranch')
            number = Get-FactoryNestedValue $production 'prNumber'
            validName = ($promotionBranch -ceq "factory-promote/$(ConvertTo-FactoryTaskArtifactName -TaskId $taskId)")
        }
    }

    foreach ($entry in $descriptors) {
        $branch = [string]$entry.branch
        $result = [ordered]@{ branch = $branch; status = 'failed'; message = '' }
        try {
            $number = 0
            if (-not $entry.validName -or
                $slug -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -or
                $entry.expectedSha -cnotmatch '^[a-f0-9]{40}$' -or
                $entry.claimSha -cne $entry.expectedSha -or
                -not [string]$entry.base -or
                -not [int]::TryParse([string]$entry.number, [ref]$number) -or $number -lt 1) {
                throw "Recorded $($entry.kind) PR identity is incomplete or does not match the task."
            }
            $reference = "refs/heads/$branch"
            $refCheck = Invoke-FactoryNativeProcess git @(
                '-C', $RepositoryRoot, 'check-ref-format', $reference
            ) -TimeoutSeconds 30
            if ($refCheck.exitCode -ne 0) { throw "Unsafe remote branch ref '$reference'." }
            $remoteCheck = Invoke-FactoryNativeProcess git @(
                '-C', $RepositoryRoot, 'remote', 'get-url', '--push', $Remote
            ) -TimeoutSeconds 30
            $pushUrl = ([string]$remoteCheck.stdout).Trim()
            if ($remoteCheck.exitCode -ne 0 -or
                $pushUrl -cnotmatch '^(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?$') {
                throw "Configured push remote does not match the recorded PR repository '$slug'."
            }
            if ([string]$Matches[1] -cne $slug) {
                throw "Configured push remote does not match the recorded PR repository '$slug'."
            }
            $read = Invoke-FactoryNativeProcess git @(
                '-C', $RepositoryRoot, 'ls-remote', '--heads', $Remote, $reference
            ) -TimeoutSeconds 60
            if ($read.exitCode -ne 0) { throw "Could not read remote branch '$Remote/$branch': $($read.output)" }
            $line = ([string]$read.stdout).Trim()
            if (-not $line) {
                $result.status = 'absent'
                $result.message = 'Remote branch is already absent.'
                [pscustomobject]$result
                continue
            }
            if ($line -cnotmatch '^([a-f0-9]{40})\s+(refs/heads/.+)$' -or [string]$Matches[2] -cne $reference) {
                throw "Remote branch lookup returned an unexpected ref for '$branch'."
            }
            if ([string]$Matches[1] -cne [string]$entry.expectedSha) {
                $result.status = 'skipped'
                $result.message = 'Remote branch tip differs from the recorded task commit.'
                [pscustomobject]$result
                continue
            }

            $detail = Invoke-FactoryNativeProcess gh @(
                'api', '--hostname', 'github.com', '--method', 'GET', "repos/$slug/pulls/$number"
            ) -WorkingDirectory $RepositoryRoot -TimeoutSeconds 30
            if ($detail.exitCode -ne 0 -or -not [string]$detail.stdout) {
                throw "Could not verify PR #${number}: $($detail.output)"
            }
            $pull = [string]$detail.stdout | ConvertFrom-Json -DateKind String
            if ([int](Get-FactoryNestedValue $pull 'number' 0) -ne $number -or
                [string](Get-FactoryNestedValue $pull 'html_url') -cne "https://github.com/$slug/pull/$number" -or
                [string](Get-FactoryNestedValue (Get-FactoryNestedValue $pull 'head') 'sha') -cne [string]$entry.expectedSha -or
                [string](Get-FactoryNestedValue (Get-FactoryNestedValue $pull 'head') 'ref') -cne $branch -or
                [string](Get-FactoryNestedValue (Get-FactoryNestedValue (Get-FactoryNestedValue $pull 'head') 'repo') 'full_name') -cne $slug -or
                [string](Get-FactoryNestedValue (Get-FactoryNestedValue $pull 'base') 'ref') -cne [string]$entry.base -or
                [string](Get-FactoryNestedValue (Get-FactoryNestedValue (Get-FactoryNestedValue $pull 'base') 'repo') 'full_name') -cne $slug -or
                [string](Get-FactoryNestedValue $pull 'state') -cne 'closed' -or
                ($Outcome -eq 'published' -and -not [bool](Get-FactoryNestedValue $pull 'merged' $false))) {
                throw "PR #$number is not confirmed closed at the recorded branch, target and SHA."
            }
            $owner = ($slug -split '/')[0]
            $head = [Uri]::EscapeDataString("${owner}:$branch")
            $open = Invoke-FactoryNativeProcess gh @(
                'api', '--hostname', 'github.com', '--method', 'GET',
                "repos/$slug/pulls?state=open&head=$head&per_page=1"
            ) -WorkingDirectory $RepositoryRoot -TimeoutSeconds 30
            if ($open.exitCode -ne 0 -or -not [string]$open.stdout) {
                throw "Could not check open PRs for '$branch': $($open.output)"
            }
            $openText = ([string]$open.stdout).Trim()
            if (-not $openText.StartsWith('[')) { throw "Open PR lookup for '$branch' returned invalid JSON." }
            $openPulls = $openText | ConvertFrom-Json -DateKind String -NoEnumerate
            if (@($openPulls).Count -gt 0) {
                $result.status = 'skipped'
                $result.message = 'A PR still uses this branch.'
                [pscustomobject]$result
                continue
            }

            $delete = Invoke-FactoryNativeProcess git @(
                '-C', $RepositoryRoot, 'push', "--force-with-lease=${reference}:$($entry.expectedSha)",
                $Remote, ":$reference"
            ) -TimeoutSeconds 60
            if ($delete.exitCode -ne 0) { throw "Remote branch deletion failed: $($delete.output)" }
            $result.status = 'deleted'
            $result.message = 'Deleted at the recorded SHA.'
        } catch {
            $result.message = $_.Exception.Message
        }
        [pscustomobject]$result
    }
}

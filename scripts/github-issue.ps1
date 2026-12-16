#requires -Version 7.6
param([string]$Url, [string]$Root, [string]$Remote, [string]$Mode, [switch]$Force)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')

if ($Url -notmatch '\Ahttps://github\.com/([a-z0-9][a-z0-9-]*)/([a-z0-9_.-]+)/issues/([1-9][0-9]{0,14})/?(?:[?#][^\s]*)?\z' -or
    $Matches[2] -in @('.','..')) { throw 'Expected an issue URL like https://github.com/example/plugin/issues/42.' }
$slug = "$($Matches[1])/$($Matches[2])".ToLowerInvariant()
$number = $Matches[3]
$canonical = "https://github.com/$slug/issues/$number"
$git = Invoke-FactoryNativeProcess git @('remote','get-url',$Remote) -WorkingDirectory $Root
if (-not $Force -and ($git.exitCode -ne 0 -or (Get-FactoryGitHubSlug $git.stdout.Trim()) -ne $slug)) {
    throw 'GitHub issue does not match the project remote. Use --force only for an intentional cross-repository task.'
}
$endpoint = "repos/$slug/issues/$number"
$read = Invoke-FactoryNativeProcess gh @('api','--hostname','github.com','--method','GET',$endpoint) -WorkingDirectory $Root -TimeoutSeconds 30
if ($read.exitCode -ne 0) { throw 'GitHub issue read failed. Check gh authentication and issue access.' }
$issue = $read.stdout | ConvertFrom-Json -DateKind String
if ($issue.PSObject.Properties['pull_request'] -or $issue.html_url -ine $canonical -or [string]$issue.number -cne $number -or
    $issue.state -ne 'open' -or -not ([string]$issue.title).Trim()) { throw 'Expected an open issue at the exact URL. Check for a PR, redirect or closed issue.' }
$notes = [Collections.Generic.List[string]]::new()
if ([int]$issue.comments -gt 50) { throw 'More than 50 comments. Supply a reviewed brief with factory new FILE.' }
if ([int]$issue.comments -gt 0) {
    $read = Invoke-FactoryNativeProcess gh @('api','--hostname','github.com','--method','GET',"$endpoint/comments?per_page=100") -WorkingDirectory $Root -TimeoutSeconds 30
    if ($read.exitCode -ne 0) { throw 'Could not load the GitHub discussion.' }
    $comments = ConvertFrom-Json -InputObject $read.stdout -NoEnumerate -DateKind String
    if ($comments.Count -ne [int]$issue.comments) { throw 'GitHub discussion changed during import. Retry the issue URL.' }
    foreach ($comment in $comments) { $notes.Add("@$($comment.user.login) $($comment.created_at): $($comment.body)") }
}
if (@($notes | Where-Object Length -gt 4000).Count -or ([string]$issue.body).Length -gt 50000) {
    throw 'Issue exceeds the intake limits. Supply a reviewed brief with factory new FILE.'
}
[pscustomobject]@{
    version=1; source=[pscustomobject]@{adapter='github';id="$slug#$number";url=$canonical;suppliedUrl=$canonical}
    startMode=$Mode; title=[string]$issue.title
    brief=if (([string]$issue.body).Trim()) { [string]$issue.body } else { [string]$issue.title }
    acceptanceCriteria=@(); sourceNotes=@($notes); sourceError=$null
}

#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/test-evidence.ps1')
. (Join-Path $PluginRoot 'scripts/pr-description.ps1')

function Assert-Description([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-Text([string]$Actual, [string]$Expected) {
    if ($Actual -cne $Expected) { throw "Expected '$Expected', got '$Actual'." }
}

# References, mentions and markup from untrusted text do nothing on GitHub.
foreach ($pair in @(
    @('Fixes #42', 'Fixes No. 42'),
    @('closes: other/repo#7 and GH-8', 'closes: other/repo No. 7 and GH No. 8'),
    @('Resolves https://github.com/example/private/issues/9#issuecomment-1 now', 'Resolves GitHub item 9 now'),
    @('ping @octocat and (@example/team), mail dev@example.invalid', 'ping @ octocat and (@ example/team), mail \[email\]'),
    @('&#64;octocat &commat;octocat &#35;42', '\& No. 64;octocat \&commat;octocat \& No. 35;42'),
    @('![x](https://example.com/a.png) <img src=x>', '!\[x\](https://example.com/a.png) \<img src=x\>'),
    @('run `npm i @example/env` twice', 'run `npm i @example/env` twice'),
    @('Fixes `#42`', 'Fixes `No. 42`'),
    @('odd ` tick @octocat', 'odd '' tick @ octocat'),
    @('\`@octocat`', '\\`@octocat`'),
    @('# heading', '\# heading'),
    @('1. item', '1\. item'),
    @('See https://example.com/@user/#1-setup', 'See https://example.com/@user/#1-setup'),
    @("two`r`nlines`tand $([char]0x202E)direction", 'two lines and direction')
)) { Assert-Text (ConvertTo-FactoryPrText $pair[0]) $pair[1] }

# Unicode survives, including joined emoji, and a cut never splits a character.
$family = [char]::ConvertFromUtf32(0x1F468) + [char]0x200D + [char]::ConvertFromUtf32(0x1F469)
Assert-Text (ConvertTo-FactoryPrText "Привет, 世界 $family") "Привет, 世界 $family"
$cut = ConvertTo-FactoryPrText (([char]::ConvertFromUtf32(0x1F600)) * 200) 100
Assert-Description ($cut.Length -le 100 -and $cut -notmatch '[\uD800-\uDBFF](?![\uDC00-\uDFFF])') 'A cut left half of a character.'

# Credentials and local paths. The values are assembled so no scanner flags this file.
$drive = 'C:' + '\'
$home1 = $drive + 'Users' + '\John Smith\site\a.php'
$key = 'ghp' + '_' + ('a1' * 12)
foreach ($pair in @(
    @("Open $home1 now", 'Open \[path\] now'),
    @("run `"$($drive)Program Files\php.exe`" -v", 'run \[path\] -v'),
    @("cat /home/dev/site/a.php and ~/notes.txt", 'cat \[path\] and \[path\]'),
    @('Open /wp-admin/edit.php', 'Open /wp-admin/edit.php'),
    @('Open http://localhost:8080/x', 'Open \[internal\]'),
    @("key $key end", 'key \[redacted\] end'),
    @('DB_PASSWORD=hunter2 php artisan test', 'DB\_PASSWORD=\[redacted\] php artisan test'),
    @('{"api_key": "a b c"}', '{"api\_key": \[redacted\]}'),
    @('curl --token abc', 'curl --token \[redacted\]'),
    @('Authorization: Basic abcd', 'Authorization: \[redacted\]')
)) {
    $text = ConvertTo-FactoryPrText $pair[0]
    if ($pair[0] -like 'Auth*') { Assert-Description ($text -notmatch 'abcd') 'An authorization header leaked.' }
    else { Assert-Text $text $pair[1] }
}

# Each private form has a neighbor that must stay readable.
$awsKey = 'wJalrXUtnFEMI' + '/K7MDENG/' + 'bPxRfiCYEXAMPLEKEY'
$users = $drive + 'Users' + '\First Last'
# GitHub's own noreply addresses. They name no mailbox.
$personal = 'by 12+octocat' + '@users.noreply.github.com'
$service = 'from noreply' + '@github.com'
# An image name looks like an address, and an address can look like an image name.
$retina = 'see assets/img/logo' + '@2x.png now'
$digits = 'mail dev' + '@2x.example.invalid now'
$tags = -join (0x68, 0x69 | ForEach-Object { [char]::ConvertFromUtf32(0xE0000 + $_) })
foreach ($pair in @(
    @('mail first.last+x@example.invalid now', 'mail \[email\] now'), @('mail dev%40example.invalid', 'mail \[email\]'),
    @($personal, $personal), @($service, $service),
    @($retina, $retina), @($digits, 'mail \[email\] now'),
    @('clone git@github.com:example/demo.git', 'clone git@github.com:example/demo.git'), @('use actions/checkout@v4 and pkg@1.2.3', 'use actions/checkout@v4 and pkg@1.2.3'),
    @('see https://app.asana.com/0/12/34?focus=true now', 'see \[internal\] now'), @('see asana.com/guide', 'see asana.com/guide'),
    @('see example-team.slack.com/archives/C1/p2', 'see \[internal\]'), @('see api.slack.com/methods', 'see api.slack.com/methods'),
    @('on demo-1.us-1.rapydapps.cloud/wp-admin/ and my.rapyd.cloud', 'on \[internal\] and \[internal\]'), @('on example.cloud/x', 'on example.cloud/x'),
    @("key 2/1200/3400:$('0a' * 16) end", 'key \[redacted\] end'), @('ratio 2/1200/3400:5 end', 'ratio 2/1200/3400:5 end'),
    @('Cookie: sid=abc; theme="a b" next', 'Cookie: \[redacted\] next'), @('run `curl -H "Set-Cookie: sid=abc; Path=/" x`', 'run `curl -H "Set-Cookie: [redacted]" x`'),
    @('Shows a cookie notice; saves it', 'Shows a cookie notice; saves it'),
    @("key $awsKey end", 'key \[redacted\] end'), @("aws_key=$awsKey.", 'aws\_key=\[redacted\].'), @("commit $('0a1b' * 10) end", "commit $('0a1b' * 10) end"),
    @("a$($tags)b", 'a b'),
    @('in /Volumes/disk/a, /app/src/b.php and /github/workspace/c', 'in \[path\], \[path\] and \[path\]'), @('Open /apps/list', 'Open /apps/list'),
    @('in %LOCALAPPDATA%\Temp\a.log and ~\AppData\b', 'in \[path\] and \[path\]'), @('at 50% of ~10 items', 'at 50% of ~10 items'.Replace('~', '\~')),
    @("in $users", 'in \[path\]'), @("in $users, then", 'in \[path\], then'), @("in $($drive)Users\first and more text", 'in \[path\] and more text')
)) { Assert-Text (ConvertTo-FactoryPrText $pair[0]) $pair[1] }
$report = ConvertTo-FactoryReportText "first@example.invalid $awsKey https://app.asana.com/0/1 in $users\site\a.php"
Assert-Text $report '[email] [redacted] [internal] in [path]'

Assert-Text (ConvertTo-FactoryPrText "in $($drive)work\tree\src\a.php" 240 "$($drive)work\tree") 'in src\\a.php'
$pem = '-----BEGIN ' + 'PRIVATE KEY-----'
Assert-Text (ConvertTo-FactoryPrParagraphs "Summary`n$pem`nabcdef") '(withheld: possible credential)'
Assert-Text (ConvertTo-FactoryPrText ('https:' + '//user:' + 'pass@example.test/')) '(withheld: possible credential)'

# Paragraphs keep lines and lists. Commands with a backtick stay one code span.
Assert-Text (ConvertTo-FactoryPrParagraphs "One`r`n`r`n`r`n- two`n* Fixes #3") "One`n`n- two`n- Fixes No. 3"
Assert-Description ((ConvertTo-FactoryPrParagraphs ((('[' * 500) + "`n") * 20)).Length -le 3020) 'A long summary is not bounded.'
Assert-Text (Format-FactoryPrCode 'echo `a`') '`` echo `a` ``'
Assert-Text (Get-FactoryPrTitle ([pscustomobject]@{ id = 'x'; title = "Fixes #5 for @octocat`nnow" })) 'Fixes No. 5 for @ octocat now'
Assert-Text (Get-FactoryPrTitle ([pscustomobject]@{ id = 'github:example/demo#5'; title = '' })) 'Factory task github:example/demo No. 5'
$title = Get-FactoryPrTitle ([pscustomobject]@{ id = 'x'; title = '#1 ' * 80 })
Assert-Description ($title.Length -le 240 -and $title.StartsWith('No. 1 No. 1') -and $title.EndsWith('...')) "A protected title has $($title.Length) characters."
foreach ($pad in 0, 1) {
    $title = Get-FactoryPrTitle ([pscustomobject]@{ id = 'x'; title = '#1 ' * 20 + 'a' * $pad + [char]::ConvertFromUtf32(0x1F600) * 80 })
    Assert-Description ($title.Length -in 239, 240 -and $title -notmatch '[\uD800-\uDBFF](?![\uDC00-\uDFFF])') 'A title cut left half of a character.'
}
Write-Output 'PR description text safety passed.'

$temp = [IO.Directory]::CreateTempSubdirectory('factory-pr-template-').FullName
function Invoke-TemplateGit([string[]]$Arguments) {
    $run = Invoke-FactoryNativeProcess git (@('-C', $temp) + $Arguments)
    if ($run.exitCode) { throw $run.output }
    return $run.stdout.Trim()
}
function Read-Template([System.Collections.IDictionary]$Files) {
    # Each case is one commit that holds only these files.
    $null = Invoke-TemplateGit @('rm', '-rfq', '--ignore-unmatch', '.')
    foreach ($path in $Files.Keys) {
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent (Join-Path $temp $path)))
        if ($Files[$path] -is [byte[]]) { [IO.File]::WriteAllBytes((Join-Path $temp $path), $Files[$path]) }
        else { [IO.File]::WriteAllText((Join-Path $temp $path), $Files[$path]) }
    }
    $null = Invoke-TemplateGit @('add', '-A')
    $null = Invoke-TemplateGit @('commit', '--allow-empty', '-qm', 'case')
    return Get-FactoryPrTemplate $temp (Invoke-TemplateGit @('rev-parse', 'HEAD'))
}
try {
    foreach ($arguments in @(@('init', '-q'), @('config', 'user.name', 'T'), @('config', 'user.email', 't@example.invalid'), @('config', 'core.autocrlf', 'false'), @('config', 'commit.gpgsign', 'false'))) {
        $null = Invoke-TemplateGit $arguments
    }
    $template = "## Description`r`n<!-- Say what changed. @team`r`n## Risks -->`r`n`r`n## How to test`r`n1. ...`r`n`r`n## Changelog entry`r`nCustom text, fixes #9`r`n`r`n``````md`r`n## Related issue`r`n```````r`n- [x] I tested this`r`n"
    $used = Read-Template @{ '.github/pull_request_template.md' = $template; '.github/PULL_REQUEST_TEMPLATE/other.md' = 'x'; 'README.md' = 'r' }
    Assert-Text $used.status 'used'
    $sections = [ordered]@{
        summary = @{ title = 'Summary'; text = 'SUM' }; verify = @{ title = 'How to verify'; text = 'STEPS' }
        risks = @{ title = 'Known risks'; text = 'RISK' }; issue = @{ title = 'Related issue'; text = 'ISSUE' }
    }
    $body = Join-FactoryPrTemplate $used.text $sections
    Assert-Text $body ("## Description`n`nSUM`n`n<!-- Say what changed. @ team`n## Risks -->`n`n## How to test`n`nSTEPS`n`n1. ...`n`n## Changelog entry`nCustom text, fixes No. 9`n`n" +
        "``````md`n## Related issue`n```````n- [ ] I tested this`n`n## Known risks`n`nRISK`n`n## Related issue`n`nISSUE")

    foreach ($case in @(
        @('missing', @{ 'README.md' = 'r' }), @('missing', @{ 'docs/pull_request_template.md' = " `n" }),
        @('used', @{ 'PULL_REQUEST_TEMPLATE.txt' = 'Plain' }), @('used', @{ 'docs/PULL_REQUEST_TEMPLATE/one.md' = 'One' }),
        @('used', @{ '.GitHub/Pull_Request_Template.MD' = 'Case' }), @('missing', @{ 'docs/guide/pull_request_template.md' = 'Too deep' }),
        @('ambiguous', @{ 'pull_request_template.md' = 'a'; '.github/pull_request_template.md' = 'b' }),
        @('ambiguous', @{ '.github/PULL_REQUEST_TEMPLATE/a.md' = 'a'; '.github/PULL_REQUEST_TEMPLATE/b.md' = 'b' }),
        @('malformed', @{ 'pull_request_template.md' = "## Summary`n<!-- open" }), @('malformed', @{ 'pull_request_template.md' = "``````text`nopen" }),
        @('malformed', @{ 'pull_request_template.md' = [byte[]](0x23, 0x20, 0xFF, 0xFE, 0x41) }),
        @('oversized', @{ 'pull_request_template.md' = 'a' * 16385 })
    )) {
        $result = Read-Template $case[1]
        Assert-Description ($result.status -ceq $case[0]) "Expected $($case[0]) for $($case[1].Keys -join ', '), got $($result.status)."
        Assert-Description (($result.status -eq 'used') -eq [bool]$result.text) 'A rejected template returned text.'
    }
    # A symbolic link can point outside the repository.
    $null = Invoke-TemplateGit @('rm', '-rfq', '.')
    $blob = Invoke-TemplateGit @('hash-object', '-w', '.git/HEAD')
    $null = Invoke-TemplateGit @('update-index', '--add', '--cacheinfo', "120000,$blob,pull_request_template.md")
    $null = Invoke-TemplateGit @('commit', '-qm', 'link')
    Assert-Text (Get-FactoryPrTemplate $temp (Invoke-TemplateGit @('rev-parse', 'HEAD'))).status 'malformed'

    # Without a readable base, the PR opens with the Factory layout.
    $unreadable = Get-FactoryPrTemplate $temp ('0' * 40)
    Assert-Description ($unreadable.status -ceq 'unreadable' -and -not $unreadable.text) 'A Git read error was not a fallback.'

    # One approved change with mixed checks, on a base without a template.
    $null = Read-Template @{ 'README.md' = 'r' }
    $base = Invoke-TemplateGit @('rev-parse', 'HEAD')
    $null = Invoke-TemplateGit @('commit', '--allow-empty', '-qm', 'Limit uploads, fixes #13')
    $commit = Invoke-TemplateGit @('rev-parse', 'HEAD')
    $task = [pscustomobject]@{
        id = 'github:example/demo#42'; url = 'https://github.com/example/demo/issues/42'; title = 'Upload limit'; commit = $commit; attempts = 1
        worktree = $temp; acceptanceCriteria = @(); source = [pscustomobject]@{ adapter = 'github'; id = 'example/demo#42' }
        security = [pscustomobject]@{ status = 'skipped'; summary = 'not configured for this repo'; commit = $commit; attempt = 1 }
        workerResult = [pscustomobject]@{ commit = $commit; notes = 'PRIVATE NOTES'; changedFiles = @('src/a.php', 'tests/ATest.php'); tests = @(
            [pscustomobject]@{ command = "php $temp/vendor/bin/phpunit"; status = 'passed'; summary = '3 tests' }
            [pscustomobject]@{ command = 'npm run e2e'; status = 'skipped'; summary = 'No browser' }
            [pscustomobject]@{ command = 'composer lint'; status = 'failed'; summary = 'Style, closes #8' }
            [pscustomobject]@{ command = 'scripts/security-check.ps1'; status = 'passed'; summary = 'clean' }) }
        review = [pscustomobject]@{ commit = $commit; summary = 'PRIVATE REVIEW'; riskNotes = @('PRIVATE RISK'); changedTests = @('tests/ATest.php')
            projectChecks = [pscustomobject]@{ commit = $commit; tests = @([pscustomobject]@{ command = 'GitHub CI'; status = 'skipped'; summary = 'Deferred.' }) }
            integrationPlan = [pscustomobject]@{ developmentBase = $base; developmentChecks = @('Integration tests') } }
    }
    $sparse = New-FactoryPrDescription $task 'example/demo' $temp $false
    $expected = @(
        '## Summary', '', 'Upload limit', '', 'Changed files (2): src/a.php, tests/ATest.php', '',
        '## Key behavior', '', '- Limit uploads, fixes No. 13', '',
        '## How to verify', '', '1. Run `php vendor/bin/phpunit` on the reviewed commit.', '   Expected: The command succeeds.',
        '2. Open the Checks tab of this PR.', '   Expected: `Integration tests`: successful for the latest commit.', '',
        '## Completed checks', '', "Results for commit $commit only. Later commits are not covered. Factory ran its own rows. The coding agent reported the worker rows.", '',
        '- Passed (worker): `php vendor/bin/phpunit`. 3 tests', '- Failed (worker): `composer lint`. Style, closes No. 8', '',
        '## Not verified', '', '- Skipped (Factory): `GitHub CI`. Deferred.', '- Skipped (worker): `npm run e2e`. No browser', '- Skipped (Factory): security check',
        '- Test execution unconfirmed for changed test files: tests/ATest.php.', '- GitHub checks: no result existed when this text was written.', '',
        '## Known risks', '', '- None recorded. That does not mean there are none.', '', '## Related issue', '', 'Related to #42', '',
        '---', 'Factory task: `github:example/demo#42`', "Reviewed commit: $commit", 'Source: https://github.com/example/demo/issues/42') -join "`n"
    Assert-Text ($sparse.body -replace '\n\n<!-- factory-pr-description sha256:[0-9a-f]{64} -->$', '') $expected
    Assert-Text $sparse.template 'missing'
    Assert-Description (Test-FactoryPrDescriptionUnedited ($sparse.body -replace "`n", "`r`n") $task.id) 'Line endings count as an edit.'
    Assert-Description (-not (Test-FactoryPrDescriptionUnedited ($sparse.body -replace 'Upload', 'File') $task.id)) 'An edit was not detected.'
    Assert-Description (-not (Test-FactoryPrDescriptionUnedited "$($sparse.body)`nNote" $task.id)) 'Appended text was not detected.'
    $legacy = "Factory task: $($task.id)`nWorker commit: $commit`nSource: $($task.url)"
    Assert-Description ((Test-FactoryPrDescriptionUnedited $legacy $task.id) -and -not (Test-FactoryPrDescriptionUnedited "$legacy`nNote" $task.id)) 'Earlier Factory text was not recognized.'

    # Text written for publication replaces the fallbacks. Its instructions stay separate from results.
    Set-FactoryProperty $task.workerResult 'prDescription' ([pscustomobject]@{
        summary = "Limits uploads.`n`nThanks @octocat"; behavior = @('Shows an error', 5); unverified = @('Safari'); risks = @('Old clients')
        verification = @([pscustomobject]@{ step = 'Upload 11 MB'; expected = 'An error appears' }, [pscustomobject]@{ step = 'No result given' }) })
    Set-FactoryProperty $task.review 'humanCall' ([pscustomobject]@{ required = $true; reason = 'PRIVATE REASON'; categories = @('security', 'invented') })
    $task.security = [pscustomobject]@{ status = 'failed'; summary = 'PRIVATE FINDING'; commit = $commit; attempt = 1 }
    $full = (New-FactoryPrDescription $task 'example/demo' $temp $true).body
    foreach ($part in @("Limits uploads.`n`nThanks @ octocat`n", "- Shows an error`n`n", "1. Upload 11 MB`n   Expected: An error appears`n2. Open the Checks", "- Safari`n", "- Old clients`n",
        "- The review requires a decision by an operator.`n", "- Failed (Factory): security check`n", "`nFixes #42`n")) {
        Assert-Description $full.Contains($part) "The description lost '$part'."
    }
    Assert-Description ($full -cnotmatch 'PRIVATE|invented|secrets, credentials|No result given' -and $sparse.body -cnotmatch 'PRIVATE') 'Private text reached the PR.'

    # A review sees what an approval publishes, without a result that does not exist yet.
    $seen = Get-FactoryPrReviewText $task $temp $base
    foreach ($name in 'Summary', 'Key behavior') { Assert-Description $full.Contains("## $name`n`n$($seen[$name])`n") "The review text of '$name' differs from the PR." }
    Assert-Description ($seen.Title -ceq 'Upload limit' -and $seen['How to verify'].StartsWith('1. Upload 11 MB') -and -not $seen.Contains('Related issue') -and
        ($seen.Values -join "`n") -cnotmatch 'PRIVATE|requires a decision' -and $task.review.humanCall.required) 'Wrong text for the review.'
    Assert-Description ($seen.Record.EndsWith("`nSource: https://github.com/example/demo/issues/42") -and $full.Contains("`n---`n$($seen.Record)`n`n<!--")) 'The review did not see the posted record.'

    # Acceptance criteria are public only when they come from a GitHub issue.
    $task.workerResult.prDescription = $null
    $task.acceptanceCriteria = @('The limit is 10 MB')
    foreach ($adapter in 'github', 'asana', '') {
        $task.source.adapter = $adapter
        $body = (New-FactoryPrDescription $task 'example/demo' $temp $false).body
        Assert-Description ($body.Contains('Check this requirement: The limit is 10 MB') -eq ($adapter -eq 'github') -and
            $body.Contains('requirements of its task') -eq ($adapter -ne 'github')) "Wrong verification steps for source '$adapter'."
    }
    # No redaction pattern knows every tracker, so only a GitHub issue becomes a source.
    foreach ($url in 'https://app.asana.com/0/12/34', 'https://example.com/browse/PROJ-1') {
        $task.url = $url
        $body = (New-FactoryPrDescription $task 'example/demo' $temp $false).body
        $record = (Get-FactoryPrReviewText $task $temp $base).Record
        Assert-Description ($body -cnotmatch 'asana|example\.com|PROJ-1|Source:' -and $record -cnotmatch 'Source:' -and $body.Contains("`n---`n$record`n`n<!--")) "A private source link reached the PR: $url"
    }
    $task.source.adapter = 'github'

    # A command with a hidden part cannot be repeated, so it is a result but not a step.
    $tests = $task.workerResult.tests
    foreach ($case in @(@('wp user get dev@example.invalid', 'wp user get [email]', $false), @('wp user list', 'wp user list', $true))) {
        $task.workerResult.tests = @([pscustomobject]@{ command = $case[0]; status = 'passed'; summary = 'ok' })
        $body = (New-FactoryPrDescription $task 'example/demo' $temp $false).body
        Assert-Description ($body.Contains("- Passed (worker): ``$($case[1])``. ok") -and $body.Contains("Run ``$($case[1])`` on the reviewed commit.") -eq $case[2]) "Wrong step for '$($case[0])'."
    }
    $task.workerResult.tests = $tests

    # Signature output from a user setting never becomes a commit subject.
    $signer = Join-Path $temp '.git/signer.sh'
    [IO.File]::WriteAllText($signer, "#!/bin/sh`necho 'gpg: Good signature from Jane Doe <jane@example.invalid>' >&2`n")
    if (-not $IsWindows) { [IO.File]::SetUnixFileMode($signer, 'UserRead,UserWrite,UserExecute') }
    $null = Invoke-TemplateGit @('config', 'gpg.program', $signer.Replace('\', '/'))
    $null = Invoke-TemplateGit @('config', 'log.showSignature', 'true')
    $object = (Invoke-TemplateGit @('cat-file', 'commit', $commit)) -replace '(?m)^(committer .*)$', "`$1`ngpgsig -----BEGIN PGP SIGNATURE-----`n `n iQ==`n -----END PGP SIGNATURE-----"
    [IO.File]::WriteAllText((Join-Path $temp '.git/signed'), "$object`n")
    $signed = Invoke-TemplateGit @('hash-object', '-t', 'commit', '-w', '.git/signed')
    $plain = Invoke-FactoryNativeProcess git @('-C', $temp, 'log', '-1', '--format=%s', $signed)
    Assert-Description ($plain.output -match 'Jane Doe') 'The fixture does not print a signature.'
    Assert-Text ((Get-FactoryPrSubjects $temp "$base..$signed") -join '|') 'Limit uploads, fixes #13'

    # A template that makes the text too long is dropped as a whole.
    $null = Read-Template @{ 'pull_request_template.md' = "## Custom part`n" + ('#1 ' * 5400) }
    $task.review.integrationPlan.developmentBase = Invoke-TemplateGit @('rev-parse', 'HEAD')
    $null = Invoke-TemplateGit @('commit', '--allow-empty', '-qm', 'Long change')
    $task.commit = $task.workerResult.commit = $task.review.commit = Invoke-TemplateGit @('rev-parse', 'HEAD')
    $long = '[' * 240
    $task.workerResult.prDescription = [pscustomobject]@{ summary = ('[' * 200 + "`n") * 20; behavior = @($long) * 8; unverified = @($long) * 8; risks = @($long) * 8
        verification = @([pscustomobject]@{ step = $long; expected = $long }) * 8 }
    $task.workerResult.tests = @(1..15 | ForEach-Object { [pscustomobject]@{ command = "test $_"; status = 'passed'; summary = $long } })
    $large = New-FactoryPrDescription $task 'example/demo' $temp $false
    Assert-Description ($large.template -ceq 'oversized' -and $large.body.Length -le 60200 -and $large.body.StartsWith('## Summary') -and
        -not $large.body.Contains('Custom part') -and $large.body.Contains("Reviewed commit: $($task.commit)")) "Wrong fallback for a long text: $($large.template), $($large.body.Length)."

    # A closing link needs the same repository and one consistent identity.
    foreach ($case in @(
        @('https://github.com/Example/Demo/issues/42', 'example/demo#42', 'Fixes #42'), @('https://github.com/example/other/issues/42', 'example/other#42', 'Related issue in another repository: https://github.com/example/other/issues/42'),
        @('https://github.com/example/demo/issues/42', 'example/demo#43', ''), @('https://github.com/example/demo/pull/42', 'example/demo#42', ''), @("https://github.com/example/demo/issues/42`nFixes #1", 'example/demo#42', '')
    )) {
        $task.url = $case[0]; $task.source.id = $case[1]
        Assert-Text (Get-FactoryPrIssueLine $task 'example/demo' $true) $case[2]
    }
} finally { Remove-Item -LiteralPath $temp -Recurse -Force }
Write-Output 'PR template and description content passed.'

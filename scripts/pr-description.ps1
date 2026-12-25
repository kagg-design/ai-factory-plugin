#requires -Version 7.6
# Pull request text for an approved change. Dot-source after factory-common.ps1
# and test-evidence.ps1. Task text, worker results and templates are untrusted,
# and everything returned here becomes public.

function Protect-FactoryPrReference {
    param([string]$Text, [switch]$KeepMentions)
    # GitHub turns these forms into issue links, closures and notifications.
    $url = '(?<!https?://\w[\w.-]*/[\w.~/%?=&:+@-]*)'
    $Text = [regex]::Replace($Text, '(?i)(?:https?://)?(?:www\.)?github\.com/[\w.-]+/[\w.-]+/(?:issues|pull|discussions)/(\d+)[^\s)\]>"''`]*', 'GitHub item $1')
    $Text = [regex]::Replace($Text, '(?i)\bGH-(?=\d)', 'GH No. ')
    $Text = [regex]::Replace($Text, "$url(?<=\w)#(?=\d)", ' No. ')
    $Text = [regex]::Replace($Text, "$url(?<!&(?=#\d+;))#(?=\d)", 'No. ')
    if ($KeepMentions) { return $Text }
    return [regex]::Replace($Text, "$url(?<![A-Za-z0-9])@(?=[A-Za-z0-9])", '@ ')
}

function Remove-FactoryPrPrivateText {
    param($Text, [int]$MaximumLength, [string]$Worktree = '')
    $value = Remove-FactoryAnsiSequences ([string]$Text)
    if ($value -match '-----BEGIN [A-Z ]*PRIVATE KEY|://[^\s/@]*:[^\s/@]+@|\b(?:glpat-|npm_|shpat_)[\w-]{16,}|hooks\.slack\.com/') {
        return '(withheld: possible credential)'
    }
    # Keep the joiners that emoji and several scripts need. Tag characters are invisible text.
    $value = $value -replace '(?:[\p{Cc}\p{Cf}-[\u200C\u200D]]|\uDB40[\uDC00-\uDC7F])+', ' '
    $value = [regex]::Replace($value, '(?i)([\w-]*(?:password|passwd|secret|token|api[_-]?key|private[_-]?key|credential)s?["'']?\s*[:=]\s*|--?(?:password|token|secret)\s+|\bAuthorization\s*:\s*\w+\s+|\bBearer\s+(?=[\w.~+/=-]{8}))(?:"[^"]*"|''[^'']*''|[^\s"'']+)', '$1[redacted]')
    if ($Worktree) {
        foreach ($root in @($Worktree.Replace('/', '\'), $Worktree.Replace('\', '/'))) {
            $value = [regex]::Replace($value, [regex]::Escape($root.TrimEnd('\', '/')) + '[\\/]', '', 'IgnoreCase')
        }
    }
    $value = ConvertTo-FactoryReportText $value $MaximumLength -KeepSitePaths
    # A cut inside a surrogate pair is not valid text.
    return $value -replace '[\uD800-\uDBFF](?![\uDC00-\uDFFF])', ''
}

function Format-FactoryPrCode {
    param([string]$Text, [string]$Context = $Text)
    # Mentions and references are inert in code. Closing words get no benefit of the doubt.
    if ($Context -match '(?i)\b(?:clos|fix|resolv)') { $Text = Protect-FactoryPrReference $Text -KeepMentions }
    $Text = $Text.Trim()
    if (-not $Text) { return '' }
    if (-not $Text.Contains('`')) { return '`{0}`' -f $Text }
    return '`` {0} ``' -f ($Text -replace '``+', "'")
}

function ConvertTo-FactoryPrText {
    param($Text, [int]$MaximumLength = 240, [string]$Worktree = '')
    # One line. Inline code stays readable, all other markup becomes plain text.
    $value = Remove-FactoryPrPrivateText $Text $MaximumLength $Worktree
    $parts = foreach ($part in [regex]::Split($value, '(`[^`]+`)')) {
        if ($part -match '^`[^`]+`$') { Format-FactoryPrCode $part.Trim('`') $value; continue }
        $part = Protect-FactoryPrReference ($part.Replace('`', "'").Replace('&#', '& #'))
        [regex]::Replace($part, '[\\<>&\[\]*_~|]', '\$0')
    }
    return (($parts -join '').Trim() -replace '^([#+=-])', '\$1') -replace '^(\d{1,9})([.)])', '$1\$2'
}

function ConvertTo-FactoryPrParagraphs {
    param([string]$Text, [string]$Worktree = '')
    # Check the whole text first: a key can span lines.
    if ((Remove-FactoryPrPrivateText $Text 40) -like '(withheld*') { return '(withheld: possible credential)' }
    $lines = foreach ($line in @($Text -split '\r\n|\r|\n' | Select-Object -First 20)) {
        if ($line -match '^\s*[-*]\s+(.+)$') { "- $(ConvertTo-FactoryPrText $Matches[1] 300 $Worktree)" }
        else { ConvertTo-FactoryPrText $line 600 $Worktree }
    }
    $result = (($lines -join "`n") -replace '\n{3,}', "`n`n").Trim()
    if ($result.Length -le 3000) { return $result }
    # Cut between lines, so no escape or code span is left open.
    return $result.Substring(0, $result.LastIndexOf("`n", 3000)).TrimEnd() + "`n`n(shortened)"
}

function Get-FactoryPrTitle {
    param($Task)
    $title = Protect-FactoryPrReference (Remove-FactoryPrPrivateText (Get-FactoryNestedValue $Task 'title') 240 ([string](Get-FactoryNestedValue $Task 'worktree')))
    if (-not $title -or $title -like '(withheld*') { $title = "Factory task $(Protect-FactoryPrReference ([string](Get-FactoryNestedValue $Task 'id')))" }
    if ($title.Length -le 240) { return $title }
    # Protection makes references longer, and GitHub rejects a long title.
    return ($title.Substring(0, 237) -replace '[\uD800-\uDBFF]\z', '').TrimEnd(' ', '.') + '...'
}

function Read-FactoryPrGit {
    param([string]$Directory, [string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess git (@('-C', $Directory, '--no-replace-objects') + $Arguments) -TimeoutSeconds 30
    if ($run.exitCode -ne 0) { throw 'Git could not read the reviewed base for the PR description.' }
    return [string]$run.stdout
}

function Get-FactoryPrSubjects {
    param([string]$Directory, [string]$Range)
    # A user setting can print signer names and addresses between the subjects.
    $text = Read-FactoryPrGit $Directory @('-c', 'log.showSignature=false', 'log', '--no-show-signature', '--reverse', '--format=%s', $Range, '--')
    return @($text -split '\r?\n' | Where-Object { $_ })
}

function Get-FactoryPrTemplate {
    param([string]$RepositoryRoot, [string]$BaseCommit)
    # The template is optional, so a read error must not block the PR.
    try { return Read-FactoryPrTemplate $RepositoryRoot $BaseCommit }
    catch { return [pscustomobject]@{ status = 'unreadable'; text = '' } }
}

function Read-FactoryPrTemplate {
    param([string]$RepositoryRoot, [string]$BaseCommit)
    # Only the reviewed base counts. The change under review cannot supply a template.
    # ls-tree has no case-insensitive pathspec, so open only the folders whose names match.
    $found = @(); $folders = @()
    do {
        $rows = (Read-FactoryPrGit $RepositoryRoot (@('ls-tree', '--full-tree', '-z', $BaseCommit, '--') + $folders)).Split([char]0)
        $folders = @()
        foreach ($row in $rows) {
            if ($row -cnotmatch '^(\d{6}) (\w+) ([0-9a-f]{40,64})\t((?s).+)$') { continue }
            $entry = [pscustomobject]@{ mode = $Matches[1]; id = $Matches[3]; path = $Matches[4] }
            if ($Matches[2] -cne 'tree') { $found += $entry }
            elseif ($entry.path -match '^(?:\.github|docs|(?:(?:\.github|docs)/)?pull_request_template)$') { $folders += "$($entry.path)/" }
        }
    } while ($folders.Count)
    # A default template wins over the optional directory of alternatives.
    $files = @($found | Where-Object { $_.path -match '^(?:(?:\.github|docs)/)?pull_request_template(?:\.(?:md|txt))?$' })
    if (-not $files.Count) { $files = @($found | Where-Object { $_.path -match '^(?:(?:\.github|docs)/)?pull_request_template/[^/]+\.(?:md|txt)$' }) }
    $result = [pscustomobject]@{ status = 'missing'; text = '' }
    if (-not $files.Count) { return $result }
    if ($files.Count -gt 1) { $result.status = 'ambiguous'; return $result }
    if ($files[0].mode -notin @('100644', '100755')) { $result.status = 'malformed'; return $result }
    if ([long](Read-FactoryPrGit $RepositoryRoot @('cat-file', '-s', $files[0].id)) -gt 16384) { $result.status = 'oversized'; return $result }
    $text = (Read-FactoryPrGit $RepositoryRoot @('cat-file', 'blob', $files[0].id)).TrimStart([char]0xFEFF) -replace '\r\n?', "`n"
    if (-not $text.Trim()) { return $result }
    # An invalid byte decodes to U+FFFD. An open block would swallow the added text.
    if ($text -match '[\uFFFD\p{Cc}-[\t\n]]' -or -not (Get-FactoryPrTemplateLines $text).closed) { $result.status = 'malformed'; return $result }
    # Nobody has completed the template's checklist yet.
    $result.text = (Protect-FactoryPrReference $text) -replace '(?m)^(\s*(?:[-*+]|\d+[.)])\s+\[)[xX](?=\])', '$1 '
    $result.status = 'used'
    return $result
}

function Get-FactoryPrTemplateLines {
    param([string]$Text)
    # Headings inside code fences and HTML comments are not sections.
    $fence = ''; $comment = $false
    $lines = foreach ($line in $Text.Split("`n")) {
        $heading = ''
        if ($fence) {
            if ($line -match '^\s{0,3}(`{3,}|~{3,})\s*$' -and $Matches[1].StartsWith($fence)) { $fence = '' }
        } else {
            $rest = $line
            if (-not $comment) {
                if ($line -match '^\s{0,3}(`{3,}|~{3,})') { $fence = $Matches[1]; $rest = '' }
                elseif ($line -match '^ {0,3}#{1,6}[ \t]+(.+?)[ \t]*#*[ \t]*$') { $heading = $Matches[1] }
            }
            while ($rest) {
                $at = $rest.IndexOf($(if ($comment) { '-->' } else { '<!--' }), [StringComparison]::Ordinal)
                if ($at -lt 0) { break }
                $rest = $rest.Substring($at + $(if ($comment) { 3 } else { 4 }))
                $comment = -not $comment
            }
        }
        [pscustomobject]@{ text = $line; heading = $heading }
    }
    return [pscustomobject]@{ lines = @($lines); closed = -not $fence -and -not $comment }
}

function Join-FactoryPrTemplate {
    param([string]$Template, [System.Collections.IDictionary]$Sections)
    # Add each section under its matching heading and keep everything else.
    $headings = [ordered]@{
        summary = '^((pr |pull request )?(description|summary|overview)|purpose|(proposed )?changes?|what( changed)?|what does this (pr|pull request|change) do)$'
        behavior = '^(key )?(behaviou?r|changes)$'
        verify = '^(how to (test|verify|review)( .*)?|(manual )?test(ing)?( (plan|instructions|steps|procedure))?|verification( steps)?|steps to (test|verify)|qa)$'
        checks = '^((automated |completed |observed )?(checks|tests)|test results|how (has|was|were) .*tested)$'
        unverified = '^(not (verified|tested)|un(verified|tested)( cases)?|known gaps)$'
        risks = '^(known |potential )?(risks?|side effects)( .*)?$'
        issue = '^(related |linked )?(issues?|tickets?)( (links?|numbers?|references?))?$'
    }
    $left = [Collections.Generic.List[string]]@($Sections.Keys)
    $output = foreach ($line in (Get-FactoryPrTemplateLines $Template).lines) {
        $line.text
        $name = (($line.heading -replace '<!--.*?-->', '').ToLowerInvariant() -replace '[^\p{L}\p{Nd}]+', ' ').Trim()
        $key = if ($name) { @($left | Where-Object { $headings.Contains($_) -and $name -match $headings[$_] }) | Select-Object -First 1 }
        if ($key) { ''; $Sections[$key].text; ''; $null = $left.Remove($key) }
    }
    $rest = foreach ($key in $left) { "## $($Sections[$key].title)`n`n$($Sections[$key].text)" }
    return ((@(($output -join "`n").Trim()) + @($rest)) -join "`n`n").Trim()
}

function Get-FactoryPrIssue {
    param($Task)
    # Trust the link only when the recorded identity and the URL name one issue.
    $source = Get-FactoryNestedValue $Task 'source'
    $url = [string](Get-FactoryNestedValue $Task 'url')
    if ($url -notmatch '\Ahttps://github\.com/([a-z0-9][a-z0-9-]*/[a-z0-9_.-]+)/issues/([1-9][0-9]{0,14})\z') { return }
    $repository = $Matches[1]; $number = $Matches[2]
    if ($null -ne $source -and ([string](Get-FactoryNestedValue $source 'adapter') -ne 'github' -or
        [string](Get-FactoryNestedValue $source 'id') -ne "$repository#$number")) { return }
    return [pscustomobject]@{ repository = $repository; number = $number; url = $url }
}

function Get-FactoryPrIssueLine {
    param($Task, [string]$Slug, [bool]$MayClose)
    $issue = Get-FactoryPrIssue $Task
    if (-not $issue) { return '' }
    if ($issue.repository -ne $Slug) { return "Related issue in another repository: $($issue.url)" }
    return "$(if ($MayClose) { 'Fixes' } else { 'Related to' }) #$($issue.number)"
}

function Get-FactoryPrRecord {
    param($Task)
    # The ID can look like an issue reference, so it stays in code. Another tracker's
    # address can name a customer or an internal system, so only a GitHub issue is a source.
    $record = "Factory task: $(Format-FactoryPrCode ([string]$Task.id))`nReviewed commit: $($Task.commit)"
    $issue = Get-FactoryPrIssue $Task
    if ($issue) { $record += "`nSource: $($issue.url)" }
    return $record
}

function Get-FactoryPrItems {
    param($Source, [string]$Name, [string]$Worktree)
    $items = @(@(Get-FactoryNestedValue $Source $Name @()) | Where-Object { $_ -is [string] -and $_.Trim() })
    foreach ($item in @($items | Select-Object -First 8)) { "- $(ConvertTo-FactoryPrText $item 240 $Worktree)" }
    if ($items.Count -gt 8) { "- $($items.Count - 8) more not listed." }
}

function Get-FactoryPrCheckRows {
    param($Task, [string]$Worktree)
    # A worker row stays a worker's report. Factory's own runs come first.
    $review = Get-FactoryNestedValue $Task 'review'
    $commit = [string](Get-FactoryNestedValue $Task 'commit')
    $evidence = Get-FactoryCheckEvidence -Task $Task -Tests @(Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'workerResult') 'tests' @())
    $local = Get-FactoryNestedValue $review 'projectChecks'
    $native = if ([string](Get-FactoryNestedValue $local 'commit') -ceq $commit) { @(Get-FactoryNestedValue $local 'tests' @()) } else { @() }
    $seen = @{}
    foreach ($entry in @(@($native | ForEach-Object { @{ by = 'Factory'; row = $_ } }) + @($evidence.checks | ForEach-Object { @{ by = 'worker'; row = $_ } }))) {
        $status = [string](Get-FactoryNestedValue $entry.row 'status')
        # Exit zero of a wrapped security script is no pass. See the recorded outcome below.
        if ($status -eq 'passed' -and (Test-FactorySecurityCheckMention $entry.row)) { continue }
        $command = Remove-FactoryPrPrivateText (Get-FactoryNestedValue $entry.row 'command' (Get-FactoryNestedValue $entry.row 'name' 'Unnamed check')) 200 $Worktree
        if ($seen.ContainsKey("$status|$command")) { continue }
        $seen["$status|$command"] = $true
        $label = switch ($status) { 'passed' { 'Passed' } 'skipped' { 'Skipped' } 'failed' { 'Failed' } default { 'No clear result' } }
        $summary = ConvertTo-FactoryPrText (Get-FactoryNestedValue $entry.row 'summary') 160 $Worktree
        [pscustomobject]@{
            done = $status -in @('passed', 'failed'); passed = $status -eq 'passed'; command = $command
            text = "- $label ($($entry.by)): $(Format-FactoryPrCode $command "$command $summary")$(if ($summary) { ". $summary" })"
        }
    }
    # The scanner summary can describe a weakness, so only the outcome is public.
    $security = $evidence.security
    $current = $security.scope -eq 'current' -and $security.status -in @('passed', 'failed')
    $text = if ($current) { "- $(if ($security.status -eq 'passed') { 'Passed' } else { 'Failed' }) (Factory): security check" }
        elseif ($security.scope -eq 'current') { '- Skipped (Factory): security check' }
        else { '- Security check: Factory recorded no result for this commit.' }
    [pscustomobject]@{ done = $current; passed = $false; command = ''; text = $text }
}

function Get-FactoryPrVerification {
    param($Task, $Published, [object[]]$Rows, [string]$Worktree)
    # Steps for a person. Nothing here says that a step was done.
    $steps = @(foreach ($item in @(Get-FactoryNestedValue $Published 'verification' @())) {
        $step = Get-FactoryNestedValue $item 'step'; $expected = Get-FactoryNestedValue $item 'expected'
        if ($step -is [string] -and $expected -is [string]) { , @((ConvertTo-FactoryPrText $step 240 $Worktree), (ConvertTo-FactoryPrText $expected 240 $Worktree)) }
    })
    if (-not $steps.Count) {
        $criteria = @(@(Get-FactoryNestedValue $Task 'acceptanceCriteria' @()) | Where-Object { $_ -is [string] -and $_.Trim() })
        # Criteria from a private tracker or the orchestrator were not written for publication.
        $steps = @(if ([string](Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'source') 'adapter') -eq 'github') {
            foreach ($item in $criteria) { , @("Check this requirement: $(ConvertTo-FactoryPrText $item 240 $Worktree)", 'The change meets the requirement.') }
        } elseif ($criteria.Count) { , @('Compare the change with the requirements of its task.', 'The change meets them.') })
        $steps += @(foreach ($row in @($Rows | Where-Object { $_.passed -and $_.command -notmatch '^git diff|^\(withheld|\[(path|redacted|internal|email)\]|\.\.\.$' } | Select-Object -First 3)) {
            , @("Run $(Format-FactoryPrCode $row.command) on the reviewed commit.", 'The command succeeds.')
        })
        if (-not $steps.Count) { $steps = @(, @('Compare the changed files with the summary.', 'The diff contains only the described change.')) }
    }
    $names = @(@(Get-FactoryNestedValue (Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'review') 'integrationPlan') 'developmentChecks' @()) | Select-Object -First 5 |
        ForEach-Object { Format-FactoryPrCode (Remove-FactoryPrPrivateText $_ 100) })
    $steps = @($steps | Select-Object -First 8) + @(, @('Open the Checks tab of this PR.', "$(if ($names.Count) { $names -join ', ' } else { 'Every check the team requires' }): successful for the latest commit."))
    $number = 0
    return @(foreach ($step in $steps) { $number++; "$number. $($step[0])`n   Expected: $($step[1])" }) -join "`n"
}

function Get-FactoryPrSections {
    param($Task, [string]$Worktree, [string[]]$Subjects, [string]$IssueLine)
    $commit = [string](Get-FactoryNestedValue $Task 'commit')
    $result = Get-FactoryNestedValue $Task 'workerResult'
    # Written for publication and shown to the reviewer. Notes and review text are not.
    $published = Get-FactoryNestedValue $result 'prDescription'
    $rows = @(Get-FactoryPrCheckRows $Task $Worktree)
    $files = @(Get-FactoryNestedValue $result 'changedFiles' @())
    $summary = ConvertTo-FactoryPrParagraphs ([string](Get-FactoryNestedValue $published 'summary')) $Worktree
    if (-not $summary) { $summary = ConvertTo-FactoryPrText (Get-FactoryPrTitle $Task) }
    if ($files.Count) { $summary += "`n`nChanged files ($($files.Count)): $(ConvertTo-FactoryPrText (Get-FactoryPathSummary $files) 400)" }
    $behavior = @(Get-FactoryPrItems $published 'behavior' $Worktree)
    if (-not $behavior.Count) { $behavior = @(Get-FactoryPrItems ([pscustomobject]@{ list = $Subjects }) 'list' $Worktree) }
    $done = @($rows | Where-Object done | ForEach-Object text)
    if (-not $done.Count) { $done = @('- No completed check is recorded for this commit.') }
    $open = @($rows | Where-Object { -not $_.done } | ForEach-Object text | Select-Object -First 15)
    # Ignore later PR observations, so a retry for one commit gives the same text.
    $before = $Task.PSObject.Copy(); $before.PSObject.Properties.Remove('pr')
    $gap = Get-FactoryTestGap (Get-FactoryTestEvidence $before)
    if ($gap) { $open += "- $(ConvertTo-FactoryPrText $gap 600)" }
    $open += '- GitHub checks: no result existed when this text was written.'
    $risks = @(Get-FactoryPrItems $published 'risks' $Worktree)
    # The category can point at a weakness, so only the need for a decision is public.
    if ((Get-FactoryNestedValue (Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'review') 'humanCall') 'required' $false) -eq $true) {
        $risks += '- The review requires a decision by an operator.'
    }
    if (-not $risks.Count) { $risks = @('- None recorded. That does not mean there are none.') }
    $sections = [ordered]@{
        summary = @{ title = 'Summary'; text = $summary }
        behavior = @{ title = 'Key behavior'; text = $behavior -join "`n" }
        verify = @{ title = 'How to verify'; text = Get-FactoryPrVerification $Task $published $rows $Worktree }
        checks = @{ title = 'Completed checks'; text = "Results for commit $commit only. Later commits are not covered. Factory ran its own rows. The coding agent reported the worker rows.`n`n" + (@($done | Select-Object -First 15) -join "`n") }
        unverified = @{ title = 'Not verified'; text = @($open + @(Get-FactoryPrItems $published 'unverified' $Worktree)) -join "`n" }
        risks = @{ title = 'Known risks'; text = $risks -join "`n" }
        issue = @{ title = 'Related issue'; text = $IssueLine }
    }
    foreach ($key in @($sections.Keys)) { if (-not $sections[$key].text) { $sections.Remove($key) } }
    return $sections
}

function Get-FactoryPrBodyHash {
    param([string]$Text)
    return Get-FactoryTextSha256 (($Text -replace '\r\n?', "`n").TrimEnd())
}

function Get-FactoryPrReviewText {
    param($Task, [string]$Worktree, [string]$BaseCommit)
    # The text that an approval publishes. Results of the review itself do not exist
    # yet. The issue section repeats the source, and the template is in the base.
    $draft = $Task.PSObject.Copy()
    Set-FactoryProperty $draft 'review' $null
    $text = [ordered]@{ Title = Get-FactoryPrTitle $draft }
    $sections = Get-FactoryPrSections $draft $Worktree (Get-FactoryPrSubjects $Worktree "$BaseCommit..$($Task.commit)") ''
    foreach ($section in $sections.Values) { $text[$section.title] = $section.text }
    $text.Record = Get-FactoryPrRecord $draft
    return $text
}

function New-FactoryPrDescription {
    param($Task, [string]$Slug, [string]$RepositoryRoot, [bool]$MayClose)
    $worktree = [string](Get-FactoryNestedValue $Task 'worktree')
    $commit = [string]$Task.commit
    $base = [string]$Task.review.integrationPlan.developmentBase
    $sections = Get-FactoryPrSections $Task $worktree (Get-FactoryPrSubjects $RepositoryRoot "$base..$commit") (Get-FactoryPrIssueLine $Task $Slug $MayClose)
    $template = Get-FactoryPrTemplate $RepositoryRoot $base
    $record = "---`n$(Get-FactoryPrRecord $Task)"
    $text = "$(Join-FactoryPrTemplate $template.text $sections)`n`n$record"
    if ($text.Length -gt 60000) {
        $template.status = 'oversized'
        $text = "$(Join-FactoryPrTemplate '' $sections)`n`n$record"
    }
    # The hash covers the text above it. Any later edit makes it differ.
    return [pscustomobject]@{
        title = Get-FactoryPrTitle $Task; template = $template.status
        body = "$text`n`n<!-- factory-pr-description sha256:$(Get-FactoryPrBodyHash $text) -->"
    }
}

function Test-FactoryPrDescriptionUnedited {
    param([string]$Body, [string]$TaskId)
    $text = ($Body -replace '\r\n?', "`n").TrimEnd()
    if ($text -cmatch '(?s)\A(.*)\n\n<!-- factory-pr-description sha256:([0-9a-f]{64}) -->\z') {
        return (Get-FactoryPrBodyHash $Matches[1]) -ceq $Matches[2]
    }
    # The three lines that earlier Factory releases wrote.
    return $text -cmatch "\AFactory task: $([regex]::Escape($TaskId))\nWorker commit: [0-9a-f]{40}\nSource:[^\n]*\z"
}

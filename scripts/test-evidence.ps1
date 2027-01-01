#requires -Version 7.6
# Evidence that changed tests ran. Dot-source after factory-common.ps1.
# A green job proves that the job ran. Only a matching JUnit record names a test.

function ConvertTo-FactoryEvidenceText {
    param([AllowNull()][string]$Value, [int]$MaximumLength = 300)
    # Job names, links and errors come from GitHub or from code under test.
    $text = ((Remove-FactoryAnsiSequences $Value) -replace '(?:[\p{Cc}\p{Cf}]|\uDB40[\uDC00-\uDC7F])+', ' ').Trim()
    if ($text.Length -gt $MaximumLength) { return $text.Substring(0, $MaximumLength - 3) + '...' }
    return $text
}

function Get-FactoryChangeGroup {
    param([string]$Path)

    $pathText = $Path.Replace('\', '/')
    if ($pathText -match '(?i)(^|/)(fixtures|__snapshots__)/|\.snap$') { return 'fixtures' }
    if ($pathText -match '(?i)(^|/)(tests?|__tests__)/|Test\.php$|\.(test|spec)\.[^/]+$') { return 'tests' }
    if ($pathText -match '(?i)(^|/)docs/|\.md$') { return 'docs' }
    return 'other'
}

function Read-FactoryTestGitPaths {
    param([string]$Worktree, [string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess git (@('-C', $Worktree) + $Arguments) -TimeoutSeconds 30
    if ($run.exitCode -ne 0) { throw 'Could not read the reviewed test paths.' }
    return @(([string]$run.stdout).Split([char]0) | Where-Object { $_ })
}

function Test-FactoryTestFileName {
    param([string]$Path)
    # A file under tests/ is a test only by its name. Bootstrap files, base
    # classes and data never appear in a JUnit report.
    $name = $Path.Replace('\', '/').Split('/')[-1]
    # Jest's setup file. PHPUnit's SetupTest.php is a test, so case matters.
    if ($name -cmatch '^setupTests\.[cm]?[jt]sx?$') { return $false }
    if ($name -match '^test[-_](helpers?|utils?|bootstrap|setup|case)\.\w+$|\.(md|txt|json|ya?ml|xml|dist|neon|csv|html?|sql|lock)$') { return $false }
    return $name -cmatch '^test[-_].+\.\w+$|(^|[-_.])tests?\.\w+$|Tests?\.\w+$|[.-](spec|cy|e2e)\.\w+$|(Spec|Cest|Cept)\.\w+$|\.phpt$' -or
        ($Path -match '(^|/)__tests__/' -and $name -match '\.[cm]?[jt]sx?$')
}

function Test-FactoryCiConfigPath {
    param([string]$Path)
    # Files that decide which jobs run and what a result report contains.
    return $Path -match '(?i)^\.github/(workflows|actions)/|^(\.circleci|\.buildkite)/|^(\.travis\.yml|Jenkinsfile)$' -or
        $Path -match '(?i)(^|/)(phpunit[^/]*\.xml(\.dist)?|codeception(\.dist)?\.ya?ml|(jest|vitest|playwright|cypress|karma)\.(config|conf)\.([cm]?[jt]s|json))$' -or
        $Path -match '(?i)(^|/)tests?/([^/]+/)*(bootstrap[^/]*|Pest)\.php$'
}

function Get-FactoryTestChanges {
    param([string]$Worktree, [string]$Range)
    # A rename counts as an added file and a deleted one.
    $fields = @(Read-FactoryTestGitPaths $Worktree @('diff', '--name-status', '-z', '--no-renames', '--no-ext-diff', '--no-textconv', $Range, '--'))
    $tests = @(); $support = @(); $ciConfig = @()
    for ($i = 0; $i + 1 -lt $fields.Count; $i += 2) {
        $path = $fields[$i + 1]
        if (Test-FactoryCiConfigPath $path) { $ciConfig += $path }
        # Deleted tests cannot run.
        if ($fields[$i] -ceq 'D' -or (Get-FactoryChangeGroup $path) -ne 'tests') { continue }
        if (Test-FactoryTestFileName $path) { $tests += $path }
        elseif ($path -match '(?i)(^|/)(tests?|__tests__)/') { $support += $path }
    }
    return [pscustomobject]@{ tests = $tests; support = $support; ciConfig = $ciConfig }
}

function Resolve-FactoryTestResultPath {
    param([string]$File, [Collections.Generic.HashSet[string]]$Tracked, [string]$Root, [string]$RepositoryName)
    # Reports hold absolute runner paths. Pest appends "::test name".
    $path = ($File -replace '::.*$', '').Replace('\', '/')
    # Drop a known checkout root, so a "vendor" directory above it has no meaning.
    $base = $Root.Replace('\', '/').TrimEnd('/') + '/'
    if ($Root -and $path.StartsWith($base, $(if ($IsWindows) { 'OrdinalIgnoreCase' } else { 'Ordinal' }))) {
        $path = $path.Substring($base.Length)
    } elseif ($RepositoryName) {
        # GitHub runners check out into work/<repository>/<repository>, hosted
        # Windows runners into D:\a\<repository>\<repository>.
        $name = [regex]::Escape($RepositoryName)
        $path = $path -replace "^(?:[A-Za-z]:/a|(?:.*?/)?(?:_?work|__w))/$name/$name/", ''
    }
    $parts = @($path.Split('/') | Where-Object { $_ -and $_ -ne '.' })
    for ($start = 0; $start -lt $parts.Count; $start++) {
        # The longest tracked suffix wins, so packages/a/tests/X never proves tests/X.
        $candidate = $parts[$start..($parts.Count - 1)] -join '/'
        if ($Tracked.Contains($candidate)) { return $candidate }
        # An installed dependency can contain a file with the same relative path.
        if ($parts[$start] -in @('vendor', 'node_modules')) { return '' }
    }
    return ''
}

function Read-FactoryTestResults {
    param([string]$Directory, [string]$Worktree, [string]$Commit, [string[]]$Tests, [string]$Source, [string]$RepositoryName = '')
    $files = @(Get-ChildItem -LiteralPath $Directory -Recurse -File -Filter '*.xml' | Sort-Object FullName)
    if ($files.Count -eq 0 -or $Tests.Count -eq 0) { return @() }
    if ($files.Count -gt 50) { throw 'More than 50 test result files were reported.' }
    $tracked = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($path in (Read-FactoryTestGitPaths $Worktree @('ls-tree', '-r', '--name-only', '-z', $Commit))) { $null = $tracked.Add($path) }
    $rows = [ordered]@{}
    # Reports come from code under test, so external entities stay disabled.
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersInDocument = 20MB
    foreach ($file in $files) {
        $document = [Xml.XmlDocument]::new()
        $document.XmlResolver = $null
        $reader = [Xml.XmlReader]::Create($file.FullName, $settings)
        try { $document.Load($reader) } finally { $reader.Dispose() }
        foreach ($case in $document.SelectNodes('//testcase')) {
            $origin = $case.SelectSingleNode('ancestor-or-self::*[@file][1]')
            if ($null -eq $origin) { continue }
            $path = Resolve-FactoryTestResultPath $origin.GetAttribute('file') $tracked $(if ($Source -eq 'local') { $Worktree }) $RepositoryName
            if (-not $path -or $Tests -cnotcontains $path) { continue }
            if (-not $rows.Contains($path)) {
                $rows[$path] = [pscustomobject]@{ path = $path; status = ''; source = $Source; passed = 0; failed = 0; skipped = 0 }
            }
            $outcome = if ($case.SelectSingleNode('failure|error')) { 'failed' }
                elseif ($case.SelectSingleNode('skipped')) { 'skipped' } else { 'passed' }
            $rows[$path].$outcome++
        }
    }
    foreach ($row in $rows.Values) {
        $row.status = if ($row.failed) { 'failed' } elseif ($row.passed) { 'passed' } else { 'skipped' }
    }
    return @($rows.Values)
}

function Get-FactoryTestEvidence {
    param($Task)
    # Everything binds to the reviewed commit. Rework clears the review, and an
    # observation of another commit or PR head never carries over.
    $commit = [string](Get-FactoryNestedValue $Task 'commit')
    $review = Get-FactoryNestedValue $Task 'review'
    $reviewed = $commit -and [string](Get-FactoryNestedValue $review 'commit') -ceq $commit
    $pr = Get-FactoryNestedValue $Task 'pr'
    $checks = Get-FactoryNestedValue $pr 'checks'
    $current = $reviewed -and [string](Get-FactoryNestedValue $checks 'commit') -ceq $commit -and
        [string](Get-FactoryNestedValue $pr 'commit') -ceq $commit
    $ci = if ($current) { Get-FactoryNestedValue $checks 'evidence' } else { $null }
    if ([string](Get-FactoryNestedValue $ci 'commit') -cne $commit) { $ci = $null }
    $local = if ($reviewed) { Get-FactoryNestedValue $review 'projectChecks' } else { $null }
    if ([string](Get-FactoryNestedValue $local 'commit') -cne $commit) { $local = $null }
    $records = @(Get-FactoryNestedValue $local 'testResults' @()) + @(Get-FactoryNestedValue $ci 'testResults' @())
    $tests = @(foreach ($path in @(if ($reviewed) { Get-FactoryNestedValue $review 'changedTests' @() })) {
        $results = @($records | Where-Object { [string]$_.path -ceq $path })
        [pscustomobject]@{
            path = [string]$path; results = $results
            executed = @($results | Where-Object { $_.status -in @('passed', 'failed') }).Count -gt 0
        }
    })
    $unconfirmed = @($tests | Where-Object { -not $_.executed } | ForEach-Object path)
    return [pscustomobject]@{
        # Reviews recorded before this field existed stay readable.
        recorded = [bool]($reviewed -and $null -ne $review.PSObject.Properties['changedTests'])
        staleChecks = [bool]($null -ne $checks -and -not $current)
        observed = $null -ne $ci
        jobs = @(Get-FactoryNestedValue $ci 'jobs' @())
        mergeCommit = [string](Get-FactoryNestedValue $ci 'mergeCommit')
        warning = [string](Get-FactoryNestedValue $ci 'warning')
        localWarning = [string](Get-FactoryNestedValue $local 'testResultsWarning')
        tests = $tests
        support = @(if ($reviewed) { Get-FactoryNestedValue $review 'changedTestSupport' @() })
        ciConfig = @(if ($reviewed) { Get-FactoryNestedValue $review 'changedCiConfig' @() })
        unconfirmed = $unconfirmed
        # Runs that could still upload a configured report when CI was read.
        pendingRuns = @(if ($unconfirmed.Count) { Get-FactoryNestedValue $ci 'pendingRuns' @() })
        observedAt = [string](Get-FactoryNestedValue $ci 'observedAt' (Get-FactoryNestedValue $checks 'observedAt'))
    }
}

function Get-FactoryPendingRunText {
    param($Evidence)
    # A snapshot: the run may have completed since, and nothing reads it again.
    $when = if ($Evidence.observedAt) { "at $($Evidence.observedAt)" } else { 'when CI was read' }
    return "CI test results pending: run $($Evidence.pendingRuns -join ', ') was in progress $when."
}

function Get-FactoryPathSummary {
    param([string[]]$Paths)
    $names = @($Paths | Select-Object -First 3) -join ', '
    if ($Paths.Count -gt 3) { $names += " and $($Paths.Count - 3) more" }
    return $names
}

function Get-FactoryTestGap {
    param($Evidence)
    # Handoff sentences about changed tests without a result or with failures,
    # pending CI runs and changed CI configuration. Empty when none applies.
    $parts = @()
    foreach ($group in @(
        [pscustomobject]@{ text = 'Test execution unconfirmed'; paths = @($Evidence.unconfirmed) },
        [pscustomobject]@{ text = 'A result report contains failures'; paths = @($Evidence.tests |
            Where-Object { @($_.results | Where-Object status -eq 'failed').Count } | ForEach-Object path) }
    )) {
        if (-not $group.paths.Count) { continue }
        $parts += "$($group.text) for changed test files: $(Get-FactoryPathSummary $group.paths)."
    }
    if ($Evidence.pendingRuns.Count) { $parts += Get-FactoryPendingRunText $Evidence }
    if ($Evidence.ciConfig.Count) {
        $parts += "CI configuration changed in this diff: $(Get-FactoryPathSummary $Evidence.ciConfig). Job names and test results come from the changed code."
    }
    return $parts -join ' '
}

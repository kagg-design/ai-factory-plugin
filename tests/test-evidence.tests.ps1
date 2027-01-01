#requires -Version 7.6
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/test-evidence.ps1')
function Assert-Evidence([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Invoke-EvidenceGit([string[]]$Arguments) {
    $run = Invoke-FactoryNativeProcess git (@('-C', $repo) + $Arguments)
    if ($run.exitCode) { throw $run.output }
    return $run.stdout.Trim()
}
function Add-EvidenceFile([string]$Path, [string]$Text) {
    $target = Join-Path $repo $Path
    $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $target))
    [IO.File]::WriteAllText($target, $Text)
}

$temp = [IO.Directory]::CreateTempSubdirectory('factory-test-evidence-').FullName
try {
    $repo = [IO.Directory]::CreateDirectory((Join-Path $temp 'repo')).FullName
    $results = [IO.Directory]::CreateDirectory((Join-Path $temp 'results/nested')).FullName
    $null = Invoke-EvidenceGit @('init', '-q', '-b', 'main')
    $null = Invoke-EvidenceGit @('config', 'user.name', 'Evidence test')
    $null = Invoke-EvidenceGit @('config', 'user.email', 'evidence@example.test')
    Add-EvidenceFile 'tests/RemovedTest.php' 'removed'
    Add-EvidenceFile 'tests/UntouchedTest.php' 'untouched'
    Add-EvidenceFile 'tests/OldNameTest.php' 'renamed without changes'
    Add-EvidenceFile '.github/workflows/old.yml' 'on: push'
    $null = Invoke-EvidenceGit @('add', '.')
    $null = Invoke-EvidenceGit @('commit', '-qm', 'base')
    $base = Invoke-EvidenceGit @('rev-parse', 'HEAD')
    [IO.File]::Delete((Join-Path $repo 'tests/RemovedTest.php'))
    [IO.File]::Delete((Join-Path $repo '.github/workflows/old.yml'))
    [IO.File]::Move((Join-Path $repo 'tests/OldNameTest.php'), (Join-Path $repo 'tests/NewNameTest.php'))
    $media = 'tests/integration/MediaLibraryAttachmentTest.php'
    foreach ($path in @($media, 'tests/FooTest.php', 'packages/a/tests/FooTest.php', 'tests/SkippedTest.php',
        "tests/$([char]0x0416)Test.php", 'tests/fixtures/case.json', 'src/Media.php', 'src/latest.php', 'docs/guide.md',
        'tests/bootstrap.php', 'tests/TestCase.php', 'tests/README.md', 'tests/Feature/UploadTest.php')) { Add-EvidenceFile $path $path }
    $null = Invoke-EvidenceGit @('add', '-A')
    $null = Invoke-EvidenceGit @('commit', '-qm', 'change')
    $commit = Invoke-EvidenceGit @('rev-parse', 'HEAD')

    $changes = Get-FactoryTestChanges $repo "$base..$commit"
    $tests = $changes.tests
    Assert-Evidence ($tests.Count -eq 7 -and $tests -ccontains 'tests/NewNameTest.php' -and $tests -ccontains $media -and $tests -ccontains "tests/$([char]0x0416)Test.php") "Wrong changed tests: $tests"
    Assert-Evidence (-not @($tests -match 'Removed|Untouched|OldName|fixtures|src/').Count) 'Deleted, unchanged or non-test paths were listed.'
    Assert-Evidence ((Get-FactoryTestChanges $repo "$commit..$commit").tests.Count -eq 0) 'An empty diff listed tests.'
    Assert-Evidence (($changes.support -join ' ') -ceq 'tests/README.md tests/TestCase.php tests/bootstrap.php') "Wrong support files: $($changes.support)"
    Assert-Evidence (($changes.ciConfig -join ' ') -ceq '.github/workflows/old.yml tests/bootstrap.php') "Wrong CI configuration: $($changes.ciConfig)"
    foreach ($name in @('tests/test-media.php', 'tests/test-setup-wizard.php', 'tests/SetupTest.php', 'tests/setupTest.js', 'src/media.spec.js', 'web/__tests__/media.jsx', 'pkg/media_test.go', 'tests/MediaCest.php', 'tests/media.tests.ps1')) {
        Assert-Evidence (Test-FactoryTestFileName $name) "$name was not recognized as a test."
    }
    foreach ($name in @('tests/test-helpers.php', 'tests/test-plan.md', 'tests/Pest.php', 'tests/data.test.json', 'src/latest.php', 'tests/setupTests.js', 'tests/setupTests.ts')) {
        Assert-Evidence (-not (Test-FactoryTestFileName $name)) "$name was taken for a test."
    }
    foreach ($name in @('phpunit.xml.dist', 'phpunit.integration.xml', 'jest.config.js', '.github/actions/setup/action.yml', 'tests/Pest.php')) {
        Assert-Evidence (Test-FactoryCiConfigPath $name) "$name was not recognized as CI configuration."
    }
    Assert-Evidence (-not (Test-FactoryCiConfigPath 'src/config.js') -and -not (Test-FactoryCiConfigPath '.github/CODEOWNERS')) 'Ordinary files were taken for CI configuration.'
    Assert-Evidence (@(Read-FactoryTestResults $results $repo $commit $tests 'ci').Count -eq 0) 'No report produced evidence.'

    [IO.File]::WriteAllText((Join-Path $results 'junit.xml'), @"
<?xml version="1.0" encoding="UTF-8"?>
<testsuites><testsuite name="integration">
  <testsuite name="Media" file="/home/runner/work/demo/demo/$media">
    <testcase name="test_attach"/><testcase name="test_detach"><skipped/></testcase>
  </testsuite>
  <testcase name="a" file="C:\work\demo\packages\a\tests\FooTest.php"/>
  <testcase name="b" file="/work/demo/vendor/acme/lib/tests/FooTest.php"/>
  <testcase name="c" file="tests/SkippedTest.php::it waits"><skipped/></testcase>
  <testcase name="d" file="/work/demo/tests/UntouchedTest.php"/>
  <testcase name="tests/FooTest.php" classname="FooTest"/>
</testsuite></testsuites>
"@)
    $rows = @(Read-FactoryTestResults (Join-Path $temp 'results') $repo $commit $tests 'ci')
    $byPath = @{}; foreach ($row in $rows) { $byPath[$row.path] = $row }
    Assert-Evidence ($rows.Count -eq 3) "Unexpected evidence: $($rows | ConvertTo-Json -Compress)"
    Assert-Evidence ($byPath[$media].status -eq 'passed' -and $byPath[$media].passed -eq 1 -and $byPath[$media].skipped -eq 1) 'Lost the matching result.'
    Assert-Evidence ($byPath['packages/a/tests/FooTest.php'].status -eq 'passed' -and -not $byPath.ContainsKey('tests/FooTest.php')) 'A similar path proved another test.'
    Assert-Evidence ($byPath['tests/SkippedTest.php'].status -eq 'skipped') 'A skipped test was reported as executed.'

    $esc = [string][char]27
    Assert-Evidence ((ConvertTo-FactoryEvidenceText "a$esc[31mb$([char]0x9b)$([char]0x202e)c`r`nd") -ceq 'ab c d' -and
        (ConvertTo-FactoryEvidenceText ('x' * 400)).Length -eq 300) 'Unsafe or long text was kept.'

    # A vendor directory above the checkout has no meaning. One inside it does.
    $tracked = [Collections.Generic.HashSet[string]]::new([string[]]@('tests/FooTest.php', 'demo/tests/FooTest.php'))
    foreach ($case in @(
        @('/srv/vendor/demo/tests/FooTest.php', '/srv/vendor/demo', '', 'tests/FooTest.php'),
        @('/srv/vendor/demo/vendor/acme/tests/FooTest.php', '/srv/vendor/demo', '', ''),
        @('/opt/vendor/_work/demo/demo/tests/FooTest.php', '', 'demo', 'tests/FooTest.php'),
        @('/home/runner/work/demo/demo/vendor/acme/tests/FooTest.php', '', 'demo', ''),
        @('D:\a\demo\demo\tests\FooTest.php', '', 'demo', 'tests/FooTest.php'),
        @('D:\a\demo\demo\vendor\acme\tests\FooTest.php', '', 'demo', ''),
        @('/srv/vendor/demo/tests/FooTest.php', '', 'demo', '')
    )) {
        Assert-Evidence ((Resolve-FactoryTestResultPath $case[0] $tracked $case[1] $case[2]) -ceq $case[3]) "Wrong match for $($case[0])."
    }

    # Reports written by PHPUnit 10.5 and 11.5 (same format) and Pest 3.8 on Windows.
    # Only the checkout root is changed.
    $phpunit = @'
<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
  <testsuite name="C:\work\demo\phpunit.xml" tests="2" assertions="1" errors="0" failures="0" skipped="1" time="0.013227">
    <testsuite name="integration" tests="2" assertions="1" errors="0" failures="0" skipped="1" time="0.013227">
      <testsuite name="Demo\Tests\MediaLibraryAttachmentTest" file="C:\work\demo\tests\integration\MediaLibraryAttachmentTest.php" tests="2" assertions="1" errors="0" failures="0" skipped="1" time="0.013227">
        <testcase name="test_attach" file="C:\work\demo\tests\integration\MediaLibraryAttachmentTest.php" line="4" class="Demo\Tests\MediaLibraryAttachmentTest" classname="Demo.Tests.MediaLibraryAttachmentTest" assertions="1" time="0.010999"/>
        <testcase name="test_detach" file="C:\work\demo\tests\integration\MediaLibraryAttachmentTest.php" line="5" class="Demo\Tests\MediaLibraryAttachmentTest" classname="Demo.Tests.MediaLibraryAttachmentTest" assertions="0" time="0.002228">
          <skipped/>
        </testcase>
      </testsuite>
    </testsuite>
  </testsuite>
</testsuites>
'@
    $pest = @'
<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
  <testsuite name="C:\work\demo\phpunit.xml" tests="2" assertions="1" errors="0" failures="0" skipped="1" time="0.040941">
    <testsuite name="integration" tests="2" assertions="1" errors="0" failures="0" skipped="1" time="0.040941">
      <testsuite name="Tests\Feature\UploadTest" file="tests\Feature\UploadTest.php" tests="2" assertions="1" errors="0" failures="0" skipped="1" time="0.040941">
        <testcase name="it uploads media" file="tests\Feature\UploadTest.php::it uploads media" class="Tests\Feature\UploadTest" classname="Tests.Feature.UploadTest" assertions="1" time="0.017156"/>
        <testcase name="it waits" file="tests\Feature\UploadTest.php::it waits" class="Tests\Feature\UploadTest" classname="Tests.Feature.UploadTest" assertions="0" time="0.023785">
          <skipped/>
        </testcase>
      </testsuite>
    </testsuite>
  </testsuite>
</testsuites>
'@
    foreach ($sample in @(@($phpunit, $media), @($pest, 'tests/Feature/UploadTest.php'))) {
        $samples = [IO.Directory]::CreateDirectory((Join-Path $temp 'samples')).FullName
        [IO.File]::WriteAllText((Join-Path $samples 'junit.xml'), $sample[0])
        $read = @(Read-FactoryTestResults $samples $repo $commit $tests 'ci' 'demo')
        Assert-Evidence ($read.Count -eq 1 -and $read[0].path -ceq $sample[1] -and $read[0].passed -eq 1 -and $read[0].skipped -eq 1) "A real report was misread: $($read | ConvertTo-Json -Compress)"
    }

    $task = [pscustomobject]@{
        commit = $commit
        review = [pscustomobject]@{ commit = $commit; changedTests = $tests }
        pr = [pscustomobject]@{ commit = $commit; checks = [pscustomobject]@{
            commit = $commit; status = 'pr-ready'; summary = 'done'
            evidence = [pscustomobject]@{ commit = $commit; jobs = @([pscustomobject]@{ name = 'Integration'; status = 'passed' }); testResults = $rows }
        } }
    }
    $evidence = Get-FactoryTestEvidence $task
    Assert-Evidence ($evidence.observed -and $evidence.jobs.Count -eq 1 -and $evidence.unconfirmed -cnotcontains $media -and
        $evidence.unconfirmed -ccontains 'tests/SkippedTest.php' -and $evidence.unconfirmed.Count -eq 5) 'Evidence did not separate executed tests.'
    $task.pr.checks.evidence.commit = 'e' * 40
    Assert-Evidence ((Get-FactoryTestEvidence $task).unconfirmed.Count -eq 7) 'Evidence of another commit was reused.'
    $task.pr.checks.evidence.commit = $commit
    $task.commit = 'f' * 40
    $moved = Get-FactoryTestEvidence $task
    Assert-Evidence ($moved.staleChecks -and -not $moved.observed -and -not $moved.recorded -and -not $moved.jobs.Count) 'Rework reused earlier CI success.'
    $task.commit = $commit; $task.review = $null
    Assert-Evidence (-not (Get-FactoryTestEvidence $task).observed) 'Evidence survived a cleared review.'
    $legacy = Get-FactoryTestEvidence ([pscustomobject]@{ commit = $commit; review = [pscustomobject]@{ commit = $commit }
        pr = [pscustomobject]@{ commit = $commit; checks = [pscustomobject]@{ commit = $commit; status = 'pr-ready'; summary = 'old' } } })
    Assert-Evidence (-not $legacy.recorded -and -not $legacy.staleChecks -and -not $legacy.tests.Count) 'A legacy record became unreadable.'

    [IO.File]::WriteAllText((Join-Path $results 'junit.xml'), '<!DOCTYPE x [<!ENTITY e SYSTEM "file:///c:/windows/win.ini">]><testsuite>&e;</testsuite>')
    $refused = $false
    try { $null = Read-FactoryTestResults $results $repo $commit $tests 'ci' } catch { $refused = $true }
    Assert-Evidence $refused 'A report with a DTD was accepted.'

    # An archive that a scanner still holds keeps the results already read.
    $source = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PluginRoot 'scripts/integrate-pr-task.ps1'), [ref]$null, [ref]$null)
    . ([scriptblock]::Create($source.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-PrTestResults' }, $true).Extent.Text))
    $context = [pscustomobject]@{ repositoryRoot = $repo }
    $locks = [Collections.Generic.List[IDisposable]]::new()
    function Invoke-PrApi { param($Method, $Endpoint)
        if ($Endpoint -match '/artifacts\?') { return [pscustomobject]@{ artifacts = @([pscustomobject]@{ id = 1; name = 'junit'; expired = $false; size_in_bytes = 10; created_at = '2026-01-02T00:00:00Z'; workflow_run = [pscustomobject]@{ head_sha = $commit } }) } }
        return [pscustomobject]@{ total_count = 1; workflow_runs = @([pscustomobject]@{ id = 91; workflow_id = 1; event = 'push'; status = 'completed'; head_sha = $commit; run_started_at = '2026-01-01T00:00:00Z' }) }
    }
    function Save-PrArtifactArchive { param($Slug, $Id, $Path) $locks.Add([IO.File]::Open($Path, 'Create', 'ReadWrite', 'None')) }
    function Expand-PrTestReports { }
    function Read-FactoryTestResults { [pscustomobject]@{ path = $media; status = 'passed' } }
    try { $locked = Get-PrTestResults 'acme/demo' $commit @($media) @('junit') } finally { foreach ($lock in $locks) { $folder = Split-Path $lock.Name; $lock.Dispose(); Remove-Item -LiteralPath $folder -Recurse -Force } }
    Assert-Evidence (@($locked.results).Count -eq 1 -and @($locked.warnings).Count -eq 1 -and $locked.warnings[0] -match 'Could not remove the temporary folder') "A locked archive lost results: $($locked | ConvertTo-Json -Compress -Depth 5)"
    Write-Output 'Test evidence checks passed.'
} finally {
    Remove-Item -LiteralPath $temp -Recurse -Force
}

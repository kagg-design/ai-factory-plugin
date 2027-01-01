#requires -Version 7.6
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PSScriptRoot 'test-executable.ps1')
function Assert-Profile([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Invoke-ProfileGit([string]$Directory, [string[]]$Arguments) {
    $result = Invoke-FactoryNativeProcess git (@('-C',$Directory) + $Arguments)
    if ($result.exitCode) { throw $result.output }
    return $result.stdout.Trim()
}
function Invoke-ProfileScript([string]$Script, [string[]]$Arguments, [switch]$Refuse, [hashtable]$Environment = @{}) {
    $result = Invoke-FactoryNativeProcess pwsh (@('-NoProfile','-File',(Join-Path $PluginRoot $Script)) + $Arguments + @('-Repository',$repo)) -TimeoutSeconds 60 -Environment $Environment
    if ([bool]$result.exitCode -ne [bool]$Refuse) { throw "$Script $Arguments returned $($result.exitCode): $($result.output)" }
    return $result.stdout
}
$previous = @{}
foreach ($key in @('CLAUDE_FACTORY_HOME','PATH','FACTORY_PROFILE_FIXTURE','GIT_ALLOW_PROTOCOL','CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE')) {
    $previous[$key] = [Environment]::GetEnvironmentVariable($key)
}
$temp = [IO.Directory]::CreateTempSubdirectory('factory-profile-test-').FullName
try {
    $env:FACTORY_PROFILE_FIXTURE = $temp
    $env:GIT_ALLOW_PROTOCOL = 'file'
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = Join-Path $temp 'worker.tsv'
    $repo = Join-Path $temp 'demo-plugin'
    $remote = Join-Path $temp 'remote.git'
    $env:CLAUDE_FACTORY_HOME = Join-Path $temp 'private'
    $null = Invoke-ProfileGit $temp @('init','-q','-b','main',$repo)
    $null = Invoke-ProfileGit $repo @('config','user.name','Profile test')
    $null = Invoke-ProfileGit $repo @('config','user.email','profile@example.test')
    $null = Invoke-ProfileGit $temp @('init','--bare',$remote)
    $null = Invoke-ProfileGit $repo @('remote','add','origin',$remote)
    [IO.File]::WriteAllText((Join-Path $repo 'example.php'),"<?php /* Plugin Name: Example */")
    [IO.File]::WriteAllText((Join-Path $repo 'composer.json'),'{"scripts":{"test":"never-run","phpstan-baseline":"never-run","lint:fix":"never-run"}}')
    [IO.File]::WriteAllText((Join-Path $repo 'composer.lock'),'{}')
    [IO.File]::WriteAllText((Join-Path $repo 'package-lock.json'),'{}')
    $workflows = [IO.Directory]::CreateDirectory((Join-Path $repo '.github/workflows')).FullName
    [IO.File]::WriteAllText((Join-Path $workflows 'tests.yml'),'on: [pull_request]')
    $null = Invoke-ProfileGit $repo @('add','.')
    $null = Invoke-ProfileGit $repo @('commit','-m','Initial')
    $null = Invoke-ProfileGit $repo @('push','origin','main')
    $null = Invoke-ProfileGit $repo @('remote','set-url','origin','https://github.com/example/demo.git')
    $laravel = Invoke-ProfileScript factory.ps1 @('init','--profile','laravel','--dry-run')
    Assert-Profile ($laravel -match 'php artisan test' -and $laravel -match 'preview: True') $laravel
    $generic = Invoke-ProfileScript factory.ps1 @('init','--profile','generic','--dry-run','--mode','pr-merge','--ci-only')
    Assert-Profile ($generic -match 'Plan: generic' -and $generic -notmatch 'artisan' -and $generic -match 'GO authorizes merge') $generic
    $plan = Invoke-ProfileScript factory.ps1 @('init','--dry-run')
    Assert-Profile ($plan -notmatch 'phpstan-baseline|lint:fix') 'Suggested an editing command.'
    $interactivePlan = & (Join-Path $PluginRoot 'factory.ps1') init --mode pr-only --ci-only --dry-run -Repository $repo
    Assert-Profile ($LASTEXITCODE -eq 0 -and $interactivePlan -match 'Plan: wordpress .*pr-only .*verification: ci') 'In-process setup lost CLI flags.'
    Assert-Profile ($plan -match 'wordpress' -and $plan -match 'composer test' -and $plan -match 'pull_request: True' -and $plan -match 'origin/main' -and $plan -match 'local') $plan
    # Setup states who reviews, what leaves the project and what opens the PR.
    Assert-Profile ($plan -match 'Review: in-session review' -and $plan -match 'nothing goes to a separate reviewer' -and
        $plan -match 'It never selects a reviewer' -and $plan -match '--reviewer claude\|codex\|google') $plan
    $reviewed = Invoke-ProfileScript factory.ps1 @('init','--dry-run','--mode','pr-only','--ci-only','--reviewer','claude','--reviewer-model','fixture-review')
    Assert-Profile ($reviewed -match 'Review: independent review by claude/fixture-review' -and $reviewed -match 'full diff go to the provider configured for the Claude CLI' -and
        $reviewed -match 'opens the PR without a chat instruction\. Only the team merges' -and $reviewed -match 'No model was called') $reviewed
    $initScript = Join-Path $PluginRoot 'scripts/init-project.ps1'
    $cloud = & $initScript -Repository $repo -Options @('--dry-run','--reviewer','google','--reviewer-model','gemini-4-carbon','--google-project','fixture-project') | Out-String
    Assert-Profile ($cloud -match 'google/gemini-4-carbon' -and $cloud -match 'Vertex AI in project fixture-project' -and $cloud -match 'No PR and no push') $cloud
    foreach ($bad in @(
        @('--reviewer','claude'), @('--reviewer-model','fixture-review'), @('--reviewer','claude','--reviewer-model','inherit'),
        @('--reviewer','other','--reviewer-model','fixture-review'), @('--reviewer','none','--reviewer-model','fixture-review'),
        @('--reviewer','google','--reviewer-model','gemini-4-carbon'), @('--reviewer','codex','--reviewer-model','m','--google-project','fixture-project')
    )) {
        foreach ($final in @('--dry-run','--yes')) {
            $refused = $false
            try { $null = & $initScript -Repository $repo -Options ($bad + $final) } catch { $refused = $_.Exception.Message -match 'reviewer|googleCloud' }
            Assert-Profile $refused "Setup accepted $bad $final."
        }
    }
    Assert-Profile (-not (Test-Path $env:CLAUDE_FACTORY_HOME)) 'Preview wrote private files.'
    # Setup asks only in a real console. A hidden one with scripted answers shows both choices.
    $console = Join-Path $temp 'console.ps1'
    [IO.File]::WriteAllText($console, @'
param($Init,$Repo,$Answers,$Log)
$global:answers = [Collections.Generic.Queue[string]]::new([string[]]$Answers.Split('/'))
$global:prompts = [Collections.Generic.List[string]]::new()
function global:Read-Host { param($Prompt) $global:prompts.Add($Prompt); return $global:answers.Dequeue() }
$text = & { try { & $Init -Repository $Repo -Options @('--mode','pr-only','--ci-only') } catch { "FAILED $_" } } *>&1 | Out-String
[IO.File]::WriteAllText($Log, ($global:prompts -join "`n") + "`n" + $text)
'@)
    $privateHome = $env:CLAUDE_FACTORY_HOME
    foreach ($case in @(
        @{ name='declined'; answers='///y'; runtime=''; model=''; text='Review: in-session review' },
        @{ name='chosen'; answers='//codex/fixture-review/y'; runtime='codex'; model='fixture-review'; text='full diff go to OpenAI' },
        @{ name='partial'; answers='//codex//y'; runtime=$null; model=$null; text='FAILED Set both reviewer' },
        @{ name='unknown'; answers='//other'; runtime=$null; model=$null; text="FAILED Unknown reviewer 'other'" }
    )) {
        $env:CLAUDE_FACTORY_HOME = Join-Path $temp "private-$($case.name)"
        $log = Join-Path $temp "$($case.name).log"
        $setup = Start-Process (Join-Path $PSHOME 'pwsh.exe') -WindowStyle Hidden -PassThru -ArgumentList @('-NoProfile','-File',$console,$initScript,$repo,$case.answers,$log)
        try {
            if (-not $setup.WaitForExit(60000)) {
                $setup.Kill($true)
                throw "Interactive setup '$($case.name)' did not finish within 60 seconds."
            }
        } finally { $setup.Dispose() }
        Assert-Profile (Test-Path -LiteralPath $log) "Interactive setup '$($case.name)' ended without output."
        $text = [IO.File]::ReadAllText($log)
        Assert-Profile ($text -match 'Independent reviewer none / claude / codex / google \[none\]' -and $text -match 'full diff of each new task' -and $text.Contains($case.text)) $text
        $saved = @(Get-ChildItem -LiteralPath $temp -Directory -Filter "private-$($case.name)" | Get-ChildItem -Recurse -Filter config.json)
        if ($null -eq $case.runtime) { Assert-Profile (-not $saved.Count) 'An invalid reviewer answer saved settings.'; continue }
        $role = (Read-FactoryJson $saved[0].FullName).reviewer
        Assert-Profile ($role.runtime -ceq $case.runtime -and $role.model -ceq $case.model) "Setup saved the wrong reviewer after '$($case.name)'."
    }
    $env:CLAUDE_FACTORY_HOME = $privateHome
    $null = Invoke-ProfileScript factory.ps1 @('init','--mode','direct','--yes') -Refuse
    $null = Invoke-ProfileScript factory.ps1 @('init','--mode','direct','--check','composer install','--yes') -Refuse
    $installPlan = Invoke-ProfileScript factory.ps1 @('init','--mode','pr-only','--ci-only','--install','--dry-run')
    Assert-Profile ($installPlan -match 'verification: ci \| dependencies: auto' -and $installPlan -match 'plugins: off' -and $installPlan -match 'postinstall' -and $installPlan -match 'NPM_TOKEN, add its name to installEnvironment' -and
        $installPlan -match 'Nothing written' -and -not (Test-Path $env:CLAUDE_FACTORY_HOME)) $installPlan
    $scriptPlan = Invoke-ProfileScript factory.ps1 @('init','--mode','pr-only','--ci-only','--install','--install-scripts','--dry-run')
    Assert-Profile ($scriptPlan -match 'plugins: on' -and $scriptPlan -match 'lifecycle scripts' -and $scriptPlan -match 'outside the worker permission mode') $scriptPlan
    $null = Invoke-ProfileScript factory.ps1 @('init','--mode','pr-only','--ci-only','--install-scripts','--yes') -Refuse
    $null = Invoke-ProfileScript factory.ps1 @('init','--mode','local','--install','--install-scripts','--yes') -Refuse
    $null = Invoke-ProfileScript factory.ps1 @('init','--mode','pr-only','--ci-only','--install','--check','composer test','--yes') -Refuse
    $null = Invoke-ProfileScript factory.ps1 @('init','--mode','local','--ci-only','--install','--yes') -Refuse
    # Every bad flag stops setup before it reads the project.
    foreach ($bad in @(
        @('--mode','direct'), @('--check','composer install'), @('--ci-only'), @('--mode','pr-only','--ci-only','--check','composer test'),
        @('--install-scripts'), @('--mode','pr-merge','--install','--install-scripts'), @('--reviewer','claude')
    )) {
        $output = [Collections.Generic.List[string]]::new()
        $refused = $false
        try { & $initScript -Repository $repo -Options ($bad + '--dry-run') | ForEach-Object { $output.Add([string]$_) } } catch { $refused = $true }
        Assert-Profile ($refused -and -not $output.Count) "Setup read the project before it refused ${bad}: $output"
    }
    $merge = & $initScript -Repository $repo -Options @('--mode','pr-merge','--ci-only','--install','--install-scripts','--dry-run') | Out-String
    Assert-Profile ($merge -match '\| pr \| verification: ci' -and $merge -match 'plugins: on' -and $merge -match 'pre-push' -and $merge -match 'Review: in-session review') $merge
    $null = Invoke-ProfileScript factory.ps1 @('init','--mode','pr-only','--ci-only','--yes')
    $context = Invoke-ProfileScript scripts/project-context.ps1 @('-Initialize') | ConvertFrom-Json -DateKind String
    $text = [IO.File]::ReadAllText($context.configPath)
    $config = Read-FactoryJson $context.configPath
    Assert-Profile ($config.projectProfile.verification -eq 'ci' -and $config.projectProfile.dependencies -eq 'none' -and $config.publication.mode -eq 'pr-only' -and $config.developmentBranch -ceq 'main') $text
    Assert-Profile (-not $config.reviewer.runtime -and -not $config.reviewer.model) 'Unattended setup enrolled a reviewer.'
    Assert-Profile (-not $config.preview.enabled -and -not $config.ide.phpstormWorktreeProject -and -not $config.copyIgnoredFiles.Count) 'Legacy setup leaked into CI.'
    $repeated = Invoke-ProfileScript factory.ps1 @('init','--mode','direct','--reviewer','claude','--reviewer-model','fixture-review','--yes')
    Assert-Profile ($repeated -match 'Review: in-session review' -and $repeated -match 'factory config edit and set reviewer\.runtime' -and
        $repeated -match 'Ignored for an existing project: --reviewer, --reviewer-model\.' -and $repeated -match 'automatic review stops with a review failure') $repeated
    $ignored = Invoke-ProfileScript factory.ps1 @('init','--reviewer','other','--google-project','fixture-project')
    Assert-Profile ($ignored -match 'Ignored for an existing project: --reviewer, --google-project\.') $ignored
    Assert-Profile ([IO.File]::ReadAllText($context.configPath) -ceq $text) 'Repeat init overwrote existing config.'
    # A bad delivery mode is named as such, not as a reviewer problem.
    $config.publication.mode = 'other'
    Write-FactoryJsonAtomic $context.configPath $config
    $broken = Invoke-ProfileScript factory.ps1 @('init')
    Assert-Profile ($broken -match 'Review: in-session review' -and $broken -match "After review: the delivery mode is invalid\. Unsupported factory publication mode 'other'") $broken
    [IO.File]::WriteAllText($context.configPath, $text)
    $config = Read-FactoryJson $context.configPath
    $null = Sync-FactoryWorktreeDependencies $repo -Config $config -Invoker { throw 'CI invoked installer.' }
    Assert-Profile (-not (Invoke-ProfileGit $repo @('status','--porcelain'))) 'Setup changed tracked project.'

    Build-FactoryTestExecutable -OutputAssembly (Join-Path $temp 'gh.exe') -TypeDefinition @'
using System;
using System.IO;
public static class ProfileGitHub {
    public static int Main(string[] args) {
        string root = Environment.GetEnvironmentVariable("FACTORY_PROFILE_FIXTURE");
        string cmd = String.Join(" ",args);
        File.AppendAllText(Path.Combine(root,"requests"),cmd+"\n");
        if (cmd.StartsWith("pr checks ")) Console.WriteLine(File.ReadAllText(Path.Combine(root,"checks")));
        else if (cmd.Contains("issues/42/comments")) Console.WriteLine("[{\"user\":{\"login\":\"tester\"},\"created_at\":\"2026-01-01\",\"body\":\"Regression details\"}]");
        else if (cmd.EndsWith("GET repos/example/demo/issues/42")) Console.WriteLine("{\"html_url\":\"https://github.com/example/demo/issues/42\",\"number\":42,\"state\":\"open\",\"title\":\"Submit\",\"body\":\"Test submit\\nBase commit: abc0123456789\",\"comments\":1}");
        else if (cmd.Contains("/pulls?")) {
            string file = Path.Combine(root,"opened");
            Console.WriteLine(File.Exists(file) ? "["+File.ReadAllText(file)+"]" : "[]");
        } else if (cmd.Contains("POST repos/example/demo/pulls")) {
            File.Copy(Path.Combine(root,"pull"),Path.Combine(root,"opened"));
            File.Copy(args[Array.IndexOf(args,"--input")+1],Path.Combine(root,"posted"));
            Console.WriteLine("{}");
        } else if (cmd.EndsWith("GET repos/example/demo/pulls/7")) Console.WriteLine(File.ReadAllText(Path.Combine(root,"opened")));
        else return 2;
        return 0;
    }
}
'@
    $env:PATH = "$temp;$($previous.PATH)"
    $argsIssue = @('-GitHubIssue','https://github.com/Example/Demo/issues/42#issuecomment-42','-NoResume','-StartMode','auto')
    $issue = Invoke-ProfileScript scripts/enqueue-task.ps1 $argsIssue | ConvertFrom-Json
    Assert-Profile ($issue.taskId -ceq 'github:example/demo#42' -and $issue.mode -eq 'auto') 'Invalid GitHub identity or start mode.'
    $repeat = Invoke-ProfileScript factory.ps1 @('add','https://github.com/example/demo/issues/42')
    Assert-Profile ($repeat -match 'Already saved') $repeat
    $null = Invoke-ProfileScript factory.ps1 @('add','https://github.com/example/other/issues/42') -Refuse
    $null = Invoke-ProfileScript factory.ps1 @('add','https://github.com/example/demo/pull/42') -Refuse
    $state = Read-FactoryJson $context.statePath
    $item = $state.tasks[0]
    $ciSettings = Read-FactoryJson $context.configPath
    $config.projectProfile.verification = 'targeted'
    $config.publication.mode = 'direct'
    $config.autoPushDevelopment = $true
    $state.resolvedCommands.integration = @('composer install')
    Assert-Profile (-not (Get-FactoryPublicationReadiness $config $state $repo).ready) 'New direct mode inferred or reused installer checks.'
    $config.publication.mode = 'local'
    $config.autoPushDevelopment = $false
    $fixtureScript = Join-Path $temp 'wp-fixture.ps1'
    [IO.File]::WriteAllText($fixtureScript, @'
param($checkout,$sha,$phase,$resultPath,$loader)
$wp = [IO.Directory]::CreateDirectory((Join-Path $env:FACTORY_PROFILE_FIXTURE "wp-$phase")).FullName
$wpConfig = Join-Path $wp 'wp-config.php'
[IO.File]::WriteAllText($wpConfig,$sha)
@{
    version=1;candidateWorktree=$checkout;candidateCommit=$sha
    wordpressRoot=$wp;wordpressConfigPath=$wpConfig;loadedCodePath=$loader
    environment=@{FACTORY_TEST_WP_CONFIG=$wpConfig}
} | ConvertTo-Json | Set-Content -LiteralPath $resultPath
'@)
    $config.isolatedTestSetup.enabled = $true
    $config.isolatedTestSetup.command = 'pwsh'
    $config.isolatedTestSetup.arguments = @('-NoProfile','-File',$fixtureScript,'{worktree}','{commit}','{scope}','{resultPath}','{worktree}')
    $config.projectProfile.checks = @('if (-not (Test-Path change.txt) -or (Get-Content $env:FACTORY_TEST_WP_CONFIG) -ne (git rev-parse HEAD)) { exit 1 }')
    Assert-Profile ($item.sourceNotes[0] -like '*Regression details' -and $item.publicationMode -eq 'pr-only') 'Missing comments or task mode.'
    $null = Invoke-ProfileGit $repo @('remote','set-url','origin',$remote)
    $null = Invoke-ProfileGit $repo @('remote','set-url','--push','origin','git@github.com:example/demo.git')
    $fakeClaude = Join-Path $temp 'claude.exe'
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakeClaude.cs') -OutputAssembly $fakeClaude
    [IO.File]::WriteAllText((Join-Path $repo '.env'),'must not copy')
    $worker = Invoke-ProfileScript scripts/start-worker-session.ps1 @('-TaskId',$item.id,'-ClaudeCommand',$fakeClaude) | ConvertFrom-Json
    $item.branch = $worker.branch
    $item.worktree = $worker.worktree
    $prompt = Get-Content -LiteralPath (Join-Path $context.sessionsPath "$(ConvertTo-FactoryTaskArtifactName $item.id)-a1-prompt.txt") -Raw
    Assert-Profile ($prompt -match '"verificationMode":\s*"ci"' -and $prompt -match 'Regression details' -and $prompt -match 'projectCheckScript' -and
        $prompt -match 'deferred until the PR exists' -and $prompt -match '"publicationMode":\s*"pr-only"' -and $prompt -match 'not test\s+execution') 'Worker lost CI instructions or discussion.'
    Assert-Profile (-not (Test-Path (Join-Path $item.worktree '.env'))) 'Copied the development environment into the CI worker.'
    Assert-Profile ((Invoke-ProfileGit $item.worktree @('rev-parse','HEAD')) -ceq (Invoke-ProfileGit $repo @('rev-parse','origin/main'))) 'Worker accepted a GitHub-supplied base.'
    [IO.File]::WriteAllText((Join-Path $item.worktree 'change.txt'),'change')
    $mediaTest = 'tests/integration/MediaLibraryAttachmentTest.php'
    $null = [IO.Directory]::CreateDirectory((Join-Path $item.worktree 'tests/integration'))
    [IO.File]::WriteAllText((Join-Path $item.worktree $mediaTest),'<?php')
    $null = Invoke-ProfileGit $item.worktree @('add','.')
    $null = Invoke-ProfileGit $item.worktree @('commit','-m','Worker')
    $item.commit = Invoke-ProfileGit $item.worktree @('rev-parse','HEAD')
    $item.workerResult = [pscustomobject]@{commit=$item.commit; status='completed';tests=@()
        prDescription=[pscustomobject]@{summary='Submit now saves the form.';verification=@([pscustomobject]@{step='Submit the form.';expected='The entry is saved.'})}}
    $reviewPath = Join-Path $context.sessionsPath 'review.json'
    $review = [pscustomobject]@{commit=$item.commit;verdict='approved';summary='Reviewed.';riskNotes=@();humanCall=@{required=$false;reason=''}}
    $item.status = 'awaiting-review'
    $actionArgs = @('-TaskId',$item.id)
    foreach ($delivery in @('local','pr-only')) {
        $item.publicationMode = $delivery
        if ($delivery -eq 'local') { Write-FactoryJsonAtomic $context.configPath $config }
        else { Write-FactoryJsonAtomic $context.configPath $ciSettings }
        $mutex = Enter-FactoryMutex $context.projectKey
        try { Write-FactoryJsonAtomic $context.statePath $state } finally { Exit-FactoryMutex $mutex }
        $reviewEnvironment = @{}
        if ($delivery -eq 'pr-only') {
            $null = Invoke-ProfileGit $item.worktree @('push',$remote,"$($item.commit):refs/heads/$($item.branch)")
            # Only the PR review needs to read the GitHub push URL from the local bare repository.
            $gitShim = [IO.Directory]::CreateDirectory((Join-Path $temp 'git-shim')).FullName
            Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakePrGit.cs') -OutputAssembly (Join-Path $gitShim 'git.exe')
            $reviewEnvironment = @{
                PATH = "$gitShim;$env:PATH"
                FACTORY_TEST_PR_REAL_GIT = (Get-Command git).Source
                FACTORY_TEST_PR_BARE_REMOTE = $remote
                FACTORY_TEST_PR_PUSH_REMOTE = $remote
                FACTORY_TEST_PR_PUSH_SCENARIO = $null
                FACTORY_TEST_PR_GIT_LOG = Join-Path $temp 'pr-git.log'
            }
            $pull = @{number=7;html_url='https://github.com/example/demo/pull/7';state='open';merge_commit_sha=$null
                head=@{sha=$item.commit;ref=$item.branch;repo=@{full_name='example/demo'}}
                base=@{ref='main';repo=@{full_name='example/demo'}}}
            [IO.File]::WriteAllText((Join-Path $temp 'pull'),($pull | ConvertTo-Json -Depth 6 -Compress))
        }
        if ($delivery -eq 'local') {
            foreach ($phase in @('worker','sync')) {
                $report = Invoke-ProfileScript scripts/project-checks.ps1 ($actionArgs + @('-Scope',$phase)) | ConvertFrom-Json
                Assert-Profile ($report.tests.Count -eq 2 -and $report.commit -eq $item.commit) 'Profile check missed worker commit.'
            }
            $config.isolatedTestSetup.arguments[-1] = '{repository}'
            Write-FactoryJsonAtomic $context.configPath $config
            $null = Invoke-ProfileScript scripts/project-checks.ps1 ($actionArgs + @('-Scope','worker')) -Refuse
            $config.isolatedTestSetup.arguments[-1] = '{worktree}'
            $config.projectProfile.checks = @('exit 12')
            Write-FactoryJsonAtomic $context.configPath $config
            Write-FactoryJsonAtomic $reviewPath $review
            $null = Invoke-ProfileScript scripts/record-review.ps1 ($actionArgs + @('-ReviewPath',$reviewPath)) -Refuse
            Assert-Profile (-not (Read-FactoryJson $context.statePath).tasks[0].review) 'Failing check was approved.'
            # Passing checks with a broken report still allow the review.
            $config.projectProfile.checks = @("Set-Content (Join-Path `$env:FACTORY_TEST_RESULTS_DIR junit.xml) '<testsuite>'")
            Write-FactoryJsonAtomic $context.configPath $config
            $report = Invoke-ProfileScript scripts/project-checks.ps1 ($actionArgs + @('-Scope','review')) | ConvertFrom-Json
            Assert-Profile ($report.tests[-1].status -eq 'passed' -and -not $report.testResults.Count -and
                $report.testResultsWarning -match 'Could not read local test results') 'A broken local report blocked the checks.'
            $config.projectProfile.checks = @("Set-Content (Join-Path `$env:FACTORY_TEST_RESULTS_DIR junit.xml) ('<testsuite><testcase file=`"' + (Get-Location) + '/$mediaTest`"/></testsuite>')")
            Write-FactoryJsonAtomic $context.configPath $config
        }
        Write-FactoryJsonAtomic $reviewPath $review
        $decision = Invoke-ProfileScript scripts/record-review.ps1 ($actionArgs + @('-ReviewPath',$reviewPath)) -Environment $reviewEnvironment | ConvertFrom-Json
        $expected = if ($delivery -eq 'local') { 'local-ready' } else { 'pr-checks' }
        Assert-Profile ($decision.status -eq $expected) ($decision | ConvertTo-Json)
        if ($delivery -eq 'pr-only') {
            Assert-Profile ($decision.verdict -eq 'approved' -and -not (Get-FactoryNestedValue $decision 'prError') -and
                $decision.pr.status -eq 'open' -and $decision.pr.number -eq $pull.number -and $decision.pr.commit -ceq $item.commit) ($decision | ConvertTo-Json)
            $gitLog = @(Get-Content -LiteralPath $reviewEnvironment.FACTORY_TEST_PR_GIT_LOG)
            Assert-Profile ($gitLog -ccontains "ls-remote push-url refs/heads/$($item.branch)" -and -not ($gitLog -match '^push ')) 'PR review must read the existing worker branch at the push URL without pushing again.'
        }
        $saved = (Read-FactoryJson $context.statePath).tasks[0]
        Assert-Profile ($saved.status -eq $expected -and -not $saved.review.integrationPlan.autoPushDevelopment -and $saved.review.integrationPlan.version -eq 3) 'Invalid handoff.'
        $null = Assert-FactoryIntegrationPlan $saved.review.integrationPlan $saved.id $saved.commit
        Assert-Profile ($saved.review.changedTests.Count -eq 1 -and $saved.review.changedTests[0] -ceq $mediaTest) 'The review lost its changed tests.'
        $localResults = @($saved.review.projectChecks.testResults)
        if ($delivery -eq 'local') {
            Assert-Profile ($localResults.Count -eq 1 -and $localResults[0].status -eq 'passed' -and $localResults[0].source -eq 'local') 'Local JUnit evidence was not recorded.'
        } else { Assert-Profile ($localResults.Count -eq 0) 'Deferred tests gained execution evidence.' }
        $null = Invoke-ProfileScript scripts/task-action.ps1 ($actionArgs + @('-Action','go')) -Refuse
        $null = Invoke-ProfileScript scripts/task-action.ps1 ($actionArgs + @('-Action','go','-AutoGo')) -Refuse
        $null = Invoke-ProfileScript scripts/confirm-merge-gate.ps1 ($actionArgs + @('-Yes')) -Refuse
        if ($delivery -eq 'pr-only') {
            Assert-Profile ($saved.review.projectChecks.tests[-1].status -eq 'skipped') 'Deferred CI reported as passed.'
            $posted = (Read-FactoryJson (Join-Path $temp 'posted')).body
            Assert-Profile ($posted.Contains('Submit now saves the form.') -and $posted.Contains('The entry is saved.') -and
                $posted.Contains('Related to #42') -and $posted -notmatch 'Fixes|Regression details|Test submit') $posted
        }
        $null = Invoke-ProfileScript scripts/integrate-pr-task.ps1 $actionArgs -Refuse
        if ($delivery -eq 'local') {
            Assert-Profile (-not (Test-Path (Join-Path $temp 'opened'))) 'Local mode created a PR.'
            Assert-Profile (Test-Path (Join-Path $temp 'wp-review/wp-config.php')) 'Review bypassed the WordPress setup hook.'
        }
    }
    foreach ($pair in @(@('pending','pr-checks'), @('fail','pr-failed'), @('pass','pr-ready'))) {
        $check = @(@{name='WordPress tests';bucket=$pair[0];event='pull_request';state='test';link='https://example.test'})
        [IO.File]::WriteAllText((Join-Path $temp 'checks'),(ConvertTo-Json -InputObject $check -Compress))
        if ($pair[0] -eq 'fail') {
            $tick = Invoke-ProfileScript scripts/factory-scheduler.ps1 @('-Action','tick','-ClaudeCommand',(Join-Path $temp 'gh.exe'))
            Assert-Profile ((Read-FactoryJson $context.statePath).tasks[0].status -eq 'pr-failed') "Scheduler missed failing CI. $tick"
            continue
        }
        $result = Invoke-ProfileScript factory.ps1 @('pr',$item.id,'-NoReconcile')
        Assert-Profile ($result -match $pair[1]) $result
    }
    $status = Invoke-ProfileScript factory.ps1 @('status','-NoReconcile')
    Assert-Profile ($status -match 'PR READY' -and $status -notmatch 'factory go |factory preview ') $status
    $check[0].event = 'push'
    [IO.File]::WriteAllText((Join-Path $temp 'checks'),(ConvertTo-Json -InputObject $check -Compress))
    $pushResult = Invoke-ProfileScript factory.ps1 @('pr',$item.id,'-NoReconcile')
    Assert-Profile ($pushResult -match 'pr-ready' -and $pushResult -match 'WordPress tests') 'Team handoff missed successful branch CI.'
    Assert-Profile ($pushResult.Contains("unconfirmed for changed test files: $mediaTest")) 'A green job hid the unconfirmed integration test.'
    $pull.head.sha = 'e' * 40
    [IO.File]::WriteAllText((Join-Path $temp 'opened'),($pull | ConvertTo-Json -Depth 6 -Compress))
    $mismatch = Invoke-ProfileScript factory.ps1 @('pr',$item.id,'-NoReconcile')
    Assert-Profile ($mismatch -match 'pr-failed') 'Replaced PR head received a stale pass.'
    Assert-Profile ([IO.File]::ReadAllText((Join-Path $temp 'requests')) -cnotmatch 'PUT |DELETE |PATCH |/merge') 'Unexpected remote mutation.'
    Write-Output 'Project profile, GitHub intake and handoff checks passed.'
} finally {
    foreach ($key in $previous.Keys) {
        if ($null -eq $previous[$key]) { Remove-Item -LiteralPath "Env:$key" -ErrorAction SilentlyContinue }
        else { [Environment]::SetEnvironmentVariable($key,$previous[$key]) }
    }
    $parent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\','/')
    if ([IO.Path]::GetDirectoryName($temp) -eq $parent -and (Split-Path $temp -Leaf) -like 'factory-profile-test-*') {
        Remove-Item -LiteralPath $temp -Recurse -Force
    }
}

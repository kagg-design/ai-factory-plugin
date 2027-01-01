#requires -Version 7.6
[CmdletBinding()]
param([string]$Repository, [string[]]$Options = @(), [switch]$Yes)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')
. (Join-Path $PSScriptRoot 'worker-mcp.ps1')
. (Join-Path $PSScriptRoot 'pre-push-hook.ps1')

# Discovery reads Git objects, never worktree symlinks, .env, or install scripts.
function Read-SetupGit {
    param([string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess git $Arguments -WorkingDirectory $root -TimeoutSeconds 15
    if ($run.exitCode -eq 0) { return ([string]$run.stdout).Trim() }
    return ''
}
function Read-SetupFile {
    param([string]$Path)
    if (-not $files.ContainsKey($Path) -or $files[$Path] -gt 524288) { return '' }
    return Read-SetupGit @('show', "$revision$([char]58)$Path")
}

function Assert-SetupFlags {
    if ($ciOnly -and ($mode -notin @('pr-only','pr-merge','pr') -or $checks.Count)) { throw '--ci-only needs PR delivery without local checks.' }
    if ($installScripts -and -not ($ciOnly -and $install)) { throw '--install-scripts needs --ci-only --install. Other installations already run package scripts.' }
    if ($mode -eq 'direct' -and -not $checks.Count) { throw 'Direct publication requires --check with a real project check.' }
    foreach ($check in $checks) { Assert-FactoryProjectCheck $check }
}

function Set-SetupReviewer {
    if ($googleProject -and $reviewerRuntime -ne 'google') { throw '--google-project needs --reviewer google.' }
    if ($reviewerRuntime -eq 'none' -and $reviewerModel) { throw '--reviewer none cannot have a --reviewer-model.' }
    $settings.reviewer.runtime = if ($reviewerRuntime -eq 'none') { '' } else { $reviewerRuntime }
    $settings.reviewer.model = $reviewerModel
    if ($googleProject) { $settings.googleCloud.projectId = $googleProject }
    $null = Get-FactoryReviewerSelection $settings
}

$mode = 'local'
$stack = 'auto'
$base = $reviewerRuntime = $reviewerModel = $googleProject = ''
$checks = [Collections.Generic.List[string]]::new()
$dryRun = $ciOnly = $install = $installScripts = $history = $false
for ($i = 0; $i -lt $Options.Count; $i++) {
    $option = $Options[$i]
    switch ($option) {
        '--dry-run' { $dryRun = $true }
        '--yes' { $Yes = $true }
        '--ci-only' { $ciOnly = $true }
        '--install' { $install = $true }
        '--install-scripts' { $installScripts = $true }
        '--github' { $history = $true }
        { $_ -in @('--mode','--profile','--base','--check','--reviewer','--reviewer-model','--google-project') } {
            $i++
            if ($i -ge $Options.Count -or $Options[$i] -match '^--|[\r\n]' -or -not $Options[$i].Trim()) {
                throw "Missing or invalid value for $option."
            }
            $value = $Options[$i].Trim()
            switch ($option) {
                '--mode' { $mode = $value.ToLowerInvariant() }
                '--profile' { $stack = $value.ToLowerInvariant() }
                '--base' { $base = $value }
                '--check' { $checks.Add($value) }
                '--reviewer' { $reviewerRuntime = $value.ToLowerInvariant() }
                '--reviewer-model' { $reviewerModel = $value }
                '--google-project' { $googleProject = $value }
            }
        }
        default { throw "Unknown setup option '$option'. See factory help init." }
    }
}
$context = & (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository | ConvertFrom-Json -DateKind String
$root = $context.repositoryRoot
if (Test-Path -LiteralPath $context.configPath) {
    $existing = Read-FactoryJson $context.configPath
    $label = Get-FactoryNestedValue (Get-FactoryNestedValue $existing 'projectProfile') 'stack' 'legacy'
    Write-Output "Existing Factory unchanged ($label, $($existing.remote)/$($existing.developmentBranch), $($existing.publication.mode))."
    Write-Output "Use factory config edit for intentional changes. $($context.configPath)"
    $ignored = @($Options | Where-Object { $_ -in @('--reviewer','--reviewer-model','--google-project') } | Select-Object -Unique)
    if ($ignored.Count) { Write-Output "Ignored for an existing project: $($ignored -join ', ')." }
    try {
        $route = Get-FactoryReviewRoute $existing
        Write-Output "Review: $($route.who)"
        Write-Output "After review: $($route.publication)"
    } catch { Write-Output "Review: the route cannot be determined. $($_.Exception.Message)" }
    Write-Output 'To change the reviewer, run factory config edit and set reviewer.runtime and an explicit reviewer.model, or empty both.'
    Write-Output 'New tasks use the change. Queued tasks keep the reviewer recorded at intake. If it differs from the current one, automatic review stops with a review failure. factory review TASK_ID then reviews the task with the current settings.'
    return
}
if ($stack -notin @('auto','generic','wordpress','laravel')) { throw 'Choose generic, wordpress or laravel.' }
if ($mode -notin @('local','pr-only','pr-merge','pr','direct')) { throw 'Choose local, pr-only, pr-merge or direct.' }
$settings = Get-FactoryProjectConfigDefaults
$interactive = -not ($Yes -or $dryRun -or [Console]::IsInputRedirected)
# Prompts can still change these values, so interactive setup checks them after the answers.
if (-not $interactive) { Assert-SetupFlags; Set-SetupReviewer }
$remoteUrl = Read-SetupGit @('remote','get-url','origin')
$slug = Get-FactoryGitHubSlug $remoteUrl
$branches = @((Read-SetupGit @('for-each-ref','--format=%(refname:strip=3)','refs/remotes/origin')) -split '\r?\n' | Where-Object { $_ -and $_ -ne 'HEAD' })
$defaultBranch = (Read-SetupGit @('symbolic-ref','--short','refs/remotes/origin/HEAD')) -creplace '^origin/',''
$current = Read-SetupGit @('branch','--show-current')
if (-not $base) {
    $base = $defaultBranch, 'develop', 'main', 'master', $current | Where-Object { $_ -and $_ -cin $branches } | Select-Object -First 1
    if (-not $base) { $base = $current }
}
if (-not $base -or $base.StartsWith('-') -or -not (Read-SetupGit @('check-ref-format','--branch',$base))) {
    throw 'Select a valid development branch with --base BRANCH.'
}
$revision = if ($base -cin $branches) { "refs/remotes/origin/$base" } else { 'HEAD' }
$files = @{}
foreach ($entry in ((Read-SetupGit @('ls-tree','-rl',$revision)) -split '\r?\n')) {
    if ($entry -match '^100(?:644|755) blob [0-9a-f]+ +(\d+)\t(.+)$') { $files[$Matches[2]] = [long]$Matches[1] }
}
if (-not $files.Count) { throw 'No committed files found. Start in a project with an existing Git history.' }
$composer = Read-SetupFile 'composer.json'
$package = Read-SetupFile 'package.json'
$workflows = @($files.Keys | Where-Object { $_ -match '^\.github/workflows/[^/]+\.ya?ml$' } | Sort-Object)
$signals = @($files.Keys | Where-Object {
    $_ -match '^(?:composer\.json|package\.json|artisan|\.?wp-env\.json|(?:docker-)?compose\.ya?ml|Dockerfile|phpunit.*\.xml.*|\.?phpcs.*\.xml.*|codeception.*\.ya?ml|playwright\.config\.\w+|AGENTS\.md|README\.md|CONTRIBUTING\.md)$'
} | Sort-Object)
if ($stack -eq 'auto') {
    $stack = 'generic'
    if ($files.ContainsKey('artisan') -and $composer -match '"laravel/framework"') { $stack = 'laravel' }
    elseif ($composer -match '"wordpress-plugin"' -or $files.ContainsKey('.wp-env.json') -or $package -match '"@wordpress/') { $stack = 'wordpress' }
    else {
        foreach ($php in @($files.Keys | Where-Object { $_ -match '^[^/]+\.php$' } | Sort-Object | Select-Object -First 20)) {
            if ((Read-SetupFile $php) -match '(?im)^(?:<\?php)?[\s/*#]*Plugin Name\s*:') { $stack = 'wordpress'; break }
        }
    }
}
$suggestions = [Collections.Generic.List[string]]::new()
foreach ($manager in @('composer','npm run')) {
    $manifest = if ($manager -eq 'composer') { $composer } else { $package }
    if (-not $manifest) { continue }
    try { $scripts = ($manifest | ConvertFrom-Json -AsHashtable -DateKind String)['scripts'] }
    catch { Write-Warning "Cannot read $manager scripts."; continue }
    if ($scripts -is [Collections.IDictionary]) {
        foreach ($name in $scripts.Keys) {
            if ($name -match '^(test|lint|check|phpcs|phpstan|pest|phpunit|codecept|e2e|analyse|analyze)([:._-][a-z0-9:._-]+)?$' -and
                $name -notmatch '[:._-](?:baseline|fix|update|install|watch|deploy|publish|reset|write)(?:[:._-]|$)') {
                $suggestions.Add("$manager $name")
            }
        }
    }
}
if ($stack -eq 'laravel') {
    $suggestions.Add('php artisan test')
    if ($composer -match '"laravel/pint"') { $suggestions.Add('vendor/bin/pint --test') }
}
if ($composer -match '"phpunit/phpunit"') { $suggestions.Add('vendor/bin/phpunit') }
if ($composer -match '"codeception/codeception"') { $suggestions.Add('vendor/bin/codecept run') }
$prWorkflow = $false
foreach ($path in @($workflows | Select-Object -First 20) + @('README.md','CONTRIBUTING.md','AGENTS.md')) {
    $content = Read-SetupFile $path
    if ($path -like '.github/*' -and $content -match '\bpull_request\b') { $prWorkflow = $true }
    foreach ($match in [regex]::Matches($content, '(?im)(?:^|[\s>])(composer |npm run |npm )((?:test|check|lint|phpcs|phpstan|e2e)(?:[:._-][a-z0-9:._-]+)?)\b')) {
        $command = $match.Value.Trim().TrimStart('>')
        if ($command -in $suggestions -or ($command -eq 'npm test' -and 'npm run test' -in $suggestions)) {
            if ($command -eq 'npm test') { $command = 'npm run test' }
            $suggestions.Remove($command) | Out-Null
            $suggestions.Insert(0,$command)
        }
    }
}
$historyCount = @((Read-SetupGit @('log','-20','--format=%h',$revision)) -split '\r?\n' | Where-Object { $_ }).Count
Write-Output "Factory setup · $(Split-Path $root -Leaf) · $stack"
Write-Output "Source: $(if ($slug) { "GitHub $slug, " })local text or file"
Write-Output "Base: origin/$base · $historyCount recent commits · remote branches: $(@($branches | Select-Object -First 8) -join ', ')"
Write-Output "Detected: $($signals -join ', ')"
Write-Output "GitHub Actions: $($workflows.Count) workflows · pull_request: $prWorkflow"
$mcpNotice = Get-FactoryProjectMcpNotice (Read-SetupFile '.mcp.json')
if ($mcpNotice) { Write-Output "Claude workers: $mcpNotice" }
if ($history -and $slug) {
    $prs = Invoke-FactoryNativeProcess gh @('pr','list','--repo',$slug,'--state','merged','--limit','20','--json','baseRefName') -WorkingDirectory $root -TimeoutSeconds 15
    if ($prs.exitCode -ne 0) { throw 'Could not read recent PRs. Check gh authentication or omit --github.' }
    $targets = @($prs.stdout | ConvertFrom-Json | Group-Object baseRefName | Sort-Object Count -Descending | ForEach-Object { "$($_.Name) ($($_.Count))" })
    Write-Output "Recent PR targets: $($targets -join ', ')"
}
if ($slug) { Write-Output 'For team review and GitHub CI only: factory init --mode pr-only --ci-only' }
if ($suggestions.Count) {
    Write-Output 'Suggested checks (never selected automatically)'
    for ($i = 0; $i -lt $suggestions.Count; $i++) { Write-Output "  $($i+1). $($suggestions[$i])" }
}
if ($interactive) {
    $choice = Read-Host "Base branch [$base]"
    if ($choice -and $choice.Trim() -cne $base) {
        & $PSCommandPath -Repository $Repository -Options (@($Options) + @('--base',$choice.Trim()))
        return
    }
    $choice = Read-Host "Delivery local / pr-only / pr-merge / direct [$mode]"
    if ($choice) { $mode = $choice.Trim().ToLowerInvariant() }
    if ($mode -in @('pr-only','pr-merge','pr') -and -not $checks.Count -and -not $install -and -not $ciOnly) {
        $ciOnly = (Read-Host 'Run project tests only on GitHub CI? [Y/n]') -notmatch '^(n|no)$'
    }
    if (-not $ciOnly -and -not $checks.Count) {
        $hint = if ($suggestions.Count) { 'Trusted check numbers (e.g. 1,2) or a command' } else { 'Trusted project check command' }
        $choice = (Read-Host "$hint (Enter for targeted worker checks)").Trim()
        if ($choice -match '^\d+(?:\s*,\s*\d+)*$') {
            foreach ($item in $choice.Split(',')) {
                $index = [int]$item - 1
                if ($index -lt 0 -or $index -ge $suggestions.Count) { throw 'Unknown check number. Nothing written.' }
                if (-not $checks.Contains($suggestions[$index])) { $checks.Add($suggestions[$index]) }
            }
        } elseif ($choice) { $checks.Add($choice) }
    }
    $providers = @('claude','codex','google' | Where-Object { Test-FactoryProviderAllowed $settings $_ })
    if (-not $reviewerRuntime -and -not $reviewerModel) {
        Write-Output 'An independent reviewer is optional. The scheduler sends it the requirements, plan, issue discussion, worker notes and full diff of each new task.'
        Write-Output 'It needs a provider approved for that data and an explicit model ID. Press Enter to keep the in-session review.'
        $reviewerRuntime = (Read-Host "Independent reviewer none / $($providers -join ' / ') [none]").Trim().ToLowerInvariant()
    }
    if ($reviewerRuntime -and $reviewerRuntime -ne 'none') {
        if ($reviewerRuntime -cnotin $providers) { throw "Unknown reviewer '$reviewerRuntime'. Choose none, $($providers -join ', '). Nothing written." }
        if (-not $reviewerModel) { $reviewerModel = (Read-Host "Model ID for the $reviewerRuntime reviewer").Trim() }
        if ($reviewerRuntime -eq 'google' -and -not $googleProject) { $googleProject = (Read-Host 'Google Cloud project ID').Trim() }
    }
    Set-SetupReviewer
}
if ($mode -notin @('local','pr-only','pr-merge','pr','direct')) { throw 'Invalid delivery mode.' }
if ($mode -eq 'pr-merge') { $mode = 'pr' }
Assert-SetupFlags
if ($mode -in @('pr-only','pr') -and -not $slug) { throw 'PR delivery requires a github.com origin.' }
if ($base -cnotin $branches) {
    Write-Warning "No local tracking ref for origin/$base. Fetch the branch first."
    if (-not $dryRun) { throw 'The worker needs a remote base. No config was written.' }
}
$verification = if ($ciOnly) { 'ci' } else { 'targeted' }
$dependencies = if ($install) { 'auto' } else { 'none' }
$preview = $stack -eq 'laravel' -and -not $ciOnly
$profile = [pscustomobject]@{
    version = 1; stack = $stack; verification = $verification; dependencies = $dependencies
    checks = @($checks)
}
if ($ciOnly -and $install) { Set-FactoryProperty $profile 'installScripts' $installScripts }
$settings.repo = if ($slug) { ($slug -split '/')[-1] } else { Split-Path $root -Leaf }
$settings.developmentBranch = $base
$settings.publication.mode = $mode
$settings.autoPushDevelopment = $mode -eq 'direct'
$settings.preview.enabled = $preview
$settings.ide.phpstormWorktreeProject = $false
$settings.copyIgnoredFiles = @()
if ($ciOnly) {
    $settings.workerRequiredChecks = @('Run git diff --check after sync. Report project tests as deferred until the PR exists. A clean diff is not test execution.')
}
if ($mode -eq 'direct') { $settings.integrationTestCommands = @($checks) }
Set-FactoryProperty $settings 'projectProfile' $profile
Write-Output "Plan: $stack | origin/$base | $mode | verification: $verification | dependencies: $dependencies | preview: $preview"
Write-Output "Local project checks: $($checks -join ', ')"
if ($install) {
    if ($ciOnly -and -not $installScripts) {
        Write-Output 'Dependencies: Composer and npm install from committed lock files in each worktree. Install scripts and Composer plugins: off.'
        Write-Output 'Packages that need a postinstall step or a plugin stay incomplete. Add --install-scripts to run that code with your permissions.'
    } else {
        Write-Output 'Dependencies: Composer and npm install from committed lock files in each worktree. This can run package lifecycle scripts.'
        Write-Output 'Each sync installs from the worker branch, so scripts changed by a worker can run with your permissions, outside the worker permission mode.'
        if ($ciOnly) { Write-Output 'Install scripts and Composer plugins: on. Factory refuses an install when the task itself changes their declarations. This is not a sandbox.' }
    }
    Write-Output "Composer and npm receive a fixed list of environment variables. If an install needs another one, such as NPM_TOKEN, add its name to installEnvironment with 'factory config edit'."
    if ($ciOnly) { Write-Output 'Installed packages serve Git hooks. Project tests still run only on GitHub CI.' }
}
Write-Output $(switch ($mode) {
    'local' { 'Retain the reviewed local branch. No remote writes.' }
    'pr-only' { 'Push a worker branch and open a PR on approved review. Observe CI. Only the team merges.' }
    'pr' { 'Push a worker branch and open a PR on approved review. GO authorizes merge after CI.' }
    'direct' { "GO authorizes a direct push to origin/$base after checks." }
})
if ($mode -in @('pr-only','pr')) { Write-Output (Get-FactoryPrePushHook -Checkout $root -RepositoryRoot $root -Config $settings).detail }
$route = Get-FactoryReviewRoute $settings
Write-Output "Review: $($route.who)"
Write-Output "Review evidence: $($route.evidence)"
Write-Output "After review: $($route.publication)"
Write-Output 'Automatic start (--auto) only skips the plan discussion. It never selects a reviewer.'
if ($route.reviewer) { Write-Output 'No model was called. Provider access is unverified until the first review.' }
else { Write-Output 'To add a reviewer: --reviewer claude|codex|google --reviewer-model MODEL_ID (google also needs --google-project ID).' }
if ($interactive) { $Yes = (Read-Host 'Save these private project settings? [y/N]') -match '^(yes|y)$' }
if ($dryRun -or -not $Yes) { Write-Output 'Nothing written. Confirm interactively or supply --yes.'; return }

$lock = Enter-FactoryMutex -ProjectKey $context.projectKey
try {
    if ((Test-Path -LiteralPath $context.configPath) -or (Test-Path -LiteralPath $context.statePath)) {
        throw 'Existing project state detected. Nothing overwritten.'
    }
    Write-FactoryJsonAtomic $context.configPath $settings
} finally { Exit-FactoryMutex $lock }
Write-Output "Saved $($context.configPath). Next: factory start"

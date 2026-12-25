#requires -Version 7.6
# Read-only pre-push diagnosis. Dot-source after factory-common.ps1.
# Reads hook text as data. Never runs a hook, a package script or an installer.

$script:FactoryHookTools = @{}
foreach ($name in 'run-s','run-p','npm-run-all','lint-staged','eslint','prettier','stylelint','tsc','jest','vitest','commitlint','turbo','nx','gulp','grunt','wp-scripts') {
    $script:FactoryHookTools[$name] = 'node_modules/.bin'
}
foreach ($name in 'phpcs','phpcbf','phpstan','phpunit','pest','pint','psalm','php-cs-fixer','parallel-lint','codecept','rector') {
    $script:FactoryHookTools[$name] = 'vendor/bin'
}
foreach ($name in 'npm','npx','yarn','pnpm','node','php','composer') { $script:FactoryHookTools[$name] = '' }
# The limit on assignments keeps a line of repeated starts from being rescanned.
$script:FactoryHookStart = '(?m)(?:^|&&|\|\|?|;|\(|!|\b(?:then|do|else|if|exec|time) ) *(?:\w+=\S* +){0,8}'

function Format-FactoryHookNames {
    # Repository names are untrusted text. Show few, and only plain short ones.
    param([string[]]$Names)
    $plain = @($Names -cmatch '\A[A-Za-z0-9_./@+-]{1,80}\z' | Select-Object -First 3)
    $rest = $Names.Count - $plain.Count
    if (-not $plain.Count) { return "$rest unusual name$(if ($rest -ne 1) { 's' })" }
    return "$($plain -join ', ')$(if ($rest) { " and $rest more" })"
}

function Limit-FactoryHookItems {
    param([string[]]$Items, [string]$Separator = ', ')
    return "$(@($Items | Select-Object -First 3) -join $Separator)$(if ($Items.Count -gt 3) { " and $($Items.Count - 3) more" })"
}

function Get-FactoryHookWorkerNote {
    # This text becomes a worker instruction, so it holds no name from the repository.
    param($Result)
    $finding = if ($Result.status -eq 'missing') { "$($Result.count) missing requirement(s)" } else { "$($Result.count) point(s) that need a manual check" }
    return "Factory checked the pre-push hook for this worktree and found $finding. The push after review can fail. " +
        'Say so in the result notes and refer the operator to factory inspect for details. ' +
        'Do not edit or bypass the hook, change Factory settings or install dependencies for it unless the operator asks.'
}

function Read-FactoryHookText {
    # Returns null above the limit. A symlink can report its own length, so count bytes.
    param([string]$Path, [int]$Limit)
    $buffer, $size = [byte[]]::new($Limit + 1), 0
    $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
    try {
        while ($size -lt $buffer.Length -and ($read = $stream.Read($buffer, $size, $buffer.Length - $size))) { $size += $read }
    } finally { $stream.Dispose() }
    if ($size -gt $Limit) { return $null }
    return [IO.StreamReader]::new([IO.MemoryStream]::new($buffer, 0, $size)).ReadToEnd()
}

function Read-FactoryHookScript {
    # Returns shell text, or null when the file cannot be read as a shell script.
    param([string]$Path)
    try { $text = Read-FactoryHookText $Path 65536 } catch { return $null }
    if ($null -eq $text -or $text.Contains([char]0) -or $text -match '\A#!(?![^\r\n]*\b(?:ba|da|z|k)?sh\b)') { return $null }
    return $text
}

function Remove-FactoryHookHereDocuments {
    # One pass over the lines. Text without its end marker stays.
    param([string]$Code)
    if (-not $Code.Contains('<<')) { return $Code }
    $lines, $last, $end = $Code.Split("`n"), [Collections.Generic.Dictionary[string,int]]::new(), $null
    for ($i = 0; $i -lt $lines.Count; $i++) { $last[$lines[$i].Trim()] = $i }
    $kept = for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($null -ne $end) { if ($lines[$i].Trim() -ceq $end) { $end = $null }; continue }
        $match = [regex]::Match($lines[$i], '(?<!<)<<(?!<)-? ?(["'']?)(\w+)\1')
        $position = 0
        if ($match.Success -and $last.TryGetValue($match.Groups[2].Value, [ref]$position) -and $position -gt $i) {
            $end = $match.Groups[2].Value
            $lines[$i].Remove($match.Index, $match.Length)
        } else { $lines[$i] }
    }
    return $kept -join "`n"
}

function ConvertTo-FactoryHookCode {
    # Reduce common spellings of the checkout root to "./". Drop text that is not
    # code, blank lines and repeated lines. Returns null when a line is too long:
    # later patterns take time proportional to its square. HookDirectory is the
    # folder of the file being read, and empty for a package script.
    param([string]$Text, [string]$Checkout, [string]$HookDirectory)
    $code = $Text -replace '\r','' -replace '\\\n',' ' -replace '\\(?=[\w.])','/' -replace '[^\S\n]+',' ' -replace '\n\s+',"`n"
    foreach ($line in $code.Split("`n")) { if ($line.Length -gt 2000) { return $null } }
    $code = (Remove-FactoryHookHereDocuments $code) -replace '(?m)(^|\s)#.*$','$1'
    $code = $code -replace '\b(echo|printf) (?:"[^"]*"|''[^'']*'')','$1'
    $code = $code -replace '\$\( ?git rev-parse --show-toplevel[^()]*\)|\$\(pwd\)|\$\{?PWD\b\}?','.'
    $names = @([regex]::Matches($code, '(?m)^ ?(?:export |readonly |local )?(\w+)=["'']?\.["'']? ?$') |
        ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique -First 50) -join '|'
    if ($names) { $code = $code -replace "\`$(?:\{(?:$names)\}|(?:$names)\b)",'.' }
    if ($HookDirectory) { $code = $code -replace '\$\(dirname (?:-- )?"?\$\{?0\}?"?\)|\$\{0%/\*\}',$HookDirectory.Replace('\','/').TrimEnd('/').Replace('$','$$') }
    $root = $Checkout.Replace('\','/').TrimEnd('/') -replace '\s+',' '
    foreach ($prefix in $root, ($root -replace '^([A-Za-z]):','/$1')) {
        $code = $code -replace "(?i)(?<![\w/])$([regex]::Escape($prefix))(?=[/`"'\s]|`$)",'.'
    }
    $code = ($code -replace '(["''])\.\1(?=/)','.' -replace '\n\s+',"`n").Trim()
    $lines = [Linq.Enumerable]::ToArray([Linq.Enumerable]::Distinct([string[]]$code.Split("`n")))
    foreach ($line in $lines) { if ($line.Length -gt 2000) { return $null } }
    return $lines -join "`n"
}

function Find-FactoryHookMatches {
    param([string]$Code, [string]$Pattern, [Collections.Generic.List[string]]$Unknown)
    $count = 0
    foreach ($match in [regex]::Matches($Code, $Pattern)) {
        if (++$count -gt 200) { $Unknown.Add('it has too many commands to check'); break }
        $match
    }
}

function Get-FactoryHookReferences {
    # Path is null when the script builds it from something we cannot resolve.
    param([string]$Code, [string]$Pattern, [string]$Checkout, [Collections.Generic.List[string]]$Unknown)
    foreach ($match in Find-FactoryHookMatches $Code "$Pattern(?![\w.-])" $Unknown) {
        $start = if ($match.Index) { $Code.LastIndexOf([char]10, $match.Index - 1) + 1 } else { 0 }
        $line = $Code.Substring($start, $match.Index - $start)
        # Matching backwards from the end of the line prefix takes one pass.
        $folder = [regex]::Match($line, '(?:[\w.@+-]+/)*\z', 'RightToLeft').Value
        $line = $line.Substring(0, $line.Length - $folder.Length)
        $open = @('"',"'" | Where-Object { $line.Split($_).Count % 2 -eq 0 } | Select-Object -First 1)
        $lead = if ($open.Count) { $line.Split($open[0])[-1] } else { ($line -split '(?<!\\)[\s=(;&|]|["'']')[-1] }
        [pscustomobject]@{
            match = $match
            isPath = "$folder$($match.Value)".Contains('/') -or $lead.EndsWith('/')
            path = if (-not $lead) { [IO.Path]::GetFullPath("$folder$($match.Value)", $Checkout) } else { $null }
        }
    }
}

function Get-FactoryHookSearchFolders {
    # PATH entries inside another checkout do not count. Test each folder once:
    # an entry can point to an absent drive or an unreachable share.
    param([string]$Checkout, [string]$RepositoryRoot)
    foreach ($folder in ([string]$env:PATH).Split([IO.Path]::PathSeparator).Trim('"',' ') | Select-Object -Unique) {
        if ([IO.Path]::IsPathFullyQualified($folder) -and -not (Test-FactoryPathInsideRoot $folder $RepositoryRoot) -and
            -not (Test-FactoryPathInsideRoot $folder $Checkout) -and [IO.Directory]::Exists($folder)) { $folder }
    }
}

function Test-FactoryHookTool {
    # Join-Path would throw for a folder on an absent drive.
    param([string]$Name, [string[]]$Folders)
    $suffixes = if ($IsWindows) { '', '.cmd', '.exe', '.bat' } else { '' }
    foreach ($folder in $Folders) {
        foreach ($suffix in $suffixes) { if ([IO.File]::Exists([IO.Path]::Join($folder, "$Name$suffix"))) { return $true } }
    }
    return $false
}

function Get-FactoryHookRequirements {
    # Follow only literal references to pre-push files and named package scripts.
    # Git does not add node_modules/.bin or vendor/bin to a hook's PATH. npm and
    # Composer do that for their scripts, so each queued text carries its folders.
    param([string]$HookPath, [string]$Checkout)
    $result = [pscustomobject]@{
        tools = [ordered]@{}; targets = [Collections.Generic.List[string]]::new()
        absent = [Collections.Generic.List[string]]::new(); unknown = [Collections.Generic.List[string]]::new(); disabled = $false
    }
    $scripts, $unknown = @{}, $result.unknown
    $queue = [Collections.Generic.Queue[object]]::new()
    $queue.Enqueue(@($HookPath, $null, @()))
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $null = $seen.Add($HookPath)
    $files, $size = 0, 0
    $known = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($folder in 'node_modules/.bin','vendor/bin') { $known[[IO.Path]::GetFullPath($folder, $Checkout)] = $folder }
    while ($queue.Count) {
        $path, $text, $binaries = $queue.Dequeue()
        $directory = if ($null -eq $text) { [IO.Path]::GetDirectoryName($path) }
        if ($null -eq $text) { $text = Read-FactoryHookScript $path }
        if ($null -eq $text) { $unknown.Add("$([IO.Path]::GetFileName($path)) is not a readable shell script"); continue }
        $size += $text.Length
        if (++$files -gt 20 -or $size -gt 131072) { $unknown.Add('it has too many referenced scripts'); break }
        $code = ConvertTo-FactoryHookCode $text $Checkout $directory
        if ($null -eq $code) { $unknown.Add('it has a line that is too long to check'); continue }
        if ($path -eq $HookPath -and $code -match '\Aexit(?: 0)? ?(?:[;\n]|\z)') { $result.disabled = $true; return $result }
        # These can change what a later command resolves to, or skip it.
        $start = $script:FactoryHookStart
        if ($code -match "$start(?:\.|source) ") { $unknown.Add('it sources another script') }
        if ($code -match "${start}cd (?![`"']?\.[`"']?(?:\s|;|&|`$))") { $unknown.Add('it changes directory') }
        foreach ($match in Find-FactoryHookMatches $code '\bPATH=("[^"\n]*"|''[^''\n]*''|[^\s;&|]*)' $unknown) {
            foreach ($entry in [Linq.Enumerable]::Distinct([string[]]$match.Groups[1].Value.Trim('"',"'").Split(':'))) {
                if ($entry -in '','$PATH','${PATH}') { continue }
                $folder = ''
                if (-not $known.TryGetValue([IO.Path]::GetFullPath($entry, $Checkout), [ref]$folder)) { $unknown.Add('it changes PATH'); break }
                if ($folder -notin $binaries) { $binaries = @($binaries) + $folder }
            }
        }
        if ($code -match '-[defx] ["'']?\S*\b(?:node_modules|vendor)\b') { $unknown.Add('it tests for installed packages itself') }

        foreach ($reference in Get-FactoryHookReferences $code 'pre-push' $Checkout $unknown) {
            if (-not $reference.isPath) { continue }
            if (-not $reference.path -or -not (Test-FactoryPathInsideRoot $reference.path $Checkout)) {
                $unknown.Add('it refers to a hook file that could not be located in this checkout'); continue
            }
            if (-not $seen.Add($reference.path)) { continue }
            $relative = [IO.Path]::GetRelativePath($Checkout, $reference.path).Replace('\','/')
            if ([IO.File]::Exists($reference.path)) { $result.targets.Add($relative); $queue.Enqueue(@($reference.path, $null, $binaries)) }
            else { $result.absent.Add($relative) }
        }
        $tested = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($match in Find-FactoryHookMatches $code '\b(?:command -v|which|type|hash) ["'']?(?:\S*/)?([\w.-]+)' $unknown) { $null = $tested.Add($match.Groups[1].Value) }
        $calls = @(
            foreach ($reference in Get-FactoryHookReferences $code '(?<directory>node_modules/\.bin|vendor/bin)/(?<name>[\w.-]+)' $Checkout $unknown) {
                $name = $reference.match.Groups['name'].Value
                if ($reference.path -ne [IO.Path]::GetFullPath($reference.match.Value, $Checkout)) { $unknown.Add("the location of $(Format-FactoryHookNames $name) is not known") }
                else { [pscustomobject]@{ name = $name; directory = $reference.match.Groups['directory'].Value; use = 'explicit' } }
            }
            $names = @($script:FactoryHookTools.Keys | ForEach-Object { [regex]::Escape($_) }) -join '|'
            foreach ($match in Find-FactoryHookMatches $code "$start(?<npx>npx --no(?:-install)? )?(?<name>$names)(?=[\s;|&)]|`$)" $unknown) {
                $name = $match.Groups['name'].Value
                $folder = $script:FactoryHookTools[$name]
                # npx looks in node_modules/.bin only.
                $lookup = $folder -in $binaries -or ($match.Groups['npx'].Success -and $folder -eq 'node_modules/.bin')
                [pscustomobject]@{ name = $name; directory = $folder; use = if ($folder -and -not $lookup) { 'bare' } else { 'lookup' } }
            }
        )
        foreach ($call in $calls) {
            if ($tested.Contains($call.name)) {
                $unknown.Add("it tests for $(Format-FactoryHookNames $call.name) itself")
            } elseif (-not $result.tools.Contains("$($call.use) $($call.name)")) {
                if ($result.tools.Count -ge 20) { $unknown.Add('it calls too many tools to check'); break }
                $result.tools["$($call.use) $($call.name)"] = $call
            }
        }
        $runner = "$start(?<m>npm|yarn|pnpm|composer)(?: --?[\w-]+)*(?<run> (?:run-script|run))?(?: --?[\w-]+)* (?<s>[\w:.-]+)"
        foreach ($match in Find-FactoryHookMatches $code $runner $unknown) {
            $manager, $name = $match.Groups['m'].Value, $match.Groups['s'].Value
            if ($manager -eq 'npm' -and -not $match.Groups['run'].Success -and $name -notin 'test','start') { continue }
            $manifest = if ($manager -eq 'composer') { 'composer.json' } else { 'package.json' }
            if (-not $scripts.ContainsKey($manifest)) {
                $scripts[$manifest] = $null
                $file = [IO.FileInfo]::new([IO.Path]::Join($Checkout, $manifest))
                try {
                    if ($file.LinkTarget) { throw 'Setup does not read a linked manifest.' }
                    if ($file.Exists) {
                        $json = Read-FactoryHookText $file.FullName 524288
                        if ($null -eq $json) { throw 'The manifest is too large.' }
                        $scripts[$manifest] = ($json | ConvertFrom-Json -AsHashtable)['scripts']
                    }
                } catch { $unknown.Add("$manifest could not be read") }
            }
            $table = $scripts[$manifest]
            if ($table -is [Collections.IDictionary] -and $table.Contains($name) -and $seen.Add("$manager $name")) {
                $folder = if ($manager -eq 'composer') { 'vendor/bin' } else { 'node_modules/.bin' }
                $queue.Enqueue(@("$manager $name", (@($table[$name]) -join "`n"), (@($binaries) + $folder)))
            }
        }
    }
    return $result
}

function Get-FactoryPrePushHook {
    # A diagnostic must not fail setup, doctor or a launch. The reason names only
    # the error type because a message can quote repository text.
    param(
        [Parameter(Mandatory = $true)][string]$Checkout, [Parameter(Mandatory = $true)][string]$RepositoryRoot,
        $Config, [ValidateSet('repository','worker')][string]$Scope = 'repository'
    )
    try { return Resolve-FactoryPrePushHook -Checkout $Checkout -RepositoryRoot $RepositoryRoot -Config $Config -Scope $Scope }
    catch {
        return [pscustomobject]@{
            status = 'unverified'; count = 1
            detail = "Pre-push hook: the check stopped with $($_.Exception.GetBaseException().GetType().Name). Unverified. Confirm by hand that the hook can run in a worker worktree."
        }
    }
}

function Resolve-FactoryPrePushHook {
    # Scope repository describes the open checkout; scope worker is authoritative
    # for one worktree. Status is none, found, missing or unverified.
    param([string]$Checkout, [string]$RepositoryRoot, $Config, [string]$Scope)
    $Checkout = [IO.Path]::GetFullPath($Checkout).TrimEnd('\','/')
    $git = {
        param([string[]]$Arguments)
        $run = Invoke-FactoryNativeProcess git (@('-c','core.fsmonitor=false') + $Arguments) -WorkingDirectory $Checkout -TimeoutSeconds 15
        if ($run.exitCode) { throw 'Git could not read the hook configuration.' }
        $run.stdout
    }
    try {
        $hook = [IO.Path]::GetFullPath((& $git @('rev-parse','--git-path','hooks/pre-push')), $Checkout)
        $tracked = @((& $git @('ls-files','-z','--','pre-push','*/pre-push')).Split([char]0) | Where-Object { $_ })
    } catch { return [pscustomobject]@{ status = 'unverified'; count = 1; detail = "Pre-push hook could not be resolved: $($_.Exception.Message)" } }
    # Git for Windows also accepts pre-push.exe.
    if ($IsWindows -and -not [IO.File]::Exists($hook) -and [IO.File]::Exists("$hook.exe")) { $hook += '.exe' }
    $place = if (Test-FactoryPathInsideRoot $hook $Checkout) { [IO.Path]::GetRelativePath($Checkout, $hook).Replace('\','/') } else { $hook }
    $label = $place -replace '[^\p{L}\p{N} ./\\:@+_~()-]','?'
    if ($label.Length -gt 200) { $label = "...$($label.Substring($label.Length - 200))" }
    $active = [IO.File]::Exists($hook) -or [IO.Directory]::Exists($hook)
    if ($active -and -not $IsWindows) { $active = [bool]([IO.File]::GetUnixFileMode($hook) -band [IO.UnixFileMode]'UserExecute,GroupExecute,OtherExecute') }
    $needs = if ($active) { Get-FactoryHookRequirements $hook $Checkout }
    $targets = @(if ($active) { $needs.targets })
    $unused = @($tracked | Where-Object { $_ -ne $place -and $_ -notin $targets })
    $unusedText = if ($unused.Count) { " Git does not run the tracked $(Format-FactoryHookNames $unused) directly." }
    if (-not $active -or $needs.disabled) {
        $reason = if ($active) { "$label exits immediately" } else { "none active (Git looks for $label)" }
        return [pscustomobject]@{ status = 'none'; count = 0; detail = "Pre-push hook: $reason.$unusedText" }
    }

    # Legacy configurations without a profile install dependencies automatically.
    $installs = (Get-FactoryNestedValue (Get-FactoryNestedValue $Config 'projectProfile') 'dependencies' 'auto') -eq 'auto'
    $copied = @(Get-FactoryNestedValue $Config 'copyIgnoredFiles' @() | ForEach-Object { ([string]$_).Replace('\','/').Trim('/') })
    $found, $missing, $later, $bare = @(), @(), @(), @()
    $folders = @(Get-FactoryHookSearchFolders $Checkout $RepositoryRoot)
    $places = @($needs.tools.Values | Where-Object directory | ForEach-Object { "$($_.directory)/$($_.name)" } | Select-Object -Unique)
    $committed = @(if ($Scope -eq 'repository' -and $places.Count) { (& $git (@('ls-files','-z','--') + $places)).Split([char]0) })
    foreach ($tool in $needs.tools.Values) {
        $name = Format-FactoryHookNames $tool.name
        $onPath = $tool.use -ne 'explicit' -and (Test-FactoryHookTool $tool.name $folders)
        $local = $tool.directory -and (Test-FactoryHookTool $tool.name ([IO.Path]::Join($Checkout, $tool.directory)))
        $prepared = $tool.directory -and ($installs -or $tool.directory -in $copied -or $tool.directory.Split('/')[0] -in $copied)
        if ($Scope -eq 'repository' -and $local -and -not $onPath -and -not $prepared -and
            "$($tool.directory)/$($tool.name)" -notin $committed) {
            $missing += "$name (only in this checkout's $($tool.directory), which a worker worktree does not receive$(if ($tool.use -eq 'bare') { ' and Git does not add to PATH' }))"
        } elseif ($onPath -or ($local -and $tool.use -ne 'bare')) { $found += $name }
        elseif ($local) { $bare += "$name is present in $($tool.directory), but the hook calls it by bare name" }
        elseif ($Scope -eq 'repository' -and $prepared) { $later += $name }
        else { $missing += "$name (not in $(if ($tool.use -eq 'explicit') { "this checkout's $($tool.directory)" } elseif ($tool.directory) { "this checkout's $($tool.directory) or on PATH" } else { 'PATH' }))" }
    }
    $missing, $found, $later = @($missing | Select-Object -Unique), @($found | Select-Object -Unique), @($later | Select-Object -Unique)
    $absent = @($needs.absent)
    $unknown = @($needs.unknown | Select-Object -Unique)
    $reasons = $unknown + $bare
    $text = "Pre-push hook: Git runs $label$(if ($targets.Count) { ", which refers to $(Format-FactoryHookNames $targets)" }).$unusedText"
    if ($absent.Count) { $text += " It refers to $(Format-FactoryHookNames $absent), which this checkout does not contain." }
    if ($missing.Count) { $text += " $(if ($unknown.Count) { 'Possibly missing' } else { 'Missing' }): $(Limit-FactoryHookItems $missing)." }
    if ($later.Count) { $text += " Not installed in this checkout: $(Limit-FactoryHookItems $later). Factory prepares dependencies in the worktree and checks again there." }
    if ($found.Count) { $text += " Found: $(Limit-FactoryHookItems $found)." }
    $status = if (($missing.Count -or $absent.Count) -and -not $unknown.Count) { 'missing' }
        elseif ($reasons.Count -or $later.Count -or $missing.Count -or -not $found.Count) { 'unverified' } else { 'found' }
    if ($status -eq 'unverified' -or $reasons.Count) {
        $text += " Unverified$(if ($reasons.Count) { ": $(Limit-FactoryHookItems $reasons '; ')" } else { ': its requirements cannot be inferred' })."
    } else { $text += ' Other commands in the hook were not checked.' }
    if ($Scope -eq 'repository' -and -not $installs -and $status -ne 'found') {
        $text += ' Factory does not install dependencies for this project, so the first push from a worker worktree can fail after review.'
    }
    if ($status -ne 'found') {
        $text += " Before review, $(if ($Scope -eq 'worker') { 'prepare this worktree' } else { 'prepare each worker worktree' }) or confirm by hand that the hook can run there."
        if (-not $installs) { $text += ' For lockfile-based installs set projectProfile.dependencies to auto with factory config edit, or use --install in a new setup. A CI-only project can do this too (--ci-only --install); it installs without scripts by default.' }
    }
    $count = if ($status -eq 'missing') { $missing.Count + $absent.Count } else { [Math]::Max(1, $missing.Count + $absent.Count + $reasons.Count + $later.Count) }
    return [pscustomobject]@{ status = $status; count = $(if ($status -eq 'found') { 0 } else { $count }); detail = $text }
}

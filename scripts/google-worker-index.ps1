#requires -Version 7.6
Set-StrictMode -Version 2.0

# Only a loopback port is configurable. The model cannot select an endpoint,
# method, path glob, project or IDE action.
function New-GoogleWorkerIndex {
    param($Context, [string]$Worktree, [string[]]$Roots, [int]$Port)
    if (-not $Port -or -not $Roots.Count) { return $null }
    if ($Port -lt 1024 -or $Port -gt 65535) { throw 'Invalid PhpStorm MCP port.' }
    $container = [IO.Path]::GetFullPath($Context.worktreeContainer)
    $prefix = [IO.Path]::GetRelativePath($container,[IO.Path]::GetFullPath($Worktree)).Replace('\','/')
    if ($prefix -cnotmatch '\A[A-Za-z0-9_.-]+/worker-[A-Za-z0-9_.-]+\z' -or
        -not $prefix.StartsWith($Context.projectKey + '/', [StringComparison]::Ordinal) -or
        -not (Test-FactorySamePath ([IO.Path]::GetDirectoryName($Worktree)) $Context.worktreeRoot)) {
        throw 'Google worker: invalid index scope.'
    }
    $patterns = @(foreach ($root in $Roots) {
        if (-not (Test-GoogleWorkerPath $root)) { throw 'Google worker: invalid index directory.' }
        "$prefix/$root/**"
    })
    return [pscustomobject]@{
        uri="http://127.0.0.1:$Port/stream"; project=$container; prefix="$prefix/"
        patterns=$patterns; available=$true; hits=0; fallbacks=0
        lastTool=''; symbolAvailable=$true; textAvailable=$true; definitionAvailable=$true
    }
}

function Invoke-PhpStormWorkerRpc {
    param($Client, [string]$Method, $Parameters, [int]$Id = 0)
    $body = [ordered]@{jsonrpc='2.0';method=$Method;params=$Parameters}
    if ($Id) { $body.id=$Id }
    $reply = Invoke-WebRequest -Method Post -Uri $Client.uri -Headers $Client.headers -NoProxy -MaximumRedirection 0 -TimeoutSec 6 -ContentType 'application/json; charset=utf-8' -Body ($body | ConvertTo-Json -Depth 10 -Compress)
    if ($Method -eq 'initialize' -and $reply.Headers['Mcp-Session-Id']) {
        $Client.headers['Mcp-Session-Id'] = [string]$reply.Headers['Mcp-Session-Id'][0]
    }
    if (-not $Id) { return }
    $content = if ($reply.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($reply.Content) } else { [string]$reply.Content }
    if ($content.Length -gt 1000000) { throw 'PhpStorm result too large.' }
    $messages = if ([string]$reply.Headers['Content-Type'] -match 'text/event-stream') {
        ($content -split '\r?\n') | Where-Object { $_ -match '^data:\s*\{' } | ForEach-Object { $_ -replace '^data:\s*','' }
    } else { $content }
    foreach ($message in $messages) {
        $record = $message | ConvertFrom-Json -DateKind String -Depth 30
        if ((Get-FactoryNestedValue $record 'id') -eq $Id -and $record.PSObject.Properties['result']) {
            return $record.result
        }
    }
    throw 'Missing PhpStorm reply.'
}

function Invoke-PhpStormWorkerSearch {
    param($Index, [ValidateSet('search_text','search_symbol','get_symbol_info')][string]$Tool,
        [string]$Query, [int]$Line, [int]$Column)
    $client = @{uri=$Index.uri;headers=@{Accept='application/json, text/event-stream'}}
    try {
        $info = Invoke-PhpStormWorkerRpc $client 'initialize' @{
            protocolVersion='2025-06-18';capabilities=@{};clientInfo=@{name='factory-google-worker';version='1'}
        } 1
        if ($info.serverInfo.name -notmatch 'PhpStorm' -or $info.protocolVersion -notin @('2025-06-18','2025-03-26','2025-11-25')) {
            throw 'Unexpected PhpStorm MCP server.'
        }
        $client.headers['MCP-Protocol-Version'] = $info.protocolVersion
        Invoke-PhpStormWorkerRpc $client 'notifications/initialized' @{}
        if ($Tool -eq 'get_symbol_info') {
            $arguments = @{projectPath=$Index.project;filePath=$Index.prefix+$Query;line=$Line;column=$Column}
        } else {
            $arguments = @{projectPath=$Index.project;paths=$Index.patterns;q=$Query;limit=200}
            if ($Tool -eq 'search_symbol') { $arguments.include_external = $false }
        }
        $result = Invoke-PhpStormWorkerRpc $client 'tools/call' @{name=$Tool;arguments=$arguments} 2
        if (Get-FactoryNestedValue $result 'isError' $false) { throw 'PhpStorm tool unavailable.' }
        $value = Get-FactoryNestedValue $result 'structuredContent'
        if (-not $value) { $value = $result.content[0].text | ConvertFrom-Json -DateKind String -Depth 12 }
        if (Get-FactoryNestedValue $value 'partialResultReason') { throw 'Partial PhpStorm results.' }
        if ($Tool -eq 'get_symbol_info') { return Get-FactoryNestedValue $value 'symbolInfo' $value }
        if ($value.items -isnot [array] -or (Get-FactoryNestedValue $value 'more')) { throw 'Partial PhpStorm results.' }
        return $value
    } finally {
        if ($client.headers['Mcp-Session-Id']) {
            try {
                $null = Invoke-WebRequest -Method Delete -Uri $client.uri -Headers $client.headers -NoProxy -MaximumRedirection 0 -TimeoutSec 3 -SkipHttpErrorCheck
            } catch { Write-Verbose 'PhpStorm session close unavailable.' }
        }
    }
}

function ConvertTo-GoogleWorkerIndexPath {
    param($Session, [string]$Relative)
    $relative = $Relative.Replace('\','/')
    if (-not $relative.StartsWith($Session.index.prefix,[StringComparison]::Ordinal)) { return }
    $path = $relative.Substring($Session.index.prefix.Length)
    if ($Session.catalog.Contains($path)) { return $path }
}

function Find-GoogleWorkerLocalDeclaration {
    param($Session, [string]$Path, [int]$Line, [int]$Column)
    # Duplicate namespaces across sibling checkouts can make the IDE return
    # documentation alone. Never infer a path from documentation or HTML.
    if (-not $Session.index.symbolAvailable -or -not $Session.ContainsKey('sources') -or
        -not $Session.sources.Contains($Path)) { return }
    $lines = $Session.sources[$Path] -split '\r?\n'
    if ($Line -gt $lines.Count) { return }
    $name = foreach ($token in [regex]::Matches($lines[$Line-1], '[A-Za-z_][A-Za-z0-9_]*')) {
        if ($token.Index -lt $Column -and $Column -le $token.Index + $token.Length) { $token.Value }
    }
    if (-not $name -or $name.Length -gt 128) { return }
    $locations = [Collections.Generic.List[object]]::new()
    $null = Find-GoogleWorkerIndexedPaths $Session $name -Symbol -Locations $locations
    if ($Session.index.lastTool -ne 'search_symbol' -or $locations.Count -ne 1) { return }
    $hit = $locations[0]
    if (-not $Session.sources.Contains($hit.path)) { return }
    $source = $Session.sources[$hit.path] -split '\r?\n'
    if ($hit.line -gt $source.Count -or
        $source[$hit.line-1] -notmatch "^\s*(?:(?:public|private|protected|final|abstract|static|readonly)\s+)*(?:class|interface|trait|enum|function)\s+&?$name\b") {
        return
    }
    Write-Host 'Google worker PhpStorm found one local declaration candidate'
    return @{path=$hit.path;line=$hit.line;source='search_symbol';candidate=$true}
}

function Find-GoogleWorkerDeclaration {
    param($Session, $Path, $Line, $Column)
    $unavailable = @{error='No scoped declaration. Search for the symbol by name.'}
    if (-not $Session.index -or -not $Session.index.available -or $Path -isnot [string] -or
        -not $Session.catalog.Contains($Path)) { return $unavailable }
    foreach ($number in @($Line,$Column)) {
        if (($number -isnot [long] -and $number -isnot [int]) -or $number -lt 1 -or $number -gt 1000000) {
            return $unavailable
        }
    }
    try {
        $symbol = $null
        if ($Session.index.definitionAvailable) {
            try { $symbol = Invoke-PhpStormWorkerSearch $Session.index 'get_symbol_info' $Path $Line $Column }
            catch {
                if ($_.Exception.Message -ceq 'PhpStorm tool unavailable.') { $Session.index.definitionAvailable=$false }
                elseif ($_.Exception.Message -cne 'Partial PhpStorm results.') { throw }
            }
        }
        if ($symbol -and (Get-FactoryNestedValue $symbol 'declarationFile')) {
            $file = ConvertTo-GoogleWorkerIndexPath $Session $symbol.declarationFile
            $start = Get-FactoryNestedValue $symbol 'declarationLine'
            if ($file -and ($start -is [long] -or $start -is [int]) -and $start -ge 1 -and $start -le 1000000) {
                # Discard documentation and declaration text from the IDE.
                Write-Host 'Google worker PhpStorm resolved a tracked declaration'
                return @{path=$file;line=$start}
            }
        } else {
            $local = Find-GoogleWorkerLocalDeclaration $Session $Path $Line $Column
            if ($local) { return $local }
        }
    } catch { $Session.index.available=$false }
    return $unavailable
}

function Find-GoogleWorkerIndexedPaths {
    param($Session, [string]$Query, [switch]$Symbol, $Locations)
    $index = $Session.index
    if (-not $index -or -not $index.available -or -not $Query) { return }
    $index.lastTool = ''
    $tool = if ($Symbol -and $index.symbolAvailable) { 'search_symbol' } else { 'search_text' }
    $reason = 'no scoped matches'
    try {
        if ($tool -eq 'search_symbol') {
            # PhpStorm can find a PHP reference by text and resolve its
            # declaration even when the symbol provider has no entries.
            try { $result = Invoke-PhpStormWorkerSearch $index $tool $Query }
            catch {
                if ($_.Exception.Message -ceq 'PhpStorm tool unavailable.') { $index.symbolAvailable=$false }
                elseif ($_.Exception.Message -cne 'Partial PhpStorm results.') { throw }
                $result = $null
            }
            if ($null -eq $result -or $result.items.Count -eq 0) {
                Write-Host 'Google worker PhpStorm search_symbol has no complete result, falling back to literal search'
                $tool = 'search_text'
            }
        }
        if ($tool -eq 'search_text') {
            if (-not $index.textAvailable) { $index.fallbacks++; return }
            $result = Invoke-PhpStormWorkerSearch $index $tool $Query
        }
        $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($item in $result.items) {
            $path = ConvertTo-GoogleWorkerIndexPath $Session $item.filePath
            if (-not $path) { continue }
            $null = $paths.Add($path)
            if ($null -ne $Locations) {
                $line = Get-FactoryNestedValue $item 'startLine'
                $column = Get-FactoryNestedValue $item 'startColumn'
                if ($line -is [int] -or $line -is [long]) {
                    if (($column -is [int] -or $column -is [long]) -and $line -ge 1 -and $line -le 1000000 -and $column -ge 1 -and $column -le 1000000) {
                        $Locations.Add(@{path=$path;line=$line;column=$column})
                    }
                }
            }
        }
        if ($paths.Count) {
            $index.hits++
            $index.lastTool = $tool
            Write-Host "Google worker PhpStorm $tool matched $($paths.Count) tracked files"
            return $paths
        }
    } catch {
        # The IDE can return diagnostics containing other project paths.
        # Discard them and do not reconnect on every subsequent turn.
        $reason = switch ($_.Exception.Message) {
            'Partial PhpStorm results.' { 'incomplete response' }
            'PhpStorm tool unavailable.' { 'tool unavailable' }
            'Unexpected PhpStorm MCP server.' { 'unsupported server' }
            'Missing PhpStorm reply.' { 'missing response' }
            default { 'transport or response error' }
        }
        if ($reason -eq 'tool unavailable') { $index.textAvailable=$false }
        elseif ($reason -ne 'incomplete response') { $index.available=$false }
    }
    $index.fallbacks++
    Write-Host "Google worker PhpStorm $tool ($reason), using Git"
}

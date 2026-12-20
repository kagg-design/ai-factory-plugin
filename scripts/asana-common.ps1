#requires -Version 7.6
# Shared Asana transport for the optional board integration. Never serialize the PAT.
function Get-FactoryAsanaToken {
    param($Config)
    $name = [string]$Config.asana.tokenEnv
    if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw 'Invalid Asana token environment variable name.' }
    $value = [Environment]::GetEnvironmentVariable($name)
    if (-not $value) { throw "Asana token environment variable '$name' is empty." }
    return $value
}

function Invoke-FactoryAsana {
    param($Config, [string]$Method = 'GET', [Parameter(Mandatory = $true)][string]$Path, $Data = $null)
    $token = Get-FactoryAsanaToken -Config $Config
    $uri = 'https://app.asana.com/api/1.0' + $Path
    $parameters = @{ Uri = $uri; Method = $Method; Headers = @{ Authorization = "Bearer $token" }; ErrorAction = 'Stop' }
    if ($null -ne $Data) {
        $parameters.ContentType = 'application/json; charset=utf-8'
        $parameters.Body = @{ data = $Data } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30 -Compress
    }
    try { return Invoke-RestMethod @parameters } catch {
        # Web exceptions sometimes embed request details. Only expose status and route.
        $responseProperty = $_.Exception.PSObject.Properties['Response']
        $status = if ($null -ne $responseProperty -and $null -ne $responseProperty.Value) { [int]$responseProperty.Value.StatusCode } else { 'network' }
        throw "Asana $Method $($Path.Split('?')[0]) failed ($status)."
    }
}

function Get-FactoryAsanaPages {
    param($Config, [string]$Path)
    $rows = New-Object Collections.Generic.List[object]
    $nextPath = $Path
    while ($nextPath) {
        $page = Invoke-FactoryAsana -Config $Config -Path $nextPath
        foreach ($row in @($page.data)) { if ($null -ne $row) { $rows.Add($row) } }
        $nextPath = ''
        $nextPage = $page.PSObject.Properties['next_page']
        $uriProperty = if ($null -ne $nextPage -and $null -ne $nextPage.Value) {
            $nextPage.Value.PSObject.Properties['uri']
        } else { $null }
        if ($null -ne $uriProperty -and [string]$uriProperty.Value) {
            $nextUri = [Uri][string]$uriProperty.Value
            if ($nextUri.Host -ne 'app.asana.com' -or $nextUri.AbsolutePath -notlike '/api/1.0/*') { throw 'Asana returned an unexpected pagination URL.' }
            $nextPath = $nextUri.PathAndQuery.Substring('/api/1.0'.Length)
        }
    }
    return $rows.ToArray()
}

function Get-FactoryAsanaField {
    param($Task, [string]$Gid)
    $customFields = $Task.PSObject.Properties['custom_fields']
    if ($null -eq $customFields) { return '' }
    foreach ($field in @($customFields.Value)) {
        if ($null -eq $field) { continue }
        if ([string]$field.gid -eq $Gid) {
            $enumValue = $field.PSObject.Properties['enum_value']
            if ($null -ne $enumValue -and $null -ne $enumValue.Value) { return [string]$enumValue.Value.gid }
            $textValue = $field.PSObject.Properties['text_value']
            if ($null -ne $textValue) { return [string]$textValue.Value }
            return ''
        }
    }
    return ''
}

function Get-FactoryAsanaTask {
    param($Config, [string]$Gid)
    $fields = 'name,completed,custom_fields.gid,custom_fields.name,custom_fields.enum_value.gid,custom_fields.enum_value.name,custom_fields.text_value,modified_at,notes,permalink_url,created_at'
    return (Invoke-FactoryAsana -Config $Config -Path "/tasks/$Gid`?opt_fields=$fields").data
}

function Add-FactoryAsanaComment {
    param($Config, [string]$Gid, [string]$Text)
    return (Invoke-FactoryAsana -Config $Config -Method POST -Path "/tasks/$Gid/stories" -Data @{ text = $Text }).data
}

function Set-FactoryAsanaField {
    param($Config, [string]$Gid, [string]$Field, [string]$Value, [bool]$Completed = $false)
    $fields = @{ $Field = $Value }
    $body = @{ custom_fields = $fields }
    if ($Completed) { $body.completed = $true }
    $null = Invoke-FactoryAsana -Config $Config -Method PUT -Path "/tasks/$Gid" -Data $body
}

function Set-FactoryAsanaDone {
    param($Config, [string]$Gid)
    $fields = @{
        ([string]$Config.asana.fields.factory) = [string]$Config.asana.fields.done
        ([string]$Config.asana.fields.resolution) = [string]$Config.asana.fields.resolutionFixed
    }
    $null = Invoke-FactoryAsana -Config $Config -Method PUT -Path "/tasks/$Gid" -Data @{
        custom_fields = $fields
        completed = $true
    }
}

function Get-FactoryAsanaComments {
    param($Config, [string]$Gid)
    $fields = 'gid,created_at,created_by.gid,resource_subtype,text'
    return @(Get-FactoryAsanaPages -Config $Config -Path "/tasks/$Gid/stories?limit=100&opt_fields=$fields" |
        Where-Object { [string]$_.resource_subtype -eq 'comment_added' } |
        Sort-Object created_at, gid)
}

function Get-FactoryAsanaCommentActor {
    param([string]$Text)
    if ($Text -match '^\s*\[([A-Za-z0-9_.-]+-orchestrator)\]' -or
        $Text -match '^\s*ANSWER \(([A-Za-z0-9_.-]+-orchestrator)\):') {
        return $Matches[1].ToLowerInvariant()
    }
    if ($Text -match '^\s*ANSWER \([^()\r\n]+ via terminal\):') { return 'operator' }
    if ($Text -match '^\s*(?:TAKEN|PICKED UP|QUESTION|DONE|FAILED|MERGE GATE) \(factory\):' -or $Text -match '^\s*\[[^\]\r\n]+\]') { return 'factory' }
    return 'operator'
}

function Get-FactoryVerifiedAsanaCommentActor {
    param([string]$Text, [string]$CreatedByGid, [string]$OperatorGid)
    $actor = Get-FactoryAsanaCommentActor -Text $Text
    if ($actor -eq 'operator' -and (-not $OperatorGid -or $CreatedByGid -ne $OperatorGid)) {
        return 'unverified commenter'
    }
    return $actor
}

function Get-FactoryAsanaTaskRepo {
    param([string]$Notes)
    if ($Notes -match '\A(?:\uFEFF)?[ \t]*Repo:[ \t]*([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)[ \t]*(?:\r?\n|\z)') {
        return $Matches[1].ToLowerInvariant()
    }
    return ''
}

function Get-FactoryRepositorySlug {
    param([string]$Repository, [string]$Remote = 'origin')
    $remoteUrl = (& git -C $Repository remote get-url $Remote 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $remoteUrl) { throw "Could not read Git remote '$Remote' for Asana repo routing." }
    if ([string]$remoteUrl -notmatch '[/:]([^/:]+/[^/:]+?)(?:\.git)?/?$') { throw "Could not identify owner/repo from Git remote '$Remote'." }
    return $Matches[1].ToLowerInvariant()
}

function Get-FactoryRepoName {
    param([string]$Value)
    return (($Value -split '/')[-1] -replace '\.git$', '').ToLowerInvariant()
}

function Get-FactoryOwnRepo {
    param($Config, [string]$Repository)
    $repo = [string](Get-FactoryNestedValue -Target $Config -Name 'repo' -Default '')
    if (-not $repo) {
        try { $repo = Get-FactoryRepositorySlug -Repository $Repository -Remote ([string]$Config.remote) }
        catch { $repo = Split-Path -Leaf $Repository }
    }
    return Get-FactoryRepoName $repo
}

function Get-FactoryAsanaSearchTasks {
    param($Config, [string]$Path, [string]$FallbackPath, [string]$After = '')
    # Search has no next_page. Use the documented created_at cursor with an
    # overlapping millisecond and deduplication. If a timestamp bucket fills a
    # page, use the strongly paginated project listing to avoid dropping ties.
    # -After starts the cursor, so older tasks are not listed at all.
    $rows = @{}; $cursor = $After
    while ($true) {
        $query = $Path + '&limit=100&sort_by=created_at&sort_ascending=true'
        if ($cursor) { $query += '&created_at.after=' + [Uri]::EscapeDataString($cursor) }
        $page = @(Get-FactoryAsanaPages -Config $Config -Path $query)
        $newCount = 0
        foreach ($task in $page) {
            if (-not $rows.ContainsKey([string]$task.gid)) { $newCount++; $rows[[string]$task.gid] = $task }
        }
        if ($page.Count -lt 100) { break }
        if ($newCount -eq 0) {
            foreach ($task in @(Get-FactoryAsanaPages -Config $Config -Path $FallbackPath)) { $rows[[string]$task.gid] = $task }
            break
        }
        $last = @($page | Sort-Object created_at)[-1]
        $cursor = (ConvertTo-FactoryUtcDateTime $last.created_at).AddMilliseconds(-1).ToString('o')
    }
    return @($rows.Values)
}

function Resolve-FactoryTaskRepo {
    param($Config, [string]$Notes)
    $repo = Get-FactoryAsanaTaskRepo -Notes $Notes
    if (-not $repo) { $repo = [string](Get-FactoryNestedValue -Target $Config -Name 'defaultRepo' -Default '') }
    return Get-FactoryRepoName $repo
}

function Assert-FactoryTaskRepo {
    param($Config, [string]$Repository, [string]$Notes, [switch]$Force)
    $own = Get-FactoryOwnRepo -Config $Config -Repository $Repository
    $target = Resolve-FactoryTaskRepo -Config $Config -Notes $Notes
    if (-not $target -and -not $Force) { throw 'Asana task has no Repo header and defaultRepo is not configured.' }
    if ($own -ne $target -and -not $Force) { throw "Task belongs to repo '$target'; this factory is '$own'. Use --force to import it explicitly." }
}

# The Factory value a starting run keeps. The field is retired: a new run
# never claims it and must not start on a ticket that a legacy run still holds
# as Taken or Question; a legacy run (AsanaMode) keeps its own value.
function Get-FactoryAsanaLegacyHold {
    param($Config, $AsanaTask, [bool]$AsanaMode)
    $value = Get-FactoryAsanaField -Task $AsanaTask -Gid ([string]$Config.asana.fields.factory)
    if ($AsanaMode) { return $value }
    if ($value -and $value -in @([string]$Config.asana.fields.taken, [string]$Config.asana.fields.question)) {
        throw 'Asana task is held as Taken or Question by a legacy Factory run; finish or release that run first.'
    }
    return ''
}

function Move-FactoryAsanaTask {
    param($Config, [string]$Gid, [string]$Section)
    $null = Invoke-FactoryAsana -Config $Config -Method POST -Path "/sections/$Section/addTask" -Data @{ task = $Gid }
}

function Write-FactoryAsanaTransition {
    param($Context, [string]$Gid, [string]$From, [string]$To, [string]$WorkerId)
    $path = Join-Path ([string]$Context.projectData) 'asana-transitions.log'
    $row = [ordered]@{ timestamp = [DateTime]::UtcNow.ToString('o'); taskGid = $Gid; from = $From; to = $To; workerId = $WorkerId }
    [IO.File]::AppendAllText($path, (($row | ConvertTo-Json -EscapeHandling EscapeHtml -Compress) + [Environment]::NewLine), (New-Object Text.UTF8Encoding($false)))
}

function Start-FactoryRockCycle {
    param($Config, [string]$Reason, [string]$Gid)
    if ([bool](Get-FactoryNestedValue (Get-FactoryNestedValue $Config 'rocks') 'enabled' $false)) {
        . (Join-Path $PSScriptRoot 'rock-common.ps1')
        $directConfiguration = Get-FactoryRockConfiguration -Config $Config
        if ($null -ne $directConfiguration) {
            foreach ($orchestrator in @($directConfiguration.orchestrators)) {
                if (@((Get-FactoryNestedValue $orchestrator 'ownedTasks' @()) | Where-Object { [string]$_.taskId -ceq $Gid }).Count) { return }
            }
        }
    }
    $path = [string]$Config.launcher.path
    if (-not $path) { return }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Rock launcher not found: $path" }
    $hostPath = (Get-Process -Id $PID).Path
    $items = @('-NoProfile', '-File', $path, '-Reason', $Reason, '-Task', $Gid)
    $arguments = $items | ForEach-Object { ConvertTo-FactoryWindowsArgument -Value ([string]$_) }
    # A worker may wake the ROCK launcher; the long-lived launcher acts as the ROCK orchestrator.
    $null = Invoke-FactoryWithEventActor -Actor orchestrator { Start-Process -FilePath $hostPath -WindowStyle Hidden -ArgumentList ($arguments -join ' ') -PassThru }
}

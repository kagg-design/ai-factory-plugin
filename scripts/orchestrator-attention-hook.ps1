#requires -Version 7.6
[CmdletBinding()]
param(
    [ValidateRange(1, 82800)][int]$ConsumerSeconds = 82800,
    [ValidateRange(100, 15000)][int]$PollMilliseconds = 5000
)

$ErrorActionPreference = "Stop"
$hookStartedAtUtc = [DateTime]::UtcNow
$context = $null
$rockMonitor = $null
$consumerToken = [Guid]::NewGuid().ToString("N")
$ownsConsumer = $false
$exitCode = 0
try {
    [Console]::InputEncoding = New-Object Text.UTF8Encoding($false)
    $raw = [Console]::In.ReadToEnd()
    if (-not $raw) { exit 0 }
    $inputJson = $raw | ConvertFrom-Json -DateKind String
    . (Join-Path $PSScriptRoot "factory-common.ps1")
    . (Join-Path $PSScriptRoot "attention-state.ps1")
    . (Join-Path $PSScriptRoot "rock-change-monitor.ps1")
    $eventName = [string](Get-FactoryNestedValue -Target $inputJson -Name "hook_event_name")
    if ($eventName -notin @("SessionStart", "Stop")) { exit 0 }
    $sessionId = [string](Get-FactoryNestedValue -Target $inputJson -Name "session_id")
    $cwd = [string](Get-FactoryNestedValue -Target $inputJson -Name "cwd")
    if (-not $sessionId -or -not $cwd -or -not (Test-Path -LiteralPath $cwd -PathType Container)) { exit 0 }
    $context = (& (Join-Path $PSScriptRoot "project-context.ps1") -Repository $cwd) | ConvertFrom-Json -DateKind String
    if (-not (Test-FactorySamePath -Left $cwd -Right ([string]$context.repositoryRoot))) { exit 0 }
    $identityPath = Join-Path ([string]$context.projectData) "orchestrator-session.json"
    # Native SessionStart can precede the launcher's verified identity write.
    # Wait only while Factory owns an in-flight launch receipt, asynchronously.
    $receiptPath = Join-Path ([string]$context.projectData) "orchestrator-launch.json"
    $identityDeadline = [DateTime]::UtcNow.AddSeconds(10)
    while ($eventName -eq "SessionStart" -and (Test-Path -LiteralPath $receiptPath) -and [DateTime]::UtcNow -lt $identityDeadline) {
        if (Test-Path -LiteralPath $identityPath -PathType Leaf) {
            $launchIdentity = Read-FactoryJson -Path $identityPath
            if ([string]$launchIdentity.sessionId -eq $sessionId) { break }
        }
        Start-Sleep -Milliseconds 100
    }
    if (-not (Test-Path -LiteralPath $identityPath -PathType Leaf)) { exit 0 }
    $identity = Read-FactoryJson -Path $identityPath
    if ([string]$identity.sessionId -ne $sessionId) { exit 0 }
    $config = Read-FactoryJson -Path $context.configPath
    if ((Get-FactoryRuntimeSelection -Config $config).orchestrator -ne "claude" -or
        -not [bool](Get-FactoryNestedValue -Target (Get-FactoryNestedValue -Target $config -Name "orchestrator") -Name "attentionBridge" -Default $true)) { exit 0 }
    try { $rockMonitor = New-FactoryRockChangeMonitor -Config $config } catch { $rockMonitor = $null }

    $startedAt = Get-FactoryUtcTimestamp
    $processStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString("o")
    $hostProcess = Get-FactoryClaudeHookHostProcess
    $attention = Update-FactoryAttentionRecord -Context $context -Mutator {
        param($record)
        if ($eventName -eq "Stop") {
            Confirm-FactoryClaudeAttentionClaim -Attention $record -SessionId $sessionId -HookStartedAtUtc $hookStartedAtUtc -AcknowledgedAt $startedAt
        }
        if (-not (Test-FactoryClaudeAttentionConsumer -Consumer $record.claudeConsumer)) {
            Set-FactoryProperty -Target $record -Name "claudeConsumer" -Value ([pscustomobject]@{
                sessionId = $sessionId; pid = $PID; processStartTimeUtc = $processStart
                heartbeatAt = $startedAt; token = $consumerToken; hostProcess = $hostProcess
            })
        }
    }
    $ownsConsumer = [string](Get-FactoryNestedValue -Target $attention.claudeConsumer -Name "token") -eq $consumerToken
    if (-not $ownsConsumer) { exit 0 }

    # A claim is not acknowledged until a subsequent turn reaches Stop. Restore
    # it on SessionStart even though its revisions were already claimed.
    $activeReviewEvents=@(Select-FactoryUniqueAttentionEvents -Events @($attention.events|Where-Object {
        $_.kind -eq 'factory-incident-review' -and @($attention.activeKeys) -contains [string]$_.key
    }))
    if ($eventName -eq "SessionStart" -and $null -ne $attention.claudeClaim -and [string]$attention.claudeClaim.status -eq "delivered") {
        $attention = Update-FactoryAttentionRecord -Context $context -Mutator {
            param($record)
            $events = @(Select-FactoryUniqueAttentionEvents -Events @($record.claudeClaim.events))
            Set-FactoryProperty -Target $record.claudeClaim -Name "events" -Value $events
            Set-FactoryProperty -Target $record.claudeClaim -Name "eventRevisions" -Value @($events | ForEach-Object { [long]$_.revision })
            Set-FactoryProperty -Target $record.claudeClaim -Name "sessionId" -Value $sessionId
            Set-FactoryProperty -Target $record.claudeClaim -Name "redelivered" -Value $true
            Set-FactoryProperty -Target $record.claudeClaim -Name "deliveredAt" -Value (Get-FactoryUtcTimestamp)
        }
        Write-Output (Get-FactoryClaudeAttentionPrompt -Claim $attention.claudeClaim)
        $exitCode = 2
    } elseif ($eventName -eq "SessionStart" -and $activeReviewEvents.Count) {
        # A review request is discharged by a native review receipt, not by a
        # prior Claude Stop hook. Replay it when an offline origin resumes.
        $attention=Update-FactoryAttentionRecord -Context $context -Mutator {
            param($record)
            $reviews=@(Select-FactoryUniqueAttentionEvents -Events @($record.events|Where-Object {
                $_.kind -eq 'factory-incident-review' -and @($record.activeKeys) -contains [string]$_.key
            }))
            $events=@(Select-FactoryUniqueAttentionEvents -Events (@($reviews)+@(Get-FactoryClaudeDeliverableEvents -Attention $record)))
            if(-not $events.Count){return}
            Set-FactoryProperty -Target $record -Name 'claudeClaim' -Value ([pscustomobject]@{
                token=$consumerToken;sessionId=$sessionId;status='delivered';throughRevision=[long]$record.revision
                eventRevisions=@($events|ForEach-Object {[long]$_.revision});events=$events
                deliveredAt=(Get-FactoryUtcTimestamp);redelivered=$true
            })
            Set-FactoryProperty -Target $record -Name 'orchestratorAcknowledgedRevision' -Value ([long]$record.revision)
        }
        if($null -ne $attention.claudeClaim -and [string]$attention.claudeClaim.token -eq $consumerToken){
            Write-Output (Get-FactoryClaudeAttentionPrompt -Claim $attention.claudeClaim)
            $exitCode=2
        }
    } else {
        $deadline = [DateTime]::UtcNow.AddSeconds($ConsumerSeconds)
        $scanPaths = @(
            [string]$context.statePath,
            (Join-Path ([string]$context.projectData) 'publication-ci.json')
        )
        $lastScanInputs = $null
        $lastAttentionVersion = $null
        $lastScanAtUtc = [DateTime]::MinValue
        $lastHeartbeatAtUtc = [DateTime]::MinValue
        $lastHostCheckAtUtc = [DateTime]::MinValue
        $lastConfigVersion = Get-FactoryFileVersion -Path ([string]$context.configPath)
        $rockConfigPath = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $config 'rocks') 'configPath' '')
        $lastRockConfigVersion = if ($rockConfigPath) { Get-FactoryFileVersion -Path $rockConfigPath } else { 'none' }
        $safetyScanSeconds = 300
        while ([DateTime]::UtcNow -lt $deadline) {
            $nowUtc = [DateTime]::UtcNow
            if (($nowUtc - $lastHostCheckAtUtc).TotalSeconds -ge 5) {
                if ($null -ne $hostProcess -and -not (Test-FactoryRecordedProcess -ProcessRecord $hostProcess)) { break }
                $identity = Read-FactoryJson -Path $identityPath
                if ([string]$identity.sessionId -ne $sessionId) { break }
                $lastHostCheckAtUtc = $nowUtc
            }
            $configVersion = Get-FactoryFileVersion -Path ([string]$context.configPath)
            $rockConfigVersion = if ($rockConfigPath) { Get-FactoryFileVersion -Path $rockConfigPath } else { 'none' }
            $rockRevision = if ($null -ne $rockMonitor) { $rockMonitor.Revision } else { -1 }
            $scanInputs = (@($scanPaths | ForEach-Object { Get-FactoryFileVersion -Path $_ }) + @($configVersion, $rockConfigVersion, $rockRevision)) -join '|'
            # The watcher covers external ROCK writes; the fallback covers lost events.
            if ($scanInputs -cne $lastScanInputs -or ($nowUtc - $lastScanAtUtc).TotalSeconds -ge $safetyScanSeconds) {
                $state = Read-FactoryJson -Path $context.statePath
                $config = Read-FactoryJson -Path $context.configPath
                if ((Get-FactoryRuntimeSelection -Config $config).orchestrator -ne "claude" -or
                    -not [bool](Get-FactoryNestedValue -Target (Get-FactoryNestedValue -Target $config -Name "orchestrator") -Name "attentionBridge" -Default $true)) { break }
                $newRockConfigPath = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $config 'rocks') 'configPath' '')
                if ($configVersion -cne $lastConfigVersion -or $rockConfigVersion -cne $lastRockConfigVersion -or $newRockConfigPath -cne $rockConfigPath) {
                    if ($null -ne $rockMonitor) { $rockMonitor.Dispose(); $rockMonitor = $null }
                    try { $rockMonitor = New-FactoryRockChangeMonitor -Config $config } catch { $rockMonitor = $null }
                    $lastConfigVersion = $configVersion
                    $rockConfigPath = $newRockConfigPath
                    $lastRockConfigVersion = if ($rockConfigPath) { Get-FactoryFileVersion -Path $rockConfigPath } else { 'none' }
                }
                $rocksEnabled = [bool](Get-FactoryNestedValue -Target (Get-FactoryNestedValue -Target $config -Name 'rocks') -Name 'enabled' -Default $false)
                $safetyScanSeconds = if ($rocksEnabled -and ($null -eq $rockMonitor -or -not $rockMonitor.Healthy)) { 15 } else { 300 }
                $null = Sync-FactoryAttentionState -Context $context -State $state -Config $config
                $lastScanInputs = $scanInputs
                $lastScanAtUtc = $nowUtc
            }
            $attentionVersion = Get-FactoryFileVersion -Path (Get-FactoryAttentionPath -Context $context)
            $heartbeatDue = ($nowUtc - $lastHeartbeatAtUtc).TotalSeconds -ge 20
            $attentionChanged = $attentionVersion -cne $lastAttentionVersion
            if ($attentionChanged -and -not $heartbeatDue) {
                $currentAttention = Read-FactoryJson -Path (Get-FactoryAttentionPath -Context $context)
                $attentionChanged = $null -eq $currentAttention.claudeClaim -or [string]$currentAttention.claudeClaim.status -ne 'delivered'
                $attentionChanged = $attentionChanged -and @(Get-FactoryClaudeDeliverableEvents -Attention $currentAttention).Count -gt 0
            }
            $lastAttentionVersion = $attentionVersion
            if (-not $heartbeatDue -and -not $attentionChanged) {
                Start-Sleep -Milliseconds ([Math]::Min($PollMilliseconds, [Math]::Max(1, [int]($deadline - [DateTime]::UtcNow).TotalMilliseconds)))
                continue
            }
            $attention = Update-FactoryAttentionRecord -Context $context -Mutator {
                param($record)
                if ([string](Get-FactoryNestedValue -Target $record.claudeConsumer -Name "token") -ne $consumerToken) { return }
                if ($heartbeatDue) { Set-FactoryProperty -Target $record.claudeConsumer -Name "heartbeatAt" -Value (Get-FactoryUtcTimestamp) }
                if ($null -ne $record.claudeClaim -and [string]$record.claudeClaim.status -eq "delivered") { return }
                $pending = @(Get-FactoryClaudeDeliverableEvents -Attention $record)
                if ($pending.Count -eq 0) { return }
                Set-FactoryProperty -Target $record -Name "claudeClaim" -Value ([pscustomobject]@{
                    token = $consumerToken; sessionId = $sessionId; status = "delivered"
                    throughRevision = [long]$record.revision
                    eventRevisions = @($pending | ForEach-Object { [long]$_.revision })
                    events = $pending; deliveredAt = Get-FactoryUtcTimestamp; redelivered = $false
                })
                Set-FactoryProperty -Target $record -Name "orchestratorAcknowledgedRevision" -Value ([long]$record.revision)
            }
            if ($heartbeatDue) { $lastHeartbeatAtUtc = $nowUtc }
            $lastAttentionVersion = Get-FactoryFileVersion -Path (Get-FactoryAttentionPath -Context $context)
            if ([string](Get-FactoryNestedValue -Target $attention.claudeConsumer -Name "token") -ne $consumerToken) { break }
            if ([string](Get-FactoryNestedValue -Target $attention.claudeClaim -Name "token") -eq $consumerToken) {
                Write-Output (Get-FactoryClaudeAttentionPrompt -Claim $attention.claudeClaim)
                $exitCode = 2
                break
            }
            Start-Sleep -Milliseconds ([Math]::Min($PollMilliseconds, [Math]::Max(1, [int]($deadline - [DateTime]::UtcNow).TotalMilliseconds)))
        }
        if ([DateTime]::UtcNow -ge $deadline) {
            Write-Output "Factory attention consumer re-arm (about once per day, before the configured hook timeout). No task action is requested. Stop normally so the plugin can keep attention delivery alive; do not create a watcher."
            $exitCode = 2
        }
    }
} catch {
    # Leave unacknowledged claims durable. Status/doctor expose a dead consumer.
    if ($context) {
        try {
            $failure = $_.Exception.Message
            $null = Update-FactoryAttentionRecord -Context $context -Mutator {
                param($record)
                Set-FactoryProperty -Target $record -Name "claudeConsumerError" -Value $failure
            }
        } catch { }
    }
} finally {
    if ($null -ne $rockMonitor) { try { $rockMonitor.Dispose() } catch {} }
    if ($ownsConsumer) {
        $null = Update-FactoryAttentionRecord -Context $context -Mutator {
            param($record)
            if ([string](Get-FactoryNestedValue -Target $record.claudeConsumer -Name "token") -eq $consumerToken) {
                Set-FactoryProperty -Target $record -Name "claudeConsumer" -Value $null
            }
        }
    }
}
exit $exitCode

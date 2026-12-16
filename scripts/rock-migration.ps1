#requires -Version 7.6
# Import current existing ROCK context without replaying every historical Done
# as new work. Baselines acknowledge delivery only, never acceptance/deployment.
function Import-FactoryRockWorkingContext {
    param($Configuration,$Context,[string]$File)
    $manifest=Read-FactoryJson ([IO.Path]::GetFullPath($File))
    if([int]$manifest.version -ne 1){throw 'ROCK migration requires version 1.'}
    $goals=@((Get-FactoryNestedValue $manifest 'goals' @()))
    $ids=@($goals|ForEach-Object {[string]$_.rockId}|Sort-Object)
    if(($ids -join ',') -cne (@($Configuration.orchestrators|ForEach-Object {[string]$_.epicGid}|Sort-Object)-join ',')){throw 'Migration must contain exactly the configured existing ROCKs.'}
    $sources=@{}
    foreach($goal in $goals){
        $files=@((Get-FactoryNestedValue $goal 'files' @()))
        if(-not $files.Count -or $files.Count -gt 30){throw 'Each ROCK needs 1-30 source snapshots.'}
        $sources[[string]$goal.rockId]=@()
        foreach($filePath in $files){
            $absolute=[IO.Path]::GetFullPath([string]$filePath)
            if(-not (Test-Path -LiteralPath $absolute -PathType Leaf) -or ((Get-Item -Force -LiteralPath $absolute).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Migration source is unavailable or a reparse point.'}
            $text=[IO.File]::ReadAllText($absolute,(New-Object Text.UTF8Encoding($false,$true)))
            if(-not $text.Trim() -or $text.Length -gt 1000000){throw 'Migration source must contain 1-1000000 UTF-8 characters.'}
            $sources[[string]$goal.rockId]+=@([pscustomobject]@{path=$absolute;content=$text;hash=(Get-FactoryTextSha256 $text)})
        }
    }
    $evidence=@{}
    foreach($entry in @((Get-FactoryNestedValue $manifest 'completedTasks' @()))){
        $id=[string]$entry.taskId
        if($id -cnotmatch '^\d+$' -or $entry.completed -isnot [bool] -or -not $entry.completed -or [string]$entry.commit -cnotmatch '^[a-f0-9]{40}$'){throw 'Completion baselines require an exact completed source ID and commit.'}
        $binding=Get-FactoryRockOwnedBinding $Configuration $id ([string]$entry.repository)
        $view=Get-FactoryRockTaskView $binding
        if(-not $view.available -or $view.status -cne 'done' -or $view.commit -cne [string]$entry.commit){throw 'Migration completion evidence differs from native task state.'}
        $evidence[$id]=[pscustomobject]@{repository=[string]$entry.repository;commit=[string]$entry.commit}
    }
    $identity=Get-FactoryTextSha256 ((@($goals|Sort-Object rockId|ForEach-Object {$id=[string]$_.rockId;"$id/$((@($sources[$id]|ForEach-Object {$_.hash}|Sort-Object))-join ',')"}))-join '|')
    $paths=Get-FactoryRockCoordinatorPaths $Configuration
    $gate=New-Object Threading.Mutex($false,$paths.mutexName);$owns=$false;$baselined=0
    try{
        try{$owns=$gate.WaitOne(0)}catch [Threading.AbandonedMutexException]{$owns=$true}
        if(-not $owns){throw 'The shared coordinator is running; migrate after its current event.'}
        Sync-FactoryRockCoordinatorInputs $Configuration
        foreach($goal in @($Configuration.orchestrators)){
            $goalPaths=Get-FactoryRockPaths $Configuration ([string]$goal.epicGid)
            foreach($eventFile in @(Get-ChildItem -LiteralPath $goalPaths.events -Filter '*.json' -File -ErrorAction SilentlyContinue)){
                $event=Read-FactoryJson $eventFile.FullName
                if($event.status -ne 'pending' -or $null -ne $event.result -or [int]$event.attempts -gt 0){continue}
                $kind=[string]$event.payload.kind;$isBaseline=$kind -in @('source-import','prerequisite-change') -or ($kind -eq 'source-migration' -and [string](Get-FactoryNestedValue $event.payload 'migrationId') -cne $identity)
                if($kind -eq 'done'){
                    $taskId=[string]$event.payload.taskId
                    $isBaseline=$evidence.ContainsKey($taskId) -and [string]$event.payload.commit -ceq [string]$evidence[$taskId].commit -and (Test-FactorySamePath ([string]$event.payload.repository) ([string]$evidence[$taskId].repository))
                }
                if(-not $isBaseline){continue}
                $event.status='completed';$event.error=$null;$event.retryAt=$null
                $event.receipts=@($event.receipts)+@([pscustomobject]@{kind='historical-context-baseline';migrationId=$identity;recordedAt=Get-FactoryUtcTimestamp;verificationClaim=$false;note='Existing source/native completion retained. No new execution, human answer, acceptance or deployment proof.'})
                Write-FactoryRockJson $eventFile.FullName $event;$baselined++
            }
            $sourcePaths=@()
            foreach($snapshot in @($sources[[string]$goal.epicGid])){
                $destination=Join-Path $goalPaths.root "sources/$($snapshot.hash).json"
                if(-not (Test-Path -LiteralPath $destination)){Write-FactoryRockJson $destination @{content=$snapshot.content;importedAt=Get-FactoryUtcTimestamp;sourceFile=[IO.Path]::GetFileName($snapshot.path);authority='source-material'}}
                $sourcePaths+=$destination
            }
            $previous=Read-FactoryRockMemory $Configuration ([string]$goal.epicGid)
            if([string](Get-FactoryNestedValue (Get-FactoryNestedValue $previous 'migration') 'id') -cne $identity){
                $null=Update-FactoryRockMemory $Configuration ([string]$goal.epicGid) {param($memory)
                    $memory.sources=@(@($memory.sources)+$sourcePaths|Select-Object -Unique)
                    $memory.sourcesUpdatedAt=Get-FactoryUtcTimestamp;$memory.sourceRefreshRequired=$false
                    Set-FactoryProperty $memory 'migration' ([pscustomobject]@{id=$identity;importedAt=Get-FactoryUtcTimestamp;currentSources=$sourcePaths;historicalCompletionIsNotDeployment=$true})
                    $memory.summary='Current working context of the EXISTING configured ROCKs has been imported. Read migration.currentSources first; the prior narrow pilot checkpoint is historical. Preserve binding human decisions and unfinished external prerequisites. Historical completion delivery was baselined without re-executing tasks or claiming deployment verification.'
                }
                $null=Add-FactoryRockEvent $Configuration ([string]$goal.epicGid) "source-migration/$identity/$($goal.epicGid)" @{kind='source-migration';owner=$false;migrationId=$identity;sourcePaths=$sourcePaths;instruction='Reconcile the existing nearly completed ROCK from current imported requirements/decisions and native state. Do not decompose it again, repeat historical Done verification, re-ask settled questions, or dispatch work merely to test migration.'}
            }
        }
        Sync-FactoryRockParticipantAttention $Configuration
        [pscustomobject]@{migrated=$true;migrationId=$identity;goals=$ids;historicalEventsBaselined=$baselined;humanAnswersCreated=0;workersLaunched=0}
    }finally{if($owns){$gate.ReleaseMutex()};$gate.Dispose()}
}

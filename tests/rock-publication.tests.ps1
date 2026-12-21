#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$PluginRoot)
$ErrorActionPreference='Stop'
. (Join-Path $PluginRoot 'scripts\rock-actions.ps1')
. (Join-Path $PluginRoot 'scripts\attention-state.ps1')
function Assert-Publication {param([bool]$Value,[string]$Message) if(-not $Value){throw $Message}}
function Assert-PublicationThrows {param([scriptblock]$Code,[string]$Pattern) $message='';try{& $Code|Out-Null}catch{$message=$_.Exception.Message};Assert-Publication ($message -match $Pattern) "Expected $Pattern; got $message"}
function Set-PublicationTasks {param($Context,$Tasks) $m=Enter-FactoryMutex $Context.projectKey;try{$s=Read-FactoryJson $Context.statePath;$s.tasks=@($Tasks);Write-FactoryJsonAtomic $Context.statePath $s}finally{Exit-FactoryMutex $m}}
function Invoke-PublicationCli {param([string[]]$Arguments) Invoke-FactoryNativeProcess pwsh (@('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $PluginRoot 'factory.ps1'))+$Arguments) -TimeoutSeconds 60}
$fixture=Join-Path ([IO.Path]::GetTempPath()) "factory-publication-tests-$([Guid]::NewGuid().ToString('N'))"
$savedHome=$env:CLAUDE_FACTORY_HOME
$contextAlias = $null
try{
    $env:CLAUDE_FACTORY_HOME=Join-Path $fixture 'runtime'
    $contexts=@()
    $publicationContextScript = Get-Command (Join-Path $PluginRoot 'scripts\project-context.ps1') -CommandType ExternalScript
    $publicationContexts = @{}
    foreach($name in @('ui','profiles')){
        $repo=Join-Path $fixture $name;$null=New-Item -ItemType Directory -Path $repo -Force
        git -C $repo init --quiet
        git -C $repo -c user.name=PublicationTest -c user.email=test@example.invalid -c commit.gpgsign=false commit --allow-empty --quiet -m fixture
        if($LASTEXITCODE){throw 'Cannot initialize fixture.'}
        $json = & $publicationContextScript -Repository $repo -Initialize
        $ctx = $json | ConvertFrom-Json -DateKind String
        $contexts += $ctx
        $publicationContexts[$ctx.repositoryRoot] = $json
    }
    $one=$contexts[0];$two=$contexts[1]
    $head=(& git -C $one.repositoryRoot rev-parse HEAD).Trim()
    $reviewed=Join-Path $fixture 'reviewed.json'
    Write-FactoryJsonAtomic $reviewed @{claudePath='must-never-run';timeoutMinutes=1;direct=@{enabled=$true;coordinatorId='publication-test';memoryDir=(Join-Path $fixture 'rocks');publication=@{enabled=$true;transport='disabled'}};orchestrators=@(
        @{name='alpha';epicGid='100';epicUrl='https://app.asana.com/0/0/100?focus=true#comment';repoPath=$one.repositoryRoot;extraDirs=@();ownedTasks=@(@{taskId='501';repository=$one.repositoryRoot});watchedTasks=@(@{taskId='601';repository=$two.repositoryRoot})},
        @{name='beta';epicGid='200';epicUrl='https://app.asana.com/0/0/200';repoPath=$two.repositoryRoot;extraDirs=@();ownedTasks=@(@{taskId='601';repository=$two.repositoryRoot});watchedTasks=@(@{taskId='501';repository=$one.repositoryRoot})})}
    foreach($ctx in $contexts){
        $configured=Invoke-PublicationCli @('rock','configure','-Repository',$ctx.repositoryRoot,'-File',$reviewed)
        Assert-Publication ($configured.exitCode -eq 0) $configured.output
        $cfg=Read-FactoryJson $ctx.configPath;$cfg.nativeScheduler.enabled=$false;Write-FactoryJsonAtomic $ctx.configPath $cfg
    }
    # These two checkout locations never change. Replay only their path JSON
    # in this script scope. Each caller still gets a fresh object and reads
    # the real config, ledger and receipts. Leave Git and CLI children alone.
    function Get-PublicationProjectContext {
        [CmdletBinding()]
        param([string]$Repository = '.', [switch]$Initialize, [switch]$WaitForBusyState)
        if (-not $Initialize -and -not $WaitForBusyState -and $publicationContexts.ContainsKey($Repository)) {
            return $publicationContexts[$Repository]
        }
        & $publicationContextScript @PSBoundParameters
    }
    $contextAlias = New-Alias -Name $publicationContextScript.Path -Value Get-PublicationProjectContext -Scope Local -PassThru
    $rock=Get-FactoryRockConfiguration -ConfigPath ([string](Read-FactoryJson $one.configPath).rocks.configPath)
    Assert-Publication ((Read-FactoryJson $rock.configurationPath).orchestrators[0].epicUrl -ceq 'https://app.asana.com/0/0/100') 'Configure did not store the canonical epic URL.'
    $a=[pscustomobject]@{id='501';url='https://app.asana.com/0/0/501';title='UI work';status='done';attempts=1;runId='ui-run';commit=$head;integration=@{status='published';taskCommit=$head};source=@{adapter='asana';id='501';url='https://app.asana.com/0/0/501'}}
    $b=[pscustomobject]@{id='601';url='https://app.asana.com/0/0/601';title='Profile work';status='done';attempts=1;runId='profile-run';commit=$head;integration=@{status='published';taskCommit=$head}}
    Set-PublicationTasks $one @($a);Set-PublicationTasks $two @($b)
    $id=Add-FactoryRockBrowserItem $rock '100' 'joint-result' -Text 'Both factories produced code; deployment is not asserted.'
    $proposal=@(Get-FactoryRockBrowserItems $rock|Where-Object id -eq $id)[0]
    Assert-Publication ($proposal.url -ceq 'https://app.asana.com/0/0/100') 'Digest did not target the canonical epic URL.'
    Assert-Publication (@($proposal.publication.factories).Count -eq 2) 'Cross-repository digest omitted a factory review.'
    Assert-Publication ($null -eq (Invoke-FactoryRockBrowserControl $rock claim '100')) 'Coordinator claimed an unapproved digest.'
    $events=@(Get-FactoryRockAttentionEvents $one (Read-FactoryJson $one.configPath))
    Assert-Publication (@($events|Where-Object kind -eq 'rock-publication-review').Count -eq 1 -and @($events|Where-Object kind -eq 'rock-browser-work').Count -eq 0) 'Factory was told to publish rather than review.'
    $reviewFile=Join-Path $fixture 'review.json'
    # Keep the CLI argument handling and JSON contract while sharing the two
    # fixed checkout locations across all four publication commands.
    $factoryCli = Join-Path $PluginRoot 'factory.ps1'
    $savedActor = $env:CLAUDE_FACTORY_EVENT_ACTOR
    try {
        foreach($ctx in $contexts){
            $list = & $factoryCli rock publication list -Repository $ctx.repositoryRoot
            Assert-Publication ($LASTEXITCODE -eq 0) 'Cannot list publication reviews.'
            $request=@($list|ConvertFrom-Json -DateKind String)[0]
            Write-FactoryJsonAtomic $reviewFile @{id=$id;revision=$request.revision;factsHash=$request.factsHash;decision='approve';reason='Factory facts checked.'}
            $approval = & $factoryCli rock publication review -File $reviewFile -Repository $ctx.repositoryRoot
            Assert-Publication ($LASTEXITCODE -eq 0) 'Cannot submit publication review.'
            if($ctx -eq $one){Assert-Publication (-not ($approval|ConvertFrom-Json -DateKind String).approved) 'One factory approved another factory evidence.'}
        }
    } finally { $env:CLAUDE_FACTORY_EVENT_ACTOR = $savedActor }
    $proposal=@(Get-FactoryRockBrowserItems $rock|Where-Object id -eq $id)[0]
    Assert-Publication (Test-FactoryRockPublicationApproved $rock $proposal) 'Two reviews did not release the coordinator.'
    $a.attempts=2;$a.runId='replacement-run';Set-PublicationTasks $one @($a)
    Assert-Publication ($null -eq (Invoke-FactoryRockBrowserControl $rock claim '100')) 'Stale run approval allowed publication.'
    Sync-FactoryRockPublicationProposals $rock
    $request=@(Get-FactoryRockPublicationReviews $rock $one.repositoryRoot)[0]
    Assert-Publication ($request.revision -eq 2) 'Changed evidence did not reset the proposal revision.'
    Assert-PublicationThrows {Submit-FactoryRockPublicationReview $rock $one $reviewFile} 'stale revision'
    Write-FactoryJsonAtomic $reviewFile @{id=$id;revision=$request.revision;factsHash=$request.factsHash;decision='revise';text='Both factories produced code. UI used replacement-run. No deployed behavior is asserted.';reason='Corrected the native run.'}
    $revised=Submit-FactoryRockPublicationReview $rock $one $reviewFile
    Assert-Publication ($revised.revision -eq 3 -and -not $revised.approved) 'Factory correction did not reset peer review.'
    $request=@(Get-FactoryRockPublicationReviews $rock $two.repositoryRoot)[0]
    Write-FactoryJsonAtomic $reviewFile @{id=$id;revision=$request.revision;factsHash=$request.factsHash;decision='approve'}
    $null=Submit-FactoryRockPublicationReview $rock $two $reviewFile
    $null=Update-FactoryRockCoordinatorMemory $rock {param($m)$m.paused=$true}
    Assert-Publication ($null -eq (Invoke-FactoryRockBrowserControl $rock claim '100')) 'Paused coordinator claimed a publication.'
    $null=Update-FactoryRockCoordinatorMemory $rock {param($m)$m.paused=$false}
    $claim=Invoke-FactoryRockBrowserControl $rock claim '100'
    Assert-Publication ($claim.id -ceq $id -and $claim.text -match 'replacement-run') 'Coordinator did not receive the factory-corrected digest.'
    $proof=Join-Path $fixture 'browser-proof.json'
    Write-FactoryJsonAtomic $proof @{id=$id;claimId=$claim.claimId;url=$claim.url;observedText=$claim.text}
    $a.commit='f'*40;Set-PublicationTasks $one @($a)
    Assert-Publication (-not (Test-FactoryRockPublicationApproved $rock $claim)) 'Changed facts did not stale approval after the claim.'
    $confirmed=Invoke-FactoryRockBrowserControl $rock confirm -ReceiptFile $proof
    Assert-Publication ($confirmed.status -eq 'published' -and -not $confirmed.needsVerification -and $confirmed.receipt.claimId -ceq $claim.claimId) 'Exact posted digest was blocked after Factory facts moved.'
    $a.commit=$head;Set-PublicationTasks $one @($a)
    $null=Invoke-FactoryRockBrowserControl $rock confirm -ReceiptFile $proof

    # A coordinator may block after an uncertain write. Exact readback of the
    # same approved revision and claim must settle it without a second post.
    $blockedId=Add-FactoryRockBrowserItem $rock '100' 'posted-then-blocked-comment' -Text 'A posted milestone with later Factory facts.'
    foreach($ctx in $contexts){$request=@(Get-FactoryRockPublicationReviews $rock $ctx.repositoryRoot|Where-Object id -eq $blockedId)[0];Write-FactoryJsonAtomic $reviewFile @{id=$blockedId;revision=$request.revision;factsHash=$request.factsHash;decision='approve'};$null=Submit-FactoryRockPublicationReview $rock $ctx $reviewFile}
    $blockedClaim=Invoke-FactoryRockBrowserControl $rock claim '100'
    Assert-Publication ($blockedClaim.id -ceq $blockedId) 'Blocked recovery fixture did not claim the approved digest.'
    Write-FactoryJsonAtomic $proof @{id=$blockedId;claimId=$blockedClaim.claimId;reason='Coordinator lost the posting receipt.'}
    $null=Invoke-FactoryRockBrowserControl $rock defer -ReceiptFile $proof
    $a.commit='f'*40;Set-PublicationTasks $one @($a)
    Write-FactoryJsonAtomic $proof @{id=$blockedId;claimId='wrong';url=$blockedClaim.url;observedText=$blockedClaim.text}
    Assert-PublicationThrows {Invoke-FactoryRockBrowserControl $rock confirm -ReceiptFile $proof} 'stale or missing claim'
    Write-FactoryJsonAtomic $proof @{id=$blockedId;claimId=$blockedClaim.claimId;url=$blockedClaim.url;observedText=$blockedClaim.marker}
    Assert-PublicationThrows {Invoke-FactoryRockBrowserControl $rock confirm -ReceiptFile $proof} 'exact digest'
    Write-FactoryJsonAtomic $proof @{id=$blockedId;claimId=$blockedClaim.claimId;url=$blockedClaim.url;observedText=$blockedClaim.text}
    $blockedConfirmed=Invoke-FactoryRockBrowserControl $rock confirm -ReceiptFile $proof
    Assert-Publication ($blockedConfirmed.status -eq 'published' -and -not $blockedConfirmed.needsVerification -and $blockedConfirmed.receipt.claimId -ceq $blockedClaim.claimId) 'Blocked posted digest did not recover from exact readback.'
    $a.commit=$head;Set-PublicationTasks $one @($a)

    # Model the coordinator posting a comment while Factory facts change
    # before it records the returned proof. The item must finish published.
    $racingId=Add-FactoryRockBrowserItem $rock '100' 'facts-move-during-post' -Text 'A milestone posted across a Factory fact change.'
    foreach($ctx in $contexts){$request=@(Get-FactoryRockPublicationReviews $rock $ctx.repositoryRoot|Where-Object id -eq $racingId)[0];Write-FactoryJsonAtomic $reviewFile @{id=$racingId;revision=$request.revision;factsHash=$request.factsHash;decision='approve'};$null=Submit-FactoryRockPublicationReview $rock $ctx $reviewFile}
    $racing=Invoke-FactoryRockPublication $rock '100' -PublisherInvoker {
        param($configuration,$item)
        $a.commit='f'*40;Set-PublicationTasks $one @($a)
        [pscustomobject]@{url=$item.url;observedText=$item.text}
    }
    $racingItem=@(Get-FactoryRockBrowserItems $rock|Where-Object id -eq $racingId)[0]
    Assert-Publication ($racing.published -eq 1 -and -not @($racing.errors).Count -and $racingItem.status -eq 'published' -and -not $racingItem.needsVerification) 'Coordinator blocked a posted comment after facts moved before readback.'
    $a.commit=$head;Set-PublicationTasks $one @($a)

    # A peer can progress while a review is open, and a queued worker can
    # launch before the coordinator consumes the approved comment.
    $queued=[pscustomobject]@{id='501';title='UI work';status='queued';attempts=0;runId='ui-dispatch';commit=''}
    $peer=[pscustomobject]@{id='601';title='Profile work';status='running';attempts=1;runId='profile-dispatch';commit=''}
    Set-PublicationTasks $one @($queued);Set-PublicationTasks $two @($peer)
    $dispatchId=Add-FactoryRockBrowserItem $rock '100' 'dispatch' -Text 'Two tasks dispatched.'
    foreach($ctx in $contexts){
        $request=@(Get-FactoryRockPublicationReviews $rock $ctx.repositoryRoot|Where-Object id -eq $dispatchId)[0]
        Write-FactoryJsonAtomic $reviewFile @{id=$dispatchId;revision=$request.revision;factsHash=$request.factsHash;decision='approve'}
        if($ctx -eq $two){$peer.status='awaiting-review';Set-PublicationTasks $two @($peer)}
        $approval=Submit-FactoryRockPublicationReview $rock $ctx $reviewFile
    }
    Assert-Publication ($approval.approved -and $approval.revision -eq 1) 'Progress during review invalidated the original comment revision.'
    $pendingDispatch=@(Get-FactoryRockBrowserItems $rock|Where-Object id -eq $dispatchId)[0]
    $queued.status='running';$queued.attempts=1;Set-PublicationTasks $one @($queued)
    foreach($ctx in $contexts){
        $edges=@(Get-FactoryRockAttentionEvents $ctx (Read-FactoryJson $ctx.configPath)|Where-Object kind -eq 'rock-publication-review')
        Assert-Publication ($edges.Count -eq 0) 'A worker launch requested another comment review.'
    }
    $posts=[Collections.Generic.List[string]]::new()
    $publish={param($configuration,$item) $posts.Add($item.text);[pscustomobject]@{url=$item.url;observedText=$item.text}}
    $first=Invoke-FactoryRockPublication $rock '100' -PublisherInvoker $publish
    $second=Invoke-FactoryRockPublication $rock '100' -PublisherInvoker $publish
    $dispatch=@(Get-FactoryRockBrowserItems $rock|Where-Object id -eq $dispatchId)[0]
    Assert-Publication ($first.published -eq 1 -and $second.published -eq 0 -and $posts.Count -eq 1 -and $posts[0] -ceq $request.text -and
        $dispatch.status -eq 'published' -and $dispatch.publication.revision -eq 1) 'The approved dispatch comment was not published exactly once on its original revision.'

    # Check the same pending approval against material changes at either factory.
    foreach($status in 'done','failed','rejected','held','blocked'){
        $peer.status=$status;Set-PublicationTasks $two @($peer)
        Assert-Publication (-not (Test-FactoryRockPublicationCurrent $rock $pendingDispatch)) "A $status task retained the dispatch review."
    }
    $peer.status='integrating';Set-FactoryProperty $peer 'integration' ([pscustomobject]@{status='published'})
    Set-PublicationTasks $two @($peer)
    Assert-Publication (-not (Test-FactoryRockPublicationCurrent $rock $pendingDispatch)) 'A new publication inherited the dispatch review.'
    $peer.status='running';$peer.integration=$null;Set-PublicationTasks $two @($peer)
    $queued.attempts=2;Set-PublicationTasks $one @($queued)
    Assert-Publication (-not (Test-FactoryRockPublicationCurrent $rock $pendingDispatch)) 'A later attempt inherited the dispatch review.'
    Set-PublicationTasks $one @($a);Set-PublicationTasks $two @($b)

    # The existing ROCK Asana adapter is guarded independently of model prose.
    $guardId=Add-FactoryRockBrowserItem $rock '100' 'guarded-publication' -Text 'Verified code milestone; no deployment assertion.'
    foreach($ctx in $contexts){$request=@(Get-FactoryRockPublicationReviews $rock $ctx.repositoryRoot|Where-Object id -eq $guardId)[0];Write-FactoryJsonAtomic $reviewFile @{id=$guardId;revision=$request.revision;factsHash=$request.factsHash;decision='approve'};$null=Submit-FactoryRockPublicationReview $rock $ctx $reviewFile}
    $guardClaim=Invoke-FactoryRockBrowserControl $rock claim '100'
    $prepared=New-FactoryRockPublisherRequest $rock $guardClaim
    Assert-PublicationThrows {New-FactoryRockPublisherRequest $rock $guardClaim} 'already has delivery evidence'
    $guardSettings=Read-FactoryJson $prepared.paths.settings
    Assert-Publication ($guardSettings.hooks.PreToolUse[0].hooks[0].onFailure -eq 'block') 'A failed publication hook would fail open.'
    function Invoke-GuardFixture {param($Event,$Tool,$ToolArguments,$Response=$null) Invoke-FactoryRockAsanaToolHook $rock $guardClaim.id $guardClaim.claimId ([pscustomobject]@{hook_event_name=$Event;tool_name=$Tool;tool_input=[pscustomobject]$ToolArguments;tool_response=$Response})}
    $add=@{task_id='100';text=$guardClaim.text}
    Assert-PublicationThrows {Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__add_comment $add} 'inspection'
    Assert-PublicationThrows {Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__get_task @{task_id='999'}} 'target'
    Assert-PublicationThrows {Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__get_task @{task_id='100';include_subtasks=$true}} 'only the target'
    Assert-PublicationThrows {Invoke-GuardFixture PreToolUse Bash @{command='anything'}} 'cannot use'
    Invoke-GuardFixture PostToolUse mcp__claude_ai_Asana__get_task @{task_id='100'} '{"data":{"gid":"100","completed":false}}'
    Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='100';limit=20}
    Assert-PublicationThrows {Invoke-GuardFixture PostToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='100'} ([pscustomobject]@{data=@([pscustomobject]@{gid='900';resource_subtype='comment_added'});next_page=$null})} 'omitted text or identity'
    Assert-PublicationThrows {Invoke-GuardFixture PostToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='100'} ([pscustomobject]@{data=@([pscustomobject]@{gid='invalid';text='A comment';resource_subtype='comment_added'});next_page=$null})} 'omitted text or identity'
    Invoke-GuardFixture PostToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='100'} ([pscustomobject]@{data=@([pscustomobject]@{gid='899';resource_subtype='story_reaction_added';created_at=Get-FactoryUtcTimestamp});next_page=[pscustomobject]@{offset='page-two'}})
    Assert-PublicationThrows {Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__add_comment $add} 'inspection'
    Assert-PublicationThrows {Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='100';limit=100}} 'bounded pages'
    Assert-PublicationThrows {Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='100';limit=20;offset='skip'}} 'cursor'
    Assert-PublicationThrows {Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='100';limit=20;offset='page-two';opt_fields='gid'}} 'retain all'
    Assert-PublicationThrows {Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='100';limit=20;offset='page-two';sort_ascending=$false}} 'changed projection'
    Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='100';limit=20;offset='page-two'}
    # MCP text responses can serialize the content array, even for one block.
    $emptyPage = ConvertTo-Json -InputObject @(@{type='text';text='{"data":[],"next_page":null}'}) -Compress
    Assert-PublicationThrows {Invoke-GuardFixture PostToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='100';offset='page-two'} 'broken JSON'} 'invalid JSON'
    Assert-PublicationThrows {Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__add_comment $add} 'inspection'
    Invoke-GuardFixture PostToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='100';offset='page-two'} $emptyPage
    $commentAudit=Read-FactoryJson $prepared.paths.audit
    Assert-Publication ($commentAudit.storiesComplete -and -not $commentAudit.markerSeen -and -not $commentAudit.humanChanged -and $null -eq $commentAudit.proof) 'The string response did not complete marker-free inspection without claiming publication.'
    Assert-PublicationThrows {Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__add_comment @{task_id='100';text='Unapproved text'}} 'exact approved'
    Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__add_comment $add
    Assert-PublicationThrows {Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__add_comment $add} 'inspection'
    Invoke-GuardFixture PostToolUse mcp__claude_ai_Asana__add_comment $add @([pscustomobject]@{type='text';text='{"data":{"gid":"901"}}'})
    Assert-Publication ($null -eq (Read-FactoryJson $prepared.paths.audit).proof) 'The write response counted as native read-back.'
    Invoke-GuardFixture PreToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='100';limit=20}
    $postedPage = @{data=@(@{gid='901';text=$guardClaim.text;resource_subtype='comment_added';created_at=Get-FactoryUtcTimestamp});next_page=$null}|ConvertTo-Json -Depth 4 -Compress
    $postedResponse = ConvertTo-Json -InputObject @(@{type='text';text=$postedPage}) -Compress
    Invoke-GuardFixture PostToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='100'} $postedResponse
    $guardAudit=Read-FactoryJson $prepared.paths.audit
    Assert-Publication ($guardAudit.mutationAttempted -and $guardAudit.proof.storyGid -ceq '901' -and $guardAudit.proof.observedText -ceq $guardClaim.text) 'Native string read-back did not prove the exact comment after one write attempt.'
    Write-FactoryJsonAtomic $proof @{id=$guardClaim.id;claimId=$guardClaim.claimId;url=$guardAudit.proof.url;observedText=$guardAudit.proof.observedText}
    $null=Invoke-FactoryRockBrowserControl $rock confirm -ReceiptFile $proof

    # A failed coordinator comment may have a complete, marker-free native
    # inspection. Recover its exact blocked claim without a retry/claim race.
    $recoveryId=Add-FactoryRockBrowserItem $rock '100' 'blocked-comment-absence' -Text 'A recoverable coordinator milestone.'
    foreach($ctx in $contexts){$request=@(Get-FactoryRockPublicationReviews $rock $ctx.repositoryRoot|Where-Object id -eq $recoveryId)[0];Write-FactoryJsonAtomic $reviewFile @{id=$recoveryId;revision=$request.revision;factsHash=$request.factsHash;decision='approve'};$null=Submit-FactoryRockPublicationReview $rock $ctx $reviewFile}
    $recoveryClaim=Invoke-FactoryRockBrowserControl $rock claim '100'
    Assert-Publication ($recoveryClaim.id -ceq $recoveryId -and $recoveryClaim.kind -eq 'comment') 'Recovery fixture did not claim the approved comment.'
    $recoveryPaths=New-FactoryRockPublisherRequest $rock $recoveryClaim
    $hookInput=[pscustomobject]@{hook_event_name='PostToolUse';tool_name='mcp__claude_ai_Asana__get_task';tool_input=[pscustomobject]@{task_id='100'};tool_response=[pscustomobject]@{data=[pscustomobject]@{gid='100';completed=$false}}}
    Invoke-FactoryRockAsanaToolHook $rock $recoveryClaim.id $recoveryClaim.claimId $hookInput
    $hookInput.tool_name='mcp__claude_ai_Asana__get_task_stories'
    $hookInput.tool_response=[pscustomobject]@{data=@();next_page=$null}
    Invoke-FactoryRockAsanaToolHook $rock $recoveryClaim.id $recoveryClaim.claimId $hookInput
    $recoveryAudit=Read-FactoryJson $recoveryPaths.paths.audit
    Assert-Publication ($recoveryAudit.taskRead -and $recoveryAudit.storiesComplete -and -not $recoveryAudit.markerSeen -and -not $recoveryAudit.mutationAttempted) 'Recovery fixture lacks complete native absence evidence.'
    Write-FactoryJsonAtomic $proof @{id=$recoveryId;claimId=$recoveryClaim.claimId;reason='Coordinator exited before a write.'}
    $blockedComment=Invoke-FactoryRockBrowserControl $rock defer -ReceiptFile $proof
    Assert-Publication ($blockedComment.status -eq 'blocked' -and $blockedComment.needsVerification) 'Uncertain comment did not block.'
    Write-FactoryJsonAtomic $proof @{id=$recoveryId;claimId=$recoveryClaim.claimId;url=$recoveryClaim.url;observedText='Complete native story inspection; no matching marker.'}
    $wrongClaim=Read-FactoryJson $proof;$wrongClaim.claimId='wrong';Write-FactoryJsonAtomic $proof $wrongClaim
    Assert-PublicationThrows {Invoke-FactoryRockBrowserControl $rock absent -ReceiptFile $proof} 'stale or missing claim'
    $wrongClaim.claimId=$recoveryClaim.claimId;$wrongClaim.observedText=$recoveryClaim.marker;Write-FactoryJsonAtomic $proof $wrongClaim
    Assert-PublicationThrows {Invoke-FactoryRockBrowserControl $rock absent -ReceiptFile $proof} 'marker-free inspection'
    $wrongClaim.observedText='Complete native story inspection; no matching marker.';Write-FactoryJsonAtomic $proof $wrongClaim
    $recoveredComment=Invoke-FactoryRockBrowserControl $rock absent -ReceiptFile $proof
    Assert-Publication ($recoveredComment.status -eq 'pending' -and -not $recoveredComment.needsVerification -and $recoveredComment.receipt.claimId -ceq $recoveryClaim.claimId) 'Exact blocked comment absence did not recover without a second claim.'
    $postRecoveryClaim=Invoke-FactoryRockBrowserControl $rock claim '100'
    Assert-Publication ($postRecoveryClaim.id -ceq $recoveryId -and -not $postRecoveryClaim.needsVerification) 'Recovered comment could not be claimed for its first safe write.'
    Write-FactoryJsonAtomic $proof @{id=$recoveryId;claimId=$postRecoveryClaim.claimId;url=$postRecoveryClaim.url;observedText=$postRecoveryClaim.text}
    $null=Invoke-FactoryRockBrowserControl $rock confirm -ReceiptFile $proof

    # Without a complete native audit, blocked recovery still requires an
    # explicit all-comments inspection from the orchestrator.
    $browserAbsenceId=Add-FactoryRockBrowserItem $rock '100' 'blocked-comment-browser-absence' -Text 'A second recoverable milestone.'
    foreach($ctx in $contexts){$request=@(Get-FactoryRockPublicationReviews $rock $ctx.repositoryRoot|Where-Object id -eq $browserAbsenceId)[0];Write-FactoryJsonAtomic $reviewFile @{id=$browserAbsenceId;revision=$request.revision;factsHash=$request.factsHash;decision='approve'};$null=Submit-FactoryRockPublicationReview $rock $ctx $reviewFile}
    $browserAbsenceClaim=Invoke-FactoryRockBrowserControl $rock claim '100'
    Assert-Publication ($browserAbsenceClaim.id -ceq $browserAbsenceId) 'Browser absence fixture claimed another item.'
    $browserPaths=New-FactoryRockPublisherRequest $rock $browserAbsenceClaim
    $browserAudit=Read-FactoryJson $browserPaths.paths.audit
    $browserAudit.taskRead=$true;$browserAudit.storiesComplete=$true;$browserAudit.mutationAttempted=$true
    Write-FactoryRockJson $browserPaths.paths.audit $browserAudit
    Write-FactoryJsonAtomic $proof @{id=$browserAbsenceId;claimId=$browserAbsenceClaim.claimId;reason='Outcome unknown.'}
    $null=Invoke-FactoryRockBrowserControl $rock defer -ReceiptFile $proof
    Write-FactoryJsonAtomic $proof @{id=$browserAbsenceId;claimId=$browserAbsenceClaim.claimId;url=$browserAbsenceClaim.url;observedText='All comments inspected; marker absent.'}
    Assert-PublicationThrows {Invoke-FactoryRockBrowserControl $rock absent -ReceiptFile $proof} 'complete marker-free inspection'
    $browserReceipt=Read-FactoryJson $proof;Set-FactoryProperty $browserReceipt 'allCommentsInspected' $true;Write-FactoryJsonAtomic $proof $browserReceipt
    $browserRecovered=Invoke-FactoryRockBrowserControl $rock absent -ReceiptFile $proof
    Assert-Publication ($browserRecovered.status -eq 'pending' -and -not $browserRecovered.needsVerification) 'Explicit complete browser inspection did not recover the blocked comment.'
    $browserClaim=Invoke-FactoryRockBrowserControl $rock claim '100'
    Write-FactoryJsonAtomic $proof @{id=$browserClaim.id;claimId=$browserClaim.claimId;url=$browserClaim.url;observedText=$browserClaim.text}
    $null=Invoke-FactoryRockBrowserControl $rock confirm -ReceiptFile $proof

    # Ready delivery is handled natively, not fed back to the planning model.
    $nativeEvent=Add-FactoryRockEvent $rock '100' 'native-publication-ready-probe' @{kind='publication-ready';owner=$false;itemId=$guardId;revision=1}
    $script:publicationPlanningCalls=0
    $model={param($prompt,$request)$script:publicationPlanningCalls++;@{version=1;eventId=$request.event.id;summary='Task inputs recorded';decisions=@();actions=@()}|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 8 -Compress}
    $null=Invoke-FactoryRockCoordinatorCycle $rock -ModelInvoker $model
    Assert-Publication ((Read-FactoryJson $nativeEvent).status -eq 'completed') 'Native publication signal was not dispatched.'
    $script:publicationPlanningCalls=0
    $null=Invoke-FactoryRockCoordinatorCycle $rock -ModelInvoker $model
    Assert-Publication ($script:publicationPlanningCalls -eq 0) 'Unchanged publication queue caused another planning call.'

    # The real existing update_tasks schema uses tasks[].task (not task_id).
    $cfg=Read-FactoryJson $one.configPath
    Set-FactoryProperty $cfg.asana 'fields' ([pscustomobject]@{factory='901';done='902';resolution='903';resolutionFixed='904'})
    Write-FactoryJsonAtomic $one.configPath $cfg
    Set-FactoryProperty $a 'rockId' '100';Set-PublicationTasks $one @($a)
    Sync-FactoryRockBrowserStatuses $rock $one (Read-FactoryJson $one.statePath)
    $statusClaim=Invoke-FactoryRockBrowserControl $rock claim '100'
    Assert-Publication ($statusClaim.kind -eq 'status' -and $statusClaim.factoryState -eq 'Done') 'Native status projection was not attested.'
    Assert-Publication ($statusClaim.url -ceq 'https://app.asana.com/0/0/501') 'Status projection did not target the owned task URL.'
    $retiredReady=$statusClaim|ConvertTo-Json -Depth 20|ConvertFrom-Json -DateKind String; $retiredReady.factoryState='Ready'
    $refused=''; try{$null=Get-FactoryRockStatusMutation $rock $retiredReady}catch{$refused=$_.Exception.Message}
    Assert-Publication ($refused -match "cannot set Factory = 'Ready'") 'The publisher prepared a Factory = Ready update.'
    $statusPrepared=New-FactoryRockPublisherRequest $rock $statusClaim
    $mutation=$statusPrepared.mutation|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10 -Compress|ConvertFrom-Json -DateKind String
    Assert-Publication ($mutation.tasks[0].task -ceq '501' -and $null -eq $mutation.tasks[0].PSObject.Properties['task_id']) 'Existing Asana update_tasks schema was not respected.'
    function Invoke-StatusGuard {param($Event,$Tool,$ToolArguments,$Response=$null) Invoke-FactoryRockAsanaToolHook $rock $statusClaim.id $statusClaim.claimId ([pscustomobject]@{hook_event_name=$Event;tool_name=$Tool;tool_input=$ToolArguments;tool_response=$Response})}
    $openTask=[pscustomobject]@{data=[pscustomobject]@{gid='501';completed=$false;custom_fields=@([pscustomobject]@{gid='901';enum_value=[pscustomobject]@{gid='905'}})}}
    Invoke-StatusGuard PostToolUse mcp__claude_ai_Asana__get_task @{task_id='501'} $openTask
    Invoke-StatusGuard PostToolUse mcp__claude_ai_Asana__get_task_stories @{task_id='501'} ([pscustomobject]@{data=@([pscustomobject]@{gid='898';resource_subtype='story_reaction_added';created_at=Get-FactoryUtcTimestamp});next_page=$null})
    $statusInspection=Read-FactoryJson $statusPrepared.paths.audit
    Assert-Publication ($statusInspection.storiesComplete -and -not $statusInspection.markerSeen -and -not $statusInspection.humanChanged) 'A textless reaction prevented complete, marker-free status inspection.'
    Set-FactoryProperty $mutation.tasks[0] 'assignee' 'me'
    Assert-PublicationThrows {Invoke-StatusGuard PreToolUse mcp__claude_ai_Asana__update_tasks $mutation} 'unapproved fields'
    $mutation.tasks[0].PSObject.Properties.Remove('assignee')
    Set-FactoryProperty $openTask.data 'resource_subtype' 'approval'
    Invoke-StatusGuard PostToolUse mcp__claude_ai_Asana__get_task @{task_id='501'} $openTask
    Assert-PublicationThrows {Invoke-StatusGuard PreToolUse mcp__claude_ai_Asana__update_tasks $mutation} 'human approval'
    $openTask.data.resource_subtype='default_task'
    Invoke-StatusGuard PostToolUse mcp__claude_ai_Asana__get_task @{task_id='501'} $openTask
    $a.attempts=3;Set-PublicationTasks $one @($a)
    Assert-PublicationThrows {Invoke-StatusGuard PreToolUse mcp__claude_ai_Asana__update_tasks $mutation} 'stale'
    $a.attempts=2;Set-PublicationTasks $one @($a)
    Invoke-StatusGuard PreToolUse mcp__claude_ai_Asana__update_tasks $mutation
    Invoke-StatusGuard PostToolUse mcp__claude_ai_Asana__get_task @{task_id='501'} ([pscustomobject]@{data=[pscustomobject]@{gid='501';completed=$true;custom_fields=@([pscustomobject]@{gid='901';enum_value=[pscustomobject]@{gid='902'}},[pscustomobject]@{gid='903';enum_value=[pscustomobject]@{gid='904'}})}})
    $statusAudit=Read-FactoryJson $statusPrepared.paths.audit
    Assert-Publication ($statusAudit.proof.factoryState -ceq 'Done') 'Exact completed/custom field readback was not retained.'
    Write-FactoryJsonAtomic $proof @{id=$statusClaim.id;claimId=$statusClaim.claimId;url=$statusAudit.proof.url;factoryState=$statusAudit.proof.factoryState;observedText=$statusAudit.proof.observedText}
    $null=Invoke-FactoryRockBrowserControl $rock confirm -ReceiptFile $proof

    # The native lifecycle can advance while Asana already has the projected
    # value. The readback is sufficient proof; no update_tasks call is needed.
    $cfg=Read-FactoryJson $one.configPath
    Set-FactoryProperty $cfg.asana.fields 'taken' '905'
    Write-FactoryJsonAtomic $one.configPath $cfg
    $a.status='running';$a.runId='status-transition';$a.attempts=4;$a.commit=''
    Set-PublicationTasks $one @($a)
    Sync-FactoryRockBrowserStatuses $rock $one (Read-FactoryJson $one.statePath)
    $transition=Invoke-FactoryRockPublication $rock '100' -PublisherInvoker {
        param($configuration,$item)
        Assert-Publication ($item.kind -eq 'status' -and $item.factoryState -eq 'Taken') 'Transition fixture did not claim native Taken projection.'
        $prepared=New-FactoryRockPublisherRequest $configuration $item
        Invoke-FactoryRockAsanaToolHook $configuration $item.id $item.claimId ([pscustomobject]@{hook_event_name='PostToolUse';tool_name='mcp__claude_ai_Asana__get_task';tool_input=@{task_id='501'};tool_response=[pscustomobject]@{data=[pscustomobject]@{gid='501';completed=$false;custom_fields=@([pscustomobject]@{gid='901';enum_value=[pscustomobject]@{gid='905'}})}}})
        $audit=Read-FactoryJson $prepared.paths.audit
        Assert-Publication ($null -ne $audit.proof -and -not $audit.mutationAttempted) 'Existing Taken value was not proved by readback alone.'
        $a.status='awaiting-review';Set-PublicationTasks $one @($a)
        Assert-Publication (Test-FactoryRockPublicationApproved $configuration $item) 'Forward lifecycle transition did not retain exact native projection approval.'
        $a.commit='f'*40;Set-PublicationTasks $one @($a)
        Assert-Publication (-not (Test-FactoryRockPublicationApproved $configuration $item)) 'A changed commit inherited a lifecycle-only status approval.'
        $a.commit='';Set-PublicationTasks $one @($a)
        return $audit.proof
    }
    Assert-Publication ($transition.published -eq 1 -and -not @($transition.errors).Count) 'A lifecycle-only status transition blocked a proved native projection.'
    $transitionItem=@(Get-FactoryRockBrowserItems $rock|Where-Object { $_.kind -eq 'status' -and $_.sourceRunId -eq 'status-transition' -and $_.sourceAttempts -eq 4 })[0]
    Assert-Publication ($transitionItem.status -eq 'published' -and $transitionItem.publication.revision -eq 2 -and $transitionItem.publication.factories[0].facts[0].status -eq 'awaiting-review') 'Confirmed lifecycle transition was not re-attested against current native facts.'
    Assert-Publication (@(Get-FactoryRockAttentionEvents $one (Read-FactoryJson $one.configPath)|Where-Object kind -eq 'rock-publication-blocked').Count -eq 0) 'A lifecycle-only status transition raised a blocked publication edge.'

    $a.attempts=5;Set-PublicationTasks $one @($a)
    Sync-FactoryRockBrowserStatuses $rock $one (Read-FactoryJson $one.statePath)
    $uncertain=Invoke-FactoryRockBrowserControl $rock claim '100'
    Assert-Publication ($uncertain.kind -eq 'status' -and $uncertain.factoryState -eq 'Taken') 'Uncertain status fixture was not claimed.'
    Write-FactoryJsonAtomic $proof @{id=$uncertain.id;claimId=$uncertain.claimId;reason='Fixture: outcome of a possible write is unknown.'}
    $null=Invoke-FactoryRockBrowserControl $rock defer -ReceiptFile $proof
    $a.status='done';$a.commit=$head;Set-PublicationTasks $one @($a)
    Sync-FactoryRockBrowserStatuses $rock $one (Read-FactoryJson $one.statePath)
    $old=@(Get-FactoryRockBrowserItems $rock|Where-Object id -eq $uncertain.id)[0]
    Assert-Publication ($old.status -eq 'superseded' -and $old.needsVerification -and $old.receipt.reason -match 'outcome of a possible write') 'New native status did not supersede the blocked item while preserving uncertain evidence.'
    Assert-Publication (@(Get-FactoryRockAttentionEvents $one (Read-FactoryJson $one.configPath)|Where-Object kind -eq 'rock-publication-blocked').Count -eq 0) 'Superseded status kept a blocked publication edge.'
    $replacement=Invoke-FactoryRockBrowserControl $rock claim '100'
    Assert-Publication ($replacement.kind -eq 'status' -and $replacement.factoryState -eq 'Done' -and $replacement.id -cne $uncertain.id) 'New native status was not available after superseding the blocked item.'
    Write-FactoryJsonAtomic $proof @{id=$replacement.id;claimId=$replacement.claimId;url=$replacement.url;factoryState='Done';observedText='Task 501: Factory=Done'}
    $null=Invoke-FactoryRockBrowserControl $rock confirm -ReceiptFile $proof

    # A coordinator can lose its tool-read proof after a status mutation. A
    # later native lifecycle change must not prevent an exact read-back receipt.
    $a.status='running';$a.runId='missing-proof';$a.attempts=6;$a.commit=''
    Set-PublicationTasks $one @($a)
    Sync-FactoryRockBrowserStatuses $rock $one (Read-FactoryJson $one.statePath)
    $missing=Invoke-FactoryRockPublication $rock '100' -PublisherInvoker {param($configuration,$item) $null}
    $blockedStatus=@(Get-FactoryRockBrowserItems $rock|Where-Object { $_.kind -eq 'status' -and $_.sourceRunId -eq 'missing-proof' })[0]
    Assert-Publication ($missing.published -eq 0 -and $blockedStatus.status -eq 'blocked' -and $blockedStatus.needsVerification) 'Missing coordinator proof did not reproduce a blocked uncertain status.'
    $a.status='awaiting-review';$a.commit='f'*40;Set-PublicationTasks $one @($a)
    Assert-Publication (-not (Test-FactoryRockPublicationApproved $rock $blockedStatus)) 'Recovery fixture kept its original approval current.'
    Write-FactoryJsonAtomic $proof @{id=$blockedStatus.id;claimId=$blockedStatus.claimId;url=$blockedStatus.url;factoryState='Taken';observedText='Task 501: Factory=Taken, completed=False'}
    $recovered=Invoke-FactoryRockBrowserControl $rock confirm -ReceiptFile $proof
    Assert-Publication ($recovered.status -eq 'published' -and -not $recovered.needsVerification) 'Exact read-back did not retire the uncertain coordinator status.'
    $a.status='done';$a.commit=$head;Set-PublicationTasks $one @($a)

    $a.status='running';$a.runId='missing-proof-absent';$a.attempts=7;$a.commit=''
    Set-PublicationTasks $one @($a)
    Sync-FactoryRockBrowserStatuses $rock $one (Read-FactoryJson $one.statePath)
    $absentClaim=Invoke-FactoryRockBrowserControl $rock claim '100'
    Write-FactoryJsonAtomic $proof @{id=$absentClaim.id;claimId=$absentClaim.claimId;reason='The coordinator write outcome is unknown.'}
    $null=Invoke-FactoryRockBrowserControl $rock defer -ReceiptFile $proof
    $a.status='done';$a.commit=$head;Set-PublicationTasks $one @($a)
    Write-FactoryJsonAtomic $proof @{id=$absentClaim.id;claimId=$absentClaim.claimId;url=$absentClaim.url;factoryState='Done';observedText='Task 501: Factory=Done, completed=True'}
    $absent=Invoke-FactoryRockBrowserControl $rock absent -ReceiptFile $proof
    Assert-Publication ($absent.status -eq 'superseded' -and $absent.needsVerification) 'A verified absent stale status was requeued or lost its uncertainty record.'

    # Simulate the coordinator process losing its readback after an attempted
    # write. Its second process may read the field but must never write again.
    $a.status='running';$a.runId='automatic-readback';$a.attempts=8;$a.commit=''
    Set-PublicationTasks $one @($a)
    Sync-FactoryRockBrowserStatuses $rock $one (Read-FactoryJson $one.statePath)
    $nativeProcess=(Get-Command Invoke-FactoryNativeProcess).ScriptBlock
    $script:statusReadbackCalls=0
    $rock.direct.publication.transport='existing-rock'
    try {
        function Invoke-FactoryNativeProcess {
            param($Executable,$Arguments,$WorkingDirectory,$TimeoutSeconds)
            if(@($Arguments) -contains '--version'){return [pscustomobject]@{exitCode=0;stdout='2.1.295';output='2.1.295'}}
            $script:statusReadbackCalls++
            $item=@(Get-FactoryRockBrowserItems $rock|Where-Object { $_.kind -eq 'status' -and $_.sourceRunId -eq 'automatic-readback' -and $_.status -eq 'claimed' })[0]
            $paths=Get-FactoryRockPublisherPaths $rock $item.id $item.claimId
            if($script:statusReadbackCalls -eq 1){
                $audit=Read-FactoryJson $paths.audit;$audit.mutationAttempted=$true;Write-FactoryRockJson $paths.audit $audit
                return [pscustomobject]@{exitCode=0;stdout='No proof';output='No proof'}
            }
            Assert-Publication ((Read-FactoryJson $paths.request).readOnly -and @($Arguments) -contains 'mcp__claude_ai_Asana__get_task' -and @($Arguments) -notcontains 'mcp__claude_ai_Asana__update_tasks') 'Recovery process was not limited to an exact read-only task inspection.'
            Assert-PublicationThrows { Invoke-FactoryRockAsanaToolHook $rock $item.id $item.claimId ([pscustomobject]@{hook_event_name='PreToolUse';tool_name='mcp__claude_ai_Asana__update_tasks';tool_input=@{tasks=@()}}) } 'read-only'
            Invoke-FactoryRockAsanaToolHook $rock $item.id $item.claimId ([pscustomobject]@{hook_event_name='PostToolUse';tool_name='mcp__claude_ai_Asana__get_task';tool_input=@{task_id='501'};tool_response=[pscustomobject]@{data=[pscustomobject]@{gid='501';completed=$false;custom_fields=@([pscustomobject]@{gid='901';enum_value=[pscustomobject]@{gid='905'}})}}})
            $a.status='awaiting-review';$a.commit='f'*40;Set-PublicationTasks $one @($a)
            Assert-Publication (-not (Test-FactoryRockPublicationApproved $rock $item)) 'Changed native evidence did not stale the old approval.'
            return [pscustomobject]@{exitCode=0;stdout='Read complete';output='Read complete'}
        }
        $automatic=Invoke-FactoryRockPublication $rock '100'
    } finally {Set-Item function:Invoke-FactoryNativeProcess $nativeProcess;$rock.direct.publication.transport='disabled'}
    Assert-Publication ($script:statusReadbackCalls -eq 2 -and $automatic.published -eq 1 -and -not @(Get-FactoryNestedValue $automatic 'errors' @()).Count) "Coordinator did not retire an uncertain status using one native read-only pass: calls=$script:statusReadbackCalls result=$($automatic|ConvertTo-Json -Compress -Depth 5)."
    $a.status='done';$a.commit=$head;Set-PublicationTasks $one @($a)

    # A complete, conflict-free Question -> Taken inspection must not become
    # an anonymous proof failure if the model declines the exact update_tasks.
    $a.status='running';$a.runId='status-refusal';$a.attempts=80;$a.commit=''
    Set-PublicationTasks $one @($a)
    Sync-FactoryRockBrowserStatuses $rock $one (Read-FactoryJson $one.statePath)
    $script:refusalCalls=0
    $rock.direct.publication.transport='existing-rock'
    try {
        function Invoke-FactoryNativeProcess {
            param($Executable,$Arguments,$WorkingDirectory,$TimeoutSeconds)
            if(@($Arguments) -contains '--version'){return [pscustomobject]@{exitCode=0;stdout='2.1.295';output='2.1.295'}}
            $script:refusalCalls++
            $item=@(Get-FactoryRockBrowserItems $rock|Where-Object { $_.sourceRunId -eq 'status-refusal' -and $_.status -eq 'claimed' })[0]
            $paths=Get-FactoryRockPublisherPaths $rock $item.id $item.claimId
            $oldField=[pscustomobject]@{data=[pscustomobject]@{gid='501';completed=$false;resource_subtype='default_task';custom_fields=@([pscustomobject]@{gid='901';enum_value=[pscustomobject]@{gid='902'}})}}
            Invoke-FactoryRockAsanaToolHook $rock $item.id $item.claimId ([pscustomobject]@{hook_event_name='PostToolUse';tool_name='mcp__claude_ai_Asana__get_task';tool_input=@{task_id='501'};tool_response=$oldField})
            if($script:refusalCalls -eq 1){
                Assert-Publication ((@($Arguments) -join ' ') -match 'Question to Taken is an approved forward lifecycle move') 'Status prompt did not require the exact safe forward mutation.'
                Invoke-FactoryRockAsanaToolHook $rock $item.id $item.claimId ([pscustomobject]@{hook_event_name='PostToolUse';tool_name='mcp__claude_ai_Asana__get_task_stories';tool_input=@{task_id='501'};tool_response=[pscustomobject]@{data=@();next_page=$null}})
                return [pscustomobject]@{exitCode=0;stdout='{"result":"DECLINED: I treated Question to Taken as unsafe."}';output=''}
            }
            Assert-Publication ((Read-FactoryJson $paths.request).readOnly -and @($Arguments) -notcontains 'mcp__claude_ai_Asana__update_tasks') 'Refused status readback was allowed to write.'
            return [pscustomobject]@{exitCode=0;stdout='{"result":"Still Question."}';output=''}
        }
        $refusedStatus=Invoke-FactoryRockPublication $rock '100'
    } finally {Set-Item function:Invoke-FactoryNativeProcess $nativeProcess;$rock.direct.publication.transport='disabled'}
    $refusalItem=@(Get-FactoryRockBrowserItems $rock|Where-Object sourceRunId -eq 'status-refusal')[0]
    $refusalAudit=Read-FactoryJson (Get-FactoryRockPublisherPaths $rock $refusalItem.id $refusalItem.claimId).audit
    Assert-Publication ($script:refusalCalls -eq 2 -and $refusedStatus.published -eq 0 -and $refusalItem.status -eq 'blocked' -and
        $refusalItem.error -match 'declined the exact status mutation' -and $refusalAudit.modelOutcome -match 'Question to Taken as unsafe' -and
        -not $refusalAudit.mutationAttempted -and $null -eq $refusalAudit.proof) 'Coordinator refusal lost its reason or was confused with an uncertain write.'
    $a.status='done';$a.commit=$head;Set-PublicationTasks $one @($a)

    $a.status='running';$a.runId='empty-field-retry';$a.attempts=9;$a.commit=''
    Set-PublicationTasks $one @($a)
    Sync-FactoryRockBrowserStatuses $rock $one (Read-FactoryJson $one.statePath)
    $script:emptyFieldWrites=0
    $rock.direct.publication.transport='existing-rock'
    try {
        function Invoke-FactoryNativeProcess {
            param($Executable,$Arguments,$WorkingDirectory,$TimeoutSeconds)
            if($Executable -cne 'must-never-run'){return & $nativeProcess @PSBoundParameters}
            if(@($Arguments) -contains '--version'){return [pscustomobject]@{exitCode=0;stdout='2.1.295'}}
            $item=@(Get-FactoryRockBrowserItems $rock|Where-Object { $_.sourceRunId -eq 'empty-field-retry' -and $_.status -eq 'claimed' })[0]
            $paths=Get-FactoryRockPublisherPaths $rock $item.id $item.claimId
            $taskRead=[pscustomobject]@{hook_event_name='PostToolUse';tool_name='mcp__claude_ai_Asana__get_task';tool_input=@{task_id='501'};tool_response=[pscustomobject]@{data=[pscustomobject]@{gid='501';completed=$false;custom_fields=@([pscustomobject]@{gid='901'})}}}
            $write=[pscustomobject]@{hook_event_name='PreToolUse';tool_name='mcp__claude_ai_Asana__update_tasks';tool_input=(Get-FactoryRockStatusMutation $rock $item|ConvertTo-Json -Depth 10|ConvertFrom-Json)}
            $readOnly=[bool](Get-FactoryNestedValue (Read-FactoryJson $paths.request) 'readOnly' $false)
            if(-not $readOnly){
                Invoke-FactoryRockAsanaToolHook $rock $item.id $item.claimId $taskRead
                Invoke-FactoryRockAsanaToolHook $rock $item.id $item.claimId ([pscustomobject]@{hook_event_name='PostToolUse';tool_name='mcp__claude_ai_Asana__get_task_stories';tool_input=@{task_id='501'};tool_response=[pscustomobject]@{data=@();next_page=$null}})
                if($item.needsVerification){
                    Assert-PublicationThrows {Invoke-FactoryRockAsanaToolHook $rock $item.id $item.claimId $write} 'needs recovery'
                }
            }
            $taskRead.tool_response.data.custom_fields[0]=[pscustomobject]@{gid='901';enum_value=$null}
            Invoke-FactoryRockAsanaToolHook $rock $item.id $item.claimId $taskRead
            if($item.needsVerification -and -not $readOnly){
                try { Invoke-FactoryRockAsanaToolHook $rock $item.id $item.claimId $write }
                catch { if($_.Exception.Message -match 'needs recovery'){return [pscustomobject]@{exitCode=0}};throw }
                $script:emptyFieldWrites++
                Assert-PublicationThrows {Invoke-FactoryRockAsanaToolHook $rock $item.id $item.claimId $write} 'inspection'
                $taskRead.tool_response.data.custom_fields[0].enum_value=[pscustomobject]@{gid='905'}
                Invoke-FactoryRockAsanaToolHook $rock $item.id $item.claimId $taskRead
            }
            return [pscustomobject]@{exitCode=0}
        }
        $emptyFirst=Invoke-FactoryRockPublication $rock '100'
        $emptyBlocked=@(Get-FactoryRockBrowserItems $rock|Where-Object sourceRunId -eq 'empty-field-retry')[0]
        $emptyAudit=Read-FactoryJson (Get-FactoryRockPublisherPaths $rock $emptyBlocked.id $emptyBlocked.claimId).audit
        Assert-Publication ($emptyFirst.published -eq 0 -and $emptyBlocked.status -eq 'blocked' -and $emptyBlocked.needsVerification -and $emptyAudit.taskRead -and $emptyAudit.factoryFieldSeen -and $emptyAudit.storiesComplete -and -not $emptyAudit.mutationAttempted) 'An empty Factory field without a write did not reproduce the blocked status.'
        Write-FactoryJsonAtomic $proof @{id=$emptyBlocked.id;claimId=$emptyBlocked.claimId}
        $emptyRetry=Invoke-FactoryRockBrowserControl $rock retry -ReceiptFile $proof
        Assert-Publication ($emptyRetry.status -eq 'pending' -and $emptyRetry.needsVerification) 'Retry did not retain the need for fresh verification.'
        $emptyRetried=Invoke-FactoryRockPublication $rock '100'
    } finally {Set-Item function:Invoke-FactoryNativeProcess $nativeProcess;$rock.direct.publication.transport='disabled'}

    $a.runId='empty-field-receipt';$a.attempts=10;Set-PublicationTasks $one @($a)
    Sync-FactoryRockBrowserStatuses $rock $one (Read-FactoryJson $one.statePath)
    $emptyClaim=Invoke-FactoryRockBrowserControl $rock claim '100'
    Write-FactoryJsonAtomic $proof @{id=$emptyClaim.id;claimId=$emptyClaim.claimId;reason='The coordinator write outcome is unknown.'}
    $null=Invoke-FactoryRockBrowserControl $rock defer -ReceiptFile $proof
    $emptyReceipt=@{id=$emptyClaim.id;claimId=$emptyClaim.claimId;url=$emptyClaim.url;observedText='Task 501: Factory=(empty), completed=False'}
    Write-FactoryJsonAtomic $proof $emptyReceipt
    Assert-PublicationThrows {Invoke-FactoryRockBrowserControl $rock absent -ReceiptFile $proof} 'exact different Factory field'
    $emptyReceipt.factoryState='';$emptyReceipt.observedText='Task 501: Factory=Taken'
    Write-FactoryJsonAtomic $proof $emptyReceipt
    Assert-PublicationThrows {Invoke-FactoryRockBrowserControl $rock absent -ReceiptFile $proof} 'exact different Factory field'
    $emptyReceipt.observedText='Task 501: Factory=(empty), completed=False'
    Write-FactoryJsonAtomic $proof $emptyReceipt
    $emptyReceiptError=''
    try { $emptyRecovered=Invoke-FactoryRockBrowserControl $rock absent -ReceiptFile $proof }
    catch { $emptyReceiptError=$_.Exception.Message }
    Assert-Publication ($emptyRetried.published -eq 1 -and $script:emptyFieldWrites -eq 1 -and -not @($emptyRetried.errors).Count -and -not $emptyReceiptError) "Empty status recovery failed. Retry: $($emptyRetried.errors -join ', '); receipt: $emptyReceiptError"
    Assert-Publication ($emptyRecovered.status -eq 'pending' -and -not $emptyRecovered.needsVerification -and $emptyRecovered.receipt.claimId -ceq $emptyClaim.claimId) 'Exact empty field receipt did not requeue the current status.'
    $freshClaim=Invoke-FactoryRockBrowserControl $rock claim '100'
    Assert-Publication ($freshClaim.id -ceq $emptyClaim.id -and $freshClaim.claimId -cne $emptyClaim.claimId -and -not $freshClaim.needsVerification) 'The recovered status was not available for a fresh claim.'
    Write-FactoryJsonAtomic $proof @{id=$freshClaim.id;claimId=$freshClaim.claimId;url=$freshClaim.url;factoryState='Taken';observedText='Task 501: Factory=Taken'}
    $null=Invoke-FactoryRockBrowserControl $rock confirm -ReceiptFile $proof
    $a.status='done';$a.commit=$head;Set-PublicationTasks $one @($a)

    $humanId=Add-FactoryRockBrowserItem $rock '100' 'human-hold' -Text 'This proposal must yield to a newer human instruction.'
    foreach($ctx in $contexts){$request=@(Get-FactoryRockPublicationReviews $rock $ctx.repositoryRoot|Where-Object id -eq $humanId)[0];Write-FactoryJsonAtomic $reviewFile @{id=$humanId;revision=$request.revision;factsHash=$request.factsHash;decision='approve'};$null=Submit-FactoryRockPublicationReview $rock $ctx $reviewFile}
    $humanClaim=Invoke-FactoryRockBrowserControl $rock claim '100'
    $null=New-FactoryRockPublisherRequest $rock $humanClaim
    Invoke-FactoryRockAsanaToolHook $rock $humanClaim.id $humanClaim.claimId ([pscustomobject]@{hook_event_name='PostToolUse';tool_name='mcp__claude_ai_Asana__get_task';tool_input=@{task_id='100'};tool_response=[pscustomobject]@{data=[pscustomobject]@{gid='100';completed=$false}}})
    Invoke-FactoryRockAsanaToolHook $rock $humanClaim.id $humanClaim.claimId ([pscustomobject]@{hook_event_name='PostToolUse';tool_name='mcp__claude_ai_Asana__get_task_stories';tool_input=@{task_id='100'};tool_response=[pscustomobject]@{data=@([pscustomobject]@{gid='999';text='Hold this update until I verify it.';resource_subtype='comment_added';created_at=[DateTimeOffset]::UtcNow.AddSeconds(2).ToString('o')});next_page=$null}})
    Assert-PublicationThrows {Invoke-FactoryRockAsanaToolHook $rock $humanClaim.id $humanClaim.claimId ([pscustomobject]@{hook_event_name='PreToolUse';tool_name='mcp__claude_ai_Asana__add_comment';tool_input=[pscustomobject]@{task_id='100';text=$humanClaim.text}})} 'conflict-free'
    Write-FactoryJsonAtomic $proof @{id=$humanClaim.id;claimId=$humanClaim.claimId;reason='New human hold requires inspection.'}
    $null=Invoke-FactoryRockBrowserControl $rock defer -ReceiptFile $proof
    Assert-Publication (@(Get-FactoryRockAttentionEvents $one (Read-FactoryJson $one.configPath)|Where-Object kind -eq 'rock-publication-blocked').Count -eq 1) 'Blocked coordinator delivery disappeared from native attention.'

    $deliveryId=Add-FactoryRockBrowserItem $rock '100' 'driver-proof' -Text 'Native delivery callback milestone.'
    foreach($ctx in $contexts){$request=@(Get-FactoryRockPublicationReviews $rock $ctx.repositoryRoot|Where-Object id -eq $deliveryId)[0];Write-FactoryJsonAtomic $reviewFile @{id=$deliveryId;revision=$request.revision;factsHash=$request.factsHash;decision='approve'};$null=Submit-FactoryRockPublicationReview $rock $ctx $reviewFile}
    $pauseMutex=Enter-FactoryMutex $one.projectKey
    try{$pausedState=Read-FactoryJson $one.statePath;$pausedState.paused=$true;Write-FactoryJsonAtomic $one.statePath $pausedState}finally{Exit-FactoryMutex $pauseMutex}
    $pausedDelivery=Invoke-FactoryRockPublication $rock '100' -PublisherInvoker {throw 'Paused factory reached its publisher.'}
    Assert-Publication ($pausedDelivery.published -eq 0 -and $pausedDelivery.empty) 'A factory pause did not block coordinator publication.'
    $pauseMutex=Enter-FactoryMutex $one.projectKey
    try{$pausedState=Read-FactoryJson $one.statePath;$pausedState.paused=$false;Write-FactoryJsonAtomic $one.statePath $pausedState}finally{Exit-FactoryMutex $pauseMutex}
    foreach($ctx in $contexts){$request=@(Get-FactoryRockPublicationReviews $rock $ctx.repositoryRoot|Where-Object id -eq $deliveryId)[0];Write-FactoryJsonAtomic $reviewFile @{id=$deliveryId;revision=$request.revision;factsHash=$request.factsHash;decision='approve'};$null=Submit-FactoryRockPublicationReview $rock $ctx $reviewFile}
    $delivered=Invoke-FactoryRockCoordinatorCycle $rock -Epic alpha -ModelInvoker $model -PublisherInvoker {param($cfg,$item) [pscustomobject]@{url=$item.url;observedText=$item.text}}
    Assert-Publication ($delivered.publication.published -eq 1 -and @((Get-FactoryRockBrowserItems $rock)|Where-Object { $_.id -eq $deliveryId -and $_.status -eq 'published' }).Count -eq 1) 'Native publication driver failed for a named ROCK selector.'

    # Actual native add intake stays out of the legacy Asana question loop.
    $intake=Join-Path $fixture 'intake.json'
    Write-FactoryJsonAtomic $intake @{version=1;source=@{adapter='asana';id='701';url='https://app.asana.com/0/0/701'};startMode='auto';title='Ordinary Asana add';brief="Repo: fixture/ui`nA real normalized intake fixture";acceptanceCriteria=@('Native completion');sourceNotes=@();sourceError=$null}
    $null=& (Join-Path $PluginRoot 'scripts\enqueue-task.ps1') -Repository $one.repositoryRoot -IntakePath $intake -NoResume
    $ordinary=@((Read-FactoryJson $one.statePath).tasks|Where-Object id -eq '701')[0]
    Assert-Publication (-not $ordinary.asanaMode -and $ordinary.source.adapter -eq 'asana') 'Add enabled the Asana worker transport.'
    $cfg=Read-FactoryJson $one.configPath
    Assert-Publication ($null -eq (Get-FactoryPendingSourceCompletion $ordinary $cfg)) 'Queued add task requested source completion.'
    $ordinary.status='done';$ordinary.commit=$head;$ordinary.attempts=1
    Set-FactoryProperty $ordinary 'integration' ([pscustomobject]@{status='published';taskCommit=$head})
    Set-PublicationTasks $one @($a,$ordinary)
    $pending=Get-FactoryPendingSourceCompletion $ordinary $cfg
    Assert-Publication ($null -ne $pending) 'Done ordinary Asana add did not request completion.'
    Assert-Publication ($null -eq (Get-FactoryPendingSourceCompletion $a $cfg)) 'ROCK-owned task bypassed the coordinator source closure.'
    $events=@(Get-FactoryOperatorActionEvents (Read-FactoryJson $one.statePath) $cfg)
    Assert-Publication (@($events|Where-Object kind -eq 'source-completion').Count -eq 1) 'No event-driven source completion was delivered.'
    $sourceState=Read-FactoryJson $one.statePath
    $sourceFirst=Sync-FactoryAttentionState -Context $one -State $sourceState -Config $cfg
    $sourceKey=Get-FactoryAttentionEventKey @($events|Where-Object kind -eq 'source-completion')[0]
    Assert-Publication (@($sourceFirst.events|Where-Object { $_.kind -eq 'source-completion' -and $_.key -eq $sourceKey }).Count -eq 1) 'The first source-completion scan did not journal one edge.'
    $sourceAgain=Sync-FactoryAttentionState -Context $one -State $sourceState -Config $cfg
    Assert-Publication (@($sourceAgain.events|Where-Object { $_.kind -eq 'source-completion' -and $_.key -eq $sourceKey }).Count -eq 1) 'An unchanged source completion repeated on consecutive scans.'
    $omittedSourceState=$sourceState|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30|ConvertFrom-Json -DateKind String
    $omittedSourceState.paused=$true
    $null=Sync-FactoryAttentionState -Context $one -State $omittedSourceState -Config $cfg
    $sourceReturned=Sync-FactoryAttentionState -Context $one -State $sourceState -Config $cfg
    Assert-Publication (@($sourceReturned.events|Where-Object { $_.kind -eq 'source-completion' -and $_.key -eq $sourceKey }).Count -eq 1) 'An omitted source-completion scan re-journaled the same fingerprint.'
    $duplicateSourceState=$sourceState|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30|ConvertFrom-Json -DateKind String
    $duplicateSourceState.tasks=@($ordinary,$ordinary)
    $sourceDuplicate=Sync-FactoryAttentionState -Context $one -State $duplicateSourceState -Config $cfg
    Assert-Publication (@($sourceDuplicate.events|Where-Object { $_.kind -eq 'source-completion' -and $_.key -eq $sourceKey }).Count -eq 1) 'A single scan journaled duplicate source-completion keys.'
    Assert-Publication (@($sourceDuplicate.activeKeys|Where-Object { $_ -eq $sourceKey }).Count -eq 1) 'A single scan kept duplicate source-completion active keys.'
    $batchSourceState=$sourceState|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30|ConvertFrom-Json -DateKind String
    $batchSourceState.tasks=@(701..708|ForEach-Object {
        $task=$ordinary|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30|ConvertFrom-Json -DateKind String
        $task.id=[string]$_;$task.source.id=[string]$_
        Set-FactoryProperty $task 'url' "https://app.asana.com/0/0/$_"
        Set-FactoryProperty $task.source 'url' $task.url
        $task
    })
    $batchSourceState.tasks=@($batchSourceState.tasks)+@($batchSourceState.tasks[7])
    $batchFirst=Sync-FactoryAttentionState -Context $one -State $batchSourceState -Config $cfg
    $batchEdges=@($batchFirst.events|Where-Object kind -eq 'source-completion')
    Assert-Publication ($batchEdges.Count -eq 8 -and @($batchEdges.key|Select-Object -Unique).Count -eq 8) 'Eight stable sources did not yield eight unique edges.'
    Assert-Publication (@($batchFirst.activeKeys|Where-Object { $_ -in $batchEdges.key }).Count -eq 8) 'A duplicate source in one scan retained an extra active key.'
    $batchOmitted=$batchSourceState|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30|ConvertFrom-Json -DateKind String
    $batchOmitted.paused=$true
    $null=Sync-FactoryAttentionState -Context $one -State $batchOmitted -Config $cfg
    $batchReturned=Sync-FactoryAttentionState -Context $one -State $batchSourceState -Config $cfg
    Assert-Publication (@($batchReturned.events|Where-Object kind -eq 'source-completion').Count -eq 8) 'Omitting eight source completions caused repeat edges.'
    $legacyAttention=Read-FactoryJson $one.attentionPath
    $legacyDuplicate=$batchEdges[0]|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30|ConvertFrom-Json -DateKind String
    $legacyAttention.revision=[long]$legacyAttention.revision+1
    $legacyDuplicate.revision=$legacyAttention.revision
    $legacyAttention.events=@($legacyAttention.events)+@($legacyDuplicate)
    Write-FactoryJsonAtomic $one.attentionPath $legacyAttention
    $normalized=Sync-FactoryAttentionState -Context $one -State $batchSourceState -Config $cfg
    $normalizedBatch=@(Get-FactoryClaudeDeliverableEvents $normalized|Where-Object kind -eq 'source-completion')
    Assert-Publication (@($normalized.events|Where-Object kind -eq 'source-completion').Count -eq 8 -and $normalizedBatch.Count -eq 8) 'A legacy duplicate source edge survived into the delivery batch.'
    $changedSourceState=$batchSourceState|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30|ConvertFrom-Json -DateKind String
    $changedSourceState.tasks[0].runId='new-source-run'
    $changed=Sync-FactoryAttentionState -Context $one -State $changedSourceState -Config $cfg
    Assert-Publication (@($changed.events|Where-Object kind -eq 'source-completion').Count -eq 9) 'A new source fingerprint failed to create a new edge.'
    foreach($status in @('failed','held','approved','running')){$ordinary.status=$status;Assert-Publication ($null -eq (Get-FactoryPendingSourceCompletion $ordinary $cfg)) 'Unfinished task requested source closure.'}
    $ordinary.status='done';$ordinary.integration.taskCommit='a'*40
    Assert-Publication ($null -eq (Get-FactoryPendingSourceCompletion $ordinary $cfg)) 'Mismatched publication released source closure.'
    $ordinary.integration.taskCommit=$head
    $ordinary.source.id='999';Assert-Publication ($null -eq (Get-FactoryPendingSourceCompletion $ordinary $cfg)) 'Foreign Asana identity was accepted.';$ordinary.source.id='701'
    $sourceProof=Join-Path $fixture 'source-proof.json'
    $beforeConfirmation=Read-FactoryJson $one.statePath
    Write-FactoryJsonAtomic $sourceProof @{fingerprint=$pending.fingerprint;url=$pending.url;completed=$false;observedText='Task is open'}
    $badProof=Invoke-PublicationCli @('source','confirm','701','-File',$sourceProof,'-Repository',$one.repositoryRoot)
    Assert-Publication ($badProof.exitCode -ne 0) 'Source confirmation accepted an open card.'
    Write-FactoryJsonAtomic $sourceProof @{fingerprint=$pending.fingerprint;url=$pending.url;completed=$true;observedText='Completed - Ordinary Asana add (701)'}
    $success=Invoke-PublicationCli @('source','confirm','701','-File',$sourceProof,'-Repository',$one.repositoryRoot)
    Assert-Publication ($success.exitCode -eq 0 -and ($success.stdout|ConvertFrom-Json -DateKind String).confirmed) "Source closure receipt failed: $($success.output)"
    $replay=Invoke-PublicationCli @('source','confirm','701','-File',$sourceProof,'-Repository',$one.repositoryRoot)
    Assert-Publication ($replay.exitCode -eq 0 -and ($replay.stdout|ConvertFrom-Json -DateKind String).alreadyConfirmed) 'Source closure receipt was not idempotent.'
    $final=Read-FactoryJson $one.statePath
    Assert-Publication ([bool]$final.active -eq [bool]$beforeConfirmation.active -and [bool]$final.paused -eq [bool]$beforeConfirmation.paused -and -not [bool](@($final.tasks|Where-Object id -eq '701')[0].asanaMode)) 'Source completion changed Factory activity, pause or worker mode.'
    Assert-Publication ($null -eq (Get-FactoryPendingSourceCompletion @($final.tasks|Where-Object id -eq '701')[0] $cfg)) 'Confirmed source completion kept waking the orchestrator.'
    $confirmedAttention=Sync-FactoryAttentionState -Context $one -State $final -Config $cfg
    Assert-Publication (@($confirmedAttention.events|Where-Object kind -eq 'source-completion').Count -eq 9) 'Confirming a source created another completion edge.'
    Write-Output 'ROCK factory publication agreement and ordinary Asana source completion tests passed.'
}finally{
    $env:CLAUDE_FACTORY_HOME=$savedHome
    if ($contextAlias) { Remove-Alias -Name $contextAlias.Name -Scope Local }
    $absolute=[IO.Path]::GetFullPath($fixture);$prefix=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\factory-publication-tests-'
    if($absolute.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $absolute)){Remove-Item -LiteralPath $absolute -Recurse -Force}
}

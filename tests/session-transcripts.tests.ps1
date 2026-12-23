#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\session-transcripts.ps1')
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-session-transcripts-' + [Guid]::NewGuid().ToString('N'))
$utf8 = [Text.UTF8Encoding]::new($false)
$data = Join-Path $fixtureRoot 'data'
$context = [pscustomobject]@{
    projectKey = 'session-transcripts-test-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    projectData = $data; sessionsPath = Join-Path $data 'sessions'; statePath = Join-Path $data 'state.json'
    repositoryRoot = Join-Path $fixtureRoot 'repo'
}
$previousCodexHome = $env:CODEX_HOME
$previousClaudeConfig = $env:CLAUDE_CONFIG_DIR

function Assert-Transcript { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw "Session transcripts: $Message" } }
function Write-Fixture { param([string]$Name, [string[]]$Lines, [switch]$Unfinished)
    $path = Join-Path $context.sessionsPath $Name
    $text = ($Lines -join "`n") + $(if ($Unfinished) { '' } else { "`n" })
    [IO.File]::WriteAllText($path, $text, $utf8)
    return $path
}
function Read-Fixture { param([string]$Engine, [string]$Path) Read-FactorySessionMessages ([pscustomobject]@{ engine = $Engine }) $Path 's:0:' }

try {
    New-Item -ItemType Directory -Path $context.sessionsPath, $context.repositoryRoot -Force | Out-Null
    $env:CODEX_HOME = Join-Path $fixtureRoot 'codex-home'
    $env:CLAUDE_CONFIG_DIR = Join-Path $fixtureRoot 'claude-home'

    # Claude: tool results collapse into their step; a running last line is tolerated.
    $claudeLines = @(
        '{"type":"user","timestamp":"2026-12-01T10:00:00.000Z","message":{"role":"user","content":"Implement the change"}}',
        '{"type":"assistant","timestamp":"2026-12-01T10:00:05.000Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"private"},{"type":"text","text":"Checking the tree"},{"type":"tool_use","id":"tu1","name":"Bash","input":{"command":"git   status --short","description":"status"}}]}}',
        '{"type":"user","timestamp":"2026-12-01T10:00:06.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu1","content":"M a.ps1\nM b.ps1"}]}}',
        '{"type":"summary","summary":"ignored"}',
        '{"type":"assistant","timestamp":"2026-12-01T10:00:09.000Z","message":{"role":"assistant","content":[{"type":"text","text":"Done"}]}}')
    $running = '{"type":"assistant","timestamp":"2026-12-01T10:00:12.000Z","message":{"role":"assistant","content":[{"type":"text","text":"More"}]}}'
    $claude = Write-Fixture 'claude.jsonl' ($claudeLines + $running.Substring(0, 40)) -Unfinished
    $first = Read-Fixture 'claude' $claude
    Assert-Transcript ($first.partialLastLine -and $first.skippedLines -eq 0 -and @($first.messages).Count -eq 3) 'Claude partial transcript.'
    Assert-Transcript ((@($first.messages).anchor -join ',') -ceq 's:0:1,s:0:2,s:0:5') 'Claude anchors follow transcript lines.'
    $tool = $first.messages[1].tools[0]
    Assert-Transcript ($tool.name -ceq 'Bash' -and $tool.input -ceq 'git status --short' -and $tool.outputLength -eq 15) 'Claude tool summary.'
    Assert-Transcript ($first.messages[1].text -ceq 'Checking the tree' -and $first.messages[0].role -eq 'user') 'Claude text and roles.'
    $claude = Write-Fixture 'claude.jsonl' ($claudeLines + $running)
    $second = Read-Fixture 'claude' $claude
    Assert-Transcript (-not $second.partialLastLine -and @($second.messages).Count -eq 4) 'completed Claude line.'
    Assert-Transcript (((@($second.messages).anchor | Select-Object -First 3) -join ',') -ceq 's:0:1,s:0:2,s:0:5') 'anchors are stable as a transcript grows.'

    # Codex exec JSONL: started and completed events form one tool step.
    $thread = '0199aaaa-0000-7000-8000-000000000001'
    $exec = Write-Fixture 'worker-codex.jsonl' @(
        "{`"type`":`"thread.started`",`"thread_id`":`"$thread`"}", '{"type":"turn.started"}',
        '{"type":"item.started","item":{"id":"item_0","type":"command_execution","command":"bash -lc ls","aggregated_output":"","status":"in_progress"}}',
        '{"type":"item.completed","item":{"id":"item_0","type":"command_execution","command":"bash -lc ls","aggregated_output":"a\nb\n","status":"completed"}}',
        '{"type":"item.completed","item":{"id":"item_1","type":"agent_message","text":"FACTORY_RESULT"}}', '{"type":"turn.completed"}')
    $codex = Read-Fixture 'codex' $exec
    Assert-Transcript (@($codex.messages).Count -eq 2 -and $codex.messages[0].tools[0].input -ceq 'bash -lc ls' -and $codex.messages[0].tools[0].outputLength -eq 4) 'Codex exec tool step.'
    Assert-Transcript ($codex.messages[1].text -ceq 'FACTORY_RESULT' -and $codex.messages[0].anchor -ceq 's:0:3') 'Codex exec message.'

    Write-Host 'Claude and Codex transcript regressions passed.' -ForegroundColor Green

    # Gemini/Google: the worker runner log; its unfinished last line is skipped.
    $googleId = '0123456789abcdef0123456789abcdef'
    $log = Write-Fixture 'worker-google.log' @('Google worker synchronizing retained commit abc', '', 'Google worker failed during verif') -Unfinished
    $runner = Read-Fixture 'gemini' $log
    Assert-Transcript ($runner.partialLastLine -and @($runner.messages).Count -eq 1 -and $runner.messages[0].anchor -ceq 's:0:1') 'Google worker log.'
    # Google orchestrator turns have no time: reported, never attributed to a task.
    $googlePath = Write-Fixture "google-orchestrator-$googleId.json" @('{"version":1,"contents":[{"role":"user","parts":[{"text":"other task"}]}]}')
    $null = Set-FactorySessionIndexEntry -Context $context -TaskId 'T-G' -Attempt 1 -Role orchestrator -Engine gemini -SessionId $googleId -TranscriptPath $googlePath
    $unscoped = Get-FactoryTaskConversation $context 'T-G'
    Assert-Transcript ($unscoped.sessions[0].status -eq 'unscoped' -and $unscoped.sessions[0].error -and -not @($unscoped.messages).Count) 'Google orchestrator turns were attributed to a task.'

    # Full conversation: attempts, a Codex rollout, an orchestrator window and a missing file.
    $rolloutDirectory = Join-Path $env:CODEX_HOME 'sessions\2026\12\01'
    New-Item -ItemType Directory -Path $rolloutDirectory -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $rolloutDirectory "rollout-2026-12-01T12-00-00-$thread.jsonl"), (@(
        "{`"timestamp`":`"2026-12-01T12:00:00.000Z`",`"type`":`"session_meta`",`"payload`":{`"id`":`"$thread`"}}",
        '{"timestamp":"2026-12-01T12:00:01.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Retry the fix"}]}}',
        '{"timestamp":"2026-12-01T12:00:02.000Z","type":"response_item","payload":{"type":"function_call","name":"shell","arguments":"{\"command\":[\"bash\",\"-lc\",\"rg foo\"]}","call_id":"c1"}}',
        '{"timestamp":"2026-12-01T12:00:03.000Z","type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"x.ps1:1"}}',
        '{"timestamp":"2026-12-01T12:00:04.000Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Fixed"}]}}'
    ) -join "`n") + "`n", $utf8)
    $orchestratorPath = Write-Fixture 'orchestrator.jsonl' @(
        '{"type":"user","timestamp":"2026-12-01T09:00:00.000Z","message":{"role":"user","content":"another task"}}',
        '{"type":"assistant","timestamp":"2026-12-01T10:00:02.000Z","message":{"role":"assistant","content":"Worker started"}}',
        '{"type":"assistant","timestamp":"2026-12-01T13:00:00.000Z","message":{"role":"assistant","content":"later task"}}')
    $set = @{ Context = $context; TaskId = 'T-9' }
    $o = '77777777-7777-4777-8777-777777777777'
    $null = Set-FactorySessionIndexEntry @set -Attempt 1 -Role orchestrator -Engine claude -SessionId $o -TranscriptPath $orchestratorPath -StartedAt '2026-12-01T10:00:00.0000000Z' -EndedAt '2026-12-01T12:30:00.0000000Z'
    $null = Set-FactorySessionIndexEntry @set -Attempt 1 -Role worker -Engine claude -SessionId 'c1' -TranscriptPath $claude -StartedAt '2026-12-01T10:00:00.0000000Z'
    $null = Set-FactorySessionIndexEntry @set -Attempt 2 -Role worker -Engine codex -SessionId $thread -TranscriptPath $exec -StartedAt '2026-12-01T12:00:00.0000000Z'
    $null = Set-FactorySessionIndexEntry @set -Attempt 2 -Role worker -Engine codex -SessionId $thread -TranscriptPath (Join-Path $context.sessionsPath 'correction-codex.jsonl')
    $null = Set-FactorySessionIndexEntry @set -Attempt 2 -Role orchestrator -Engine gemini -SessionId $googleId -TranscriptPath (Join-Path $context.sessionsPath 'gone.json')
    $before = (Get-FileHash $claude).Hash
    $result = Get-FactoryTaskConversation $context 'T-9'
    Assert-Transcript ((Get-FileHash $claude).Hash -ceq $before) 'reading changed a transcript.'
    $byRole = @($result.sessions | ForEach-Object { "$($_.attempt)/$($_.role)/$($_.engine)/$($_.status)" }) -join ','
    Assert-Transcript ($byRole -ceq '1/orchestrator/claude/ok,1/worker/claude/ok,2/worker/codex/ok,2/worker/codex/superseded,2/orchestrator/gemini/missing') "session order: $byRole"
    Assert-Transcript (@($result.missing).Count -eq 1 -and $result.missing[0].sessionId -ceq $googleId) 'a missing transcript is reported.'
    Assert-Transcript ($result.sessions[0].outsideWindow -eq 2) 'orchestrator turns outside the attempt are excluded.'
    $order = @($result.messages | ForEach-Object { $_.text }) -join '|'
    Assert-Transcript ($order -ceq 'Implement the change|Worker started|Checking the tree|Done|More|Retry the fix||Fixed') "ordered messages: $order"
    $rollout = @($result.messages | Where-Object { $_.engine -eq 'codex' })
    Assert-Transcript ($rollout[1].anchor -ceq "${thread}:rollout:3" -and $rollout[1].tools[0].input -ceq 'bash -lc rg foo' -and $rollout[1].tools[0].outputLength -eq 7) 'Codex rollout tool step.'
    Assert-Transcript ($result.messages[1].sessionRole -eq 'orchestrator' -and $result.messages[2].sessionRole -eq 'worker') 'message session roles.'
    $again = Get-FactoryTaskConversation $context 'T-9'
    Assert-Transcript ((@($again.messages).anchor -join ',') -ceq (@($result.messages).anchor -join ',')) 'anchors differ between reads.'
    # A Codex orchestrator thread serves two attempts: each keeps its own window.
    $orchestratorThread = '0199bbbb-0000-7000-8000-000000000002'
    $rolloutLine = { param($At, $Role, $Text) '{"timestamp":"' + $At + '","type":"response_item","payload":{"type":"message","role":"' + $Role + '","content":[{"type":"input_text","text":"' + $Text + '"}]}}' }
    [IO.File]::WriteAllText((Join-Path $rolloutDirectory "rollout-2026-12-02T08-00-00-$orchestratorThread.jsonl"), (@(
        "{`"timestamp`":`"2026-12-02T08:00:00.000Z`",`"type`":`"session_meta`",`"payload`":{`"id`":`"$orchestratorThread`"}}",
        (& $rolloutLine '2026-12-02T08:30:00.000Z' 'user' 'unrelated task'), (& $rolloutLine '2026-12-02T09:10:00.000Z' 'user' 'start T-5'),
        (& $rolloutLine '2026-12-02T09:20:00.000Z' 'assistant' 'attempt 1 launched'), (& $rolloutLine '2026-12-02T11:00:00.000Z' 'user' 'between attempts'),
        (& $rolloutLine '2026-12-02T12:10:00.000Z' 'user' 'retry T-5'), (& $rolloutLine '2026-12-02T12:20:00.000Z' 'assistant' 'attempt 2 launched')
    ) -join "`n") + "`n", $utf8)
    $codexSet = @{ Context = $context; TaskId = 'T-5'; Role = 'orchestrator'; Engine = 'codex'; SessionId = $orchestratorThread }
    $null = Set-FactorySessionIndexEntry @codexSet -Attempt 1 -StartedAt '2026-12-02T09:00:00.0000000Z' -EndedAt '2026-12-02T10:00:00.0000000Z'
    $null = Set-FactorySessionIndexEntry @codexSet -Attempt 2 -StartedAt '2026-12-02T12:00:00.0000000Z'
    $shared = Get-FactoryTaskConversation $context 'T-5'
    $turns = @($shared.messages | ForEach-Object { "$($_.attempt):$($_.text)" }) -join '|'
    Assert-Transcript ($turns -ceq '1:start T-5|1:attempt 1 launched|2:retry T-5|2:attempt 2 launched') "Codex orchestrator attempts: $turns"
    Assert-Transcript ((@($shared.messages).anchor -join ',') -ceq (@(3, 4, 6, 7 | ForEach-Object { "${orchestratorThread}:rollout:$_" }) -join ',')) 'shared rollout anchors.'
    Assert-Transcript (@($shared.sessions | Where-Object { $_.status -eq 'ok' -and $_.outsideWindow -eq 3 -and $_.messageCount -eq 2 }).Count -eq 2) 'each attempt reports its own window.'

    # A path outside the transcript folders is reported, never opened.
    $outsidePath = Join-Path $fixtureRoot 'outside.jsonl'
    [IO.File]::WriteAllText($outsidePath, ($claudeLines -join "`n") + "`n", $utf8)
    $rejectedEntry = @{ taskId = 'T-R'; attempt = 1; role = 'worker'; engine = 'claude'; sessionId = 'r1'; transcriptPath = $outsidePath; startedAt = $null; endedAt = $null }
    New-Item -ItemType Directory -Path (Split-Path -Parent (Get-FactorySessionIndexPath $context 'T-R')) -Force | Out-Null
    Write-FactoryJsonAtomic -Path (Get-FactorySessionIndexPath $context 'T-R') -Value @{ version = 1; taskId = 'T-R'; entries = @($rejectedEntry) }
    $rejected = Get-FactoryTaskConversation $context 'T-R'
    Assert-Transcript ($rejected.sessions[0].status -eq 'rejected' -and @($rejected.missing).Count -eq 1 -and -not @($rejected.messages).Count) 'an outside transcript path was read.'

    # A large running transcript streams in one pass; the output is paged.
    $largeLines = [Collections.Generic.List[string]]::new()
    $bulk = 'y' * 100000
    for ($n = 1; $n -le 1000; $n++) {
        $at = '2026-12-03T10:{0:d2}:{1:d2}.000Z' -f [int][Math]::Floor($n / 60), ($n % 60)
        $tool = if ($n % 20 -eq 0) { ",{`"type`":`"tool_use`",`"id`":`"t$n`",`"name`":`"Read`",`"input`":{`"file_path`":`"f$n`"}}" } else { '' }
        $largeLines.Add("{`"type`":`"assistant`",`"timestamp`":`"$at`",`"message`":{`"role`":`"assistant`",`"content`":[{`"type`":`"text`",`"text`":`"m$n`"}$tool]}}")
        if ($tool) { $largeLines.Add("{`"type`":`"user`",`"timestamp`":`"$at`",`"message`":{`"role`":`"user`",`"content`":[{`"type`":`"tool_result`",`"tool_use_id`":`"t$n`",`"content`":`"$bulk`"}]}}") }
    }
    $large = Write-Fixture 'large.jsonl' ($largeLines + '{"type":"assistant","timestamp":"2026-12-03T11:') -Unfinished
    $null = Set-FactorySessionIndexEntry -Context $context -TaskId 'T-L' -Attempt 1 -Role worker -Engine claude -SessionId 'l1' -TranscriptPath $large
    $pageOne = Get-FactoryTaskConversation $context 'T-L' -Limit 300
    $pageFour = Get-FactoryTaskConversation $context 'T-L' -Offset 900 -Limit 300
    Assert-Transcript ($pageOne.paging.total -eq 1000 -and $pageOne.paging.returned -eq 300 -and $pageOne.paging.nextOffset -eq 300 -and @($pageOne.messages).Count -eq 300) 'large transcript first page.'
    Assert-Transcript ($pageFour.paging.returned -eq 100 -and $null -eq $pageFour.paging.nextOffset -and $pageFour.messages[99].text -ceq 'm1000') 'large transcript last page.'
    Assert-Transcript ($pageOne.messages[19].tools[0].outputLength -eq 100000 -and $pageOne.sessions[0].partialLastLine) 'large transcript tool output and running last line.'

    # A window filter reads the top-level time of a line: as text when the key occurs once,
    # by parsing when a tool result nests another timestamp, and never a nested one alone:
    # a file-history-snapshot line whose only timestamp is nested stays untimed and is kept.
    $windowState = [pscustomobject]@{ partialLastLine = $false; skippedLines = 0; outsideWindow = 0 }
    $windowFile = Write-Fixture 'windowed.jsonl' @(
        '{"type":"user","timestamp":"2026-12-04T09:00:00.000Z","message":{"role":"user","content":"before"}}',
        '{"type":"user","timestamp":"2026-12-04T13:00:00.000Z","message":{"role":"user","content":"late"},"toolUseResult":{"timestamp":"2026-12-04T10:30:00.000Z"}}',
        '{"type":"user","timestamp":"2026-12-04T10:40:00.000Z","message":{"role":"user","content":"kept"},"toolUseResult":{"timestamp":"2026-12-04T13:30:00.000Z"}}',
        '{"type":"user", "timestamp": "2026-12-04T10:50:00.000Z","message":{"role":"user","content":"spaced"}}',
        '{"type":"assistant","message":{"role":"assistant","content":"untimed"}}',
        '{"type":"file-history-snapshot","messageId":"m1","snapshot":{"messageId":"m1","trackedFileBackups":{},"timestamp":"2026-12-04T13:00:00.000Z"},"isSnapshotUpdate":false}',
        '{"type":"user","message":{"role":"user","content":"braces { in } text {"},"timestamp":"2026-12-04T09:30:00.000Z"}',
        '{"type":"user","timestamp":"2026-12-04T09:40:00.000Z","message":{"role":"user","content":"} } braces after {"}}',
        '{"type":"user","timestamp":"2026-12-04T14:00:00.000Z","message":{"role":"user","content":"after"}}')
    $window = @([pscustomobject]@{ from = [DateTime]::new(2026, 12, 4, 10, 0, 0, [DateTimeKind]::Utc); to = [DateTime]::new(2026, 12, 4, 11, 0, 0, [DateTimeKind]::Utc) })
    $kept = @(Read-FactoryTranscriptRecords $windowFile $windowState $window | ForEach-Object { $_.number })
    Assert-Transcript (($kept -join ',') -ceq '3,4,5,6' -and $windowState.outsideWindow -eq 5) "windowed lines: $($kept -join ','), outside $($windowState.outsideWindow)"
    Write-Host 'Session transcript regressions passed.' -ForegroundColor Green
} finally {
    $env:CODEX_HOME = $previousCodexHome
    $env:CLAUDE_CONFIG_DIR = $previousClaudeConfig
    # Only remove the unique, locally created fixture directory.
    $fullFixture = [IO.Path]::GetFullPath($fixtureRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
    if ((Split-Path -Parent $fullFixture) -ne $tempRoot -or (Split-Path -Leaf $fullFixture) -notlike 'factory-session-transcripts-*') {
        throw "Unsafe transcript fixture cleanup: $fullFixture"
    }
    if (Test-Path -LiteralPath $fullFixture) { Remove-Item -LiteralPath $fullFixture -Recurse -Force }
}

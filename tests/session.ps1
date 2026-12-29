# No model, network or repository writes.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../session.ps1"
. "$PSScriptRoot/../review-policy.ps1"
$codingStandards=Get-CodingStandards
$example=Get-Content "$PSScriptRoot/../implement.example.json" -Raw
$defaults=Get-SessionPolicy ([pscustomobject]@{})
function Assert-Decision($Context,$Tokens,$Expected,$Reason,$Policy=$defaults) {
    $metrics=[pscustomobject]@{threadId=[guid]::NewGuid();contextEstimate=$Context}
    $choice=Get-SessionDecision $Policy $metrics $Tokens
    if ($choice.strategy -ne $Expected -or $choice.reason -ne $Reason) { throw "Unexpected decision $choice" }
}
Assert-Decision 8192 4096 Fresh thresholds-met
Assert-Decision 8191 4096 Resume low-savings
Assert-Decision 9999 5000 Resume low-ratio
Assert-Decision 10000 5000 Fresh thresholds-met
Assert-Decision $null 1500 Resume missing-usage
Assert-Decision 2000 1500 Fresh forced-fresh @{mode='Fresh'}
Assert-Decision 20000 1500 Resume forced-resume @{mode='Resume'}
$custom=Get-SessionPolicy ('{"session":{"minRatio":1.5,"minSavingsTokens":500}}' | ConvertFrom-Json)
Assert-Decision 1500 1000 Fresh thresholds-met $custom
foreach ($bad in '{"minRatio":0}','{"minSavingsTokens":-1}','{"mode":"last"}') {
    $rejected=$false
    try { $null=Get-SessionPolicy ([pscustomobject]@{session=($bad | ConvertFrom-Json)}) } catch { $rejected=$true }
    if (!$rejected) { throw "Accepted $bad" }
}

function Get-LocalCorrectionPrompt {}
function Save-IssueChanges { if ($scenario -eq 'question') { throw 'Unexpected save' } }
function Test-Cancellation {}
function Test-UsagePauseError($Failure) { return $Failure.Exception.Message -eq 'Usage pause' }
function Invoke-Codex($Settings,$PromptText,$Sandbox,$OutputFile) {
    if (!$PromptText.Contains($codingStandards)) { throw 'Rules lost' }
    if ($Sandbox -eq 'read-only') {
        if (!$PromptText.Contains($issue.body)) { throw 'Missing specification' }
        if ($scenario -eq 'analysis-pause') { throw 'Usage pause' }
        if ($scenario -in 'analysis-failure','analysis-no-fallback','analysis-zero-retries') { throw 'Primary analysis failed' }
        if ($scenario -eq 'question') { 'REVIEW','Which result?' | Set-Content $OutputFile; return }
        if ($scenario -eq 'broken') { '{"objective":"partial"}' | Set-Content $OutputFile }
        else { '{"objective":"Fix queue","findings":"Inspect queue.ps1","constraints":"Keep order","acceptance":"FIFO tests pass"}' | Set-Content $OutputFile }
        $thread=if ($scenario -eq 'broken') {'--last'} else {'8f473ad4-b289-4912-8567-15c245fe1194'}
        $tokens=if ($scenario -eq 'small') {2100} else {31000}
        '{"type":"thread.started","thread_id":"' + $thread + '"}' | Set-Content "$OutputFile.jsonl"
        'malformed','{"type":"item.completed","item":{"text":"private transcript"}}' | Add-Content "$OutputFile.jsonl"
        if ($scenario -ne 'missing') {
            @{type='turn.completed';usage=@{input_tokens=$tokens;cached_input_tokens=1000;output_tokens=300}} |
                ConvertTo-Json -Compress | Add-Content "$OutputFile.jsonl"
        }
        return
    }
    if ($Sandbox -ne 'workspace-write' -or $PromptText.Contains('private transcript')) { throw 'Invalid implementation' }
    if ($Settings.PSObject.Properties['threadId'] -and $PromptText.Contains('Inspect queue.ps1')) { throw 'Brief repeated on resume' }
    if ($scenario -eq 'retry' -and $attempt -eq 0) {
        if (!$Settings.threadId) { throw 'Expected initial resume' }
        'BLOCKED' | Set-Content $OutputFile
        return
    }
    if ($scenario -in 'small','missing') {
        if ($Settings.threadId -ne '8f473ad4-b289-4912-8567-15c245fe1194') { throw 'Wrong resume thread' }
    } else {
        if ($Settings.PSObject.Properties['threadId']) { throw 'Unexpected resume' }
        if (!$PromptText.Contains($issue.body)) { throw 'Original specification lost' }
        if ($scenario -eq 'analysis-failure') {
            if ($attempt -ne 1 -or $Settings.model -ne 'mock' -or $PromptText.Contains('Implementation brief')) { throw 'Incorrect analysis fallback' }
        } elseif ($scenario -ne 'broken' -and (!$PromptText.Contains('Fix queue') -or
                  !$PromptText.Contains('queue.ps1') -or !$PromptText.Contains('Keep order') -or
                  !$PromptText.Contains('FIFO tests pass'))) { throw 'Bad brief' }
    }
    'COMPLETE' | Set-Content $OutputFile
    '{"type":"turn.completed","usage":{"input_tokens":1600,"output_tokens":200}}' | Set-Content "$OutputFile.jsonl"
}

$n=1
$selectedProvider='Codex'
$AllowCloudFallback=$false
foreach ($scenario in 'small','large','missing','broken','question','retry','analysis-failure','analysis-no-fallback','analysis-zero-retries','analysis-pause') {
    # The valid brief omits both restart requirements. Fresh must preserve them verbatim.
    $body=if ($scenario -eq 'large') {
        'Preserve FIFO across worker restarts. ' + ('Sample queue trace ' * 500) +
            'Acceptance: enqueue B then A, restart the worker, and verify B is dequeued before A.'
    } else { 'Preserve FIFO.' }
    $issue=[pscustomobject]@{title='Queue ordering';body=$body}
    $cfg=$example | ConvertFrom-Json
    if ($scenario -in 'retry','analysis-failure','analysis-zero-retries','analysis-pause') {
        $cfg.codex.fallback.model='mock'
        $cfg.codex.session.mode='Resume'
    }
    if ($scenario -eq 'analysis-zero-retries') { $cfg.codex.maxFallbackAttempts=0 }
    $expectedError=if ($scenario -eq 'analysis-pause') { 'Usage pause' }
        elseif ($scenario -in 'analysis-no-fallback','analysis-zero-retries') { 'Primary analysis failed' }
    $runDir=(New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ("session-"+[guid]::NewGuid()))).FullName
    $LogFile=Join-Path $runDir 'run.log'
    $cloudFallbackMarker=Join-Path $runDir 'marker'
    try {
        try {
            . "$PSScriptRoot/../implementation.ps1"
        } catch {
            if (!$expectedError -or $_.Exception.Message -ne $expectedError) { throw }
            if (Test-Path "$runDir/sessions.jsonl") { throw 'Unexpected implementation after analysis failure' }
            continue
        }
        if ($expectedError) { throw "Expected analysis to stop for $scenario" }
        if ($scenario -eq 'question') {
            if ($outcome -ne 'REVIEW' -or (Get-Content $report -Raw) -notmatch 'Which result') {throw 'Lost clarification'}
            continue
        }
        $records=@(Get-Content "$runDir/sessions.jsonl" | ConvertFrom-Json)
        if ($scenario -eq 'retry') {
            if ($records.Count -ne 2 -or $records[0].outcome -ne 'BLOCKED' -or $records[1].reason -ne 'retry' -or
                $records[1].strategy -ne 'Fresh') { throw 'Retry did not preserve both outcomes' }
        } elseif ($records.Count -ne 1) { throw 'Unexpected attempt count' }
        $logged=$records[-1]
        if ($scenario -eq 'retry' -and $records[0].usedBrief) { throw 'Incorrect brief telemetry on initial resume' }
        $expectedBrief=$scenario -in 'large','retry'
        if ($logged.usedBrief -ne $expectedBrief) { throw "Incorrect brief telemetry for $scenario" }
        if ($scenario -eq 'analysis-failure' -and ($logged.attempt -ne 1 -or $logged.strategy -ne 'Fresh' -or
            $logged.reason -ne 'retry' -or (Get-Content $LogFile -Raw) -notmatch 'Retry after issue analysis failure')) {
            throw 'Analysis failure did not use configured fallback'
        }
        if ($logged.outcome -ne 'COMPLETE' -or $logged.implementation.output_tokens -ne 200) { throw 'Missing result' }
        if ($scenario -eq 'large' -and ($logged.contextEstimate -ne 30300 -or $logged.strategy -ne 'Fresh')) { throw 'Large issue decision' }
        if ($scenario -eq 'broken' -and $logged.reason -ne 'missing-thread') { throw 'Unsafe thread fallback' }
        if ($scenario -eq 'missing' -and $logged.reason -ne 'missing-usage') { throw 'Usage fallback' }
    } finally {
        Remove-Item -LiteralPath $runDir -Recurse -Force
    }
}
'PASS: session thresholds, policy, analysis, handoff, fallback, usage and outcomes'

# No model, network or repository writes.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../session.ps1"
. "$PSScriptRoot/../review-policy.ps1"
$codingStandards=Get-CodingStandards
$example=Get-Content "$PSScriptRoot/../implement.example.json" -Raw
$defaults=Get-SessionPolicy ([pscustomobject]@{})
function Assert-Decision($Context,$Tokens,$Expected,$Reason,$Policy=$defaults,$SessionSandbox='workspace-write') {
    $metrics=[pscustomobject]@{threadId=[guid]::NewGuid();contextEstimate=$Context}
    $choice=Get-SessionDecision $Policy $metrics $Tokens $SessionSandbox 'workspace-write'
    if ($choice.strategy -ne $Expected -or $choice.reason -ne $Reason) { throw "Unexpected decision $choice" }
}
Assert-Decision 8192 4096 Fresh thresholds-met
Assert-Decision 8191 4096 Resume low-savings
Assert-Decision 9999 5000 Resume low-ratio
Assert-Decision 10000 5000 Fresh thresholds-met
Assert-Decision $null 1500 Resume missing-usage
Assert-Decision 2000 1500 Fresh forced-fresh @{mode='Fresh'}
Assert-Decision 20000 1500 Resume forced-resume @{mode='Resume'}
Assert-Decision 2000 1500 Fresh incompatible-session-permissions $defaults 'read-only'
Assert-Decision 2000 1500 Fresh incompatible-session-permissions @{mode='Resume'} 'read-only'
Assert-Decision 2000 1500 Fresh unknown-session-permissions $defaults $null
Assert-Decision 2000 1500 Fresh unknown-session-permissions @{mode='Resume'} $null
Assert-Decision 2000 1500 Fresh unknown-session-permissions @{mode='Resume'} 'unknown'
Assert-Decision $null 1500 Fresh unknown-session-permissions $defaults 'invalid'
Assert-Decision 2000 1500 Resume low-savings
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
# Only this fixture simulates a pre-existing compatible thread. Keep real analysis read-only.
function Invoke-CompatibleFixture {
    function Get-CompatibleDecision($Policy,$Metrics,$PromptTokens,$SessionSandbox,$ImplementationSandbox) {
        & $realDecision $Policy $Metrics $PromptTokens 'workspace-write' $ImplementationSandbox
    }
    $realDecision=${function:Get-SessionDecision}
    Set-Alias -Name Get-SessionDecision -Value Get-CompatibleDecision -Scope Local
    . "$PSScriptRoot/../implementation.ps1"
}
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
    if ($Settings.PSObject.Properties['threadId']) {
        if ($scenario -notlike 'resume-*' -or $Settings.PSObject.TypeNames[0] -cne 'ReadyPilot.Resume' -or
            $PromptText.Contains('Inspect queue.ps1') -or
            $Settings.threadId -ne '8f473ad4-b289-4912-8567-15c245fe1194') { throw 'Unexpected resume prompt or thread' }
        if ($scenario -eq 'resume-success') {
            'COMPLETE' | Set-Content $OutputFile
            '{"type":"turn.completed","usage":{"input_tokens":700,"output_tokens":200}}' | Set-Content "$OutputFile.jsonl"
            return
        }
        if ($scenario -eq 'resume-blocked') {
            'BLOCKED','Windows sandbox failed: CreateProcessAsUserW failed: 5' | Set-Content $OutputFile
            return
        }
        if ($scenario -eq 'resume-failure-twice') {
            '{"type":"turn.failed","error":{"message":"sandbox permission profile mismatch"}}' | Set-Content "$OutputFile.jsonl"
        } elseif ($scenario -eq 'resume-failure-unrelated') {
            '{"type":"item.completed","item":{"text":"sandbox permission profile mismatch"}}' | Set-Content "$OutputFile.jsonl"
        } else {
            'MXC launcher: backend_error: fixture failure' | Set-Content "$OutputFile.stderr"
        }
        throw 'Resume process failed'
    }
    if ($scenario -eq 'retry' -and $attempt -eq 0) {
        'BLOCKED' | Set-Content $OutputFile
        return
    }
    if (!$PromptText.Contains($issue.body)) { throw 'Original specification lost' }
    if ($scenario -eq 'resume-failure-twice') {
        'MXC sandbox failed: Access is denied.' | Set-Content "$OutputFile.stderr"
        throw 'Fresh process failed'
    }
    if ($scenario -eq 'analysis-failure') {
        if ($attempt -ne 1 -or $Settings.model -ne 'mock' -or $PromptText.Contains('Implementation brief')) { throw 'Incorrect analysis fallback' }
    } elseif ($scenario -ne 'broken' -and (!$PromptText.Contains('Fix queue') -or
              !$PromptText.Contains('queue.ps1') -or !$PromptText.Contains('Keep order') -or
              !$PromptText.Contains('FIFO tests pass'))) { throw 'Bad brief' }
    'COMPLETE' | Set-Content $OutputFile
    '{"type":"turn.completed","usage":{"input_tokens":1600,"output_tokens":200}}' | Set-Content "$OutputFile.jsonl"
}

$n=1
$selectedProvider='Codex'
$AllowCloudFallback=$false
foreach ($scenario in 'small','large','missing','broken','question','retry','analysis-failure','analysis-no-fallback','analysis-zero-retries','analysis-pause','resume-success','resume-failure','resume-failure-twice','resume-failure-unrelated','resume-blocked') {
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
    if ($scenario -like 'resume-*') {
        $cfg.codex.session.mode='Resume'
        if ($scenario -eq 'resume-failure-twice') { $cfg.codex.fallback.model='mock' }
        else { $cfg.codex.maxFallbackAttempts=0 }
    }
    $expectedError=if ($scenario -eq 'analysis-pause') { 'Usage pause' }
        elseif ($scenario -in 'analysis-no-fallback','analysis-zero-retries') { 'Primary analysis failed' }
    $runDir=(New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ("session-"+[guid]::NewGuid()))).FullName
    $LogFile=Join-Path $runDir 'run.log'
    $cloudFallbackMarker=Join-Path $runDir 'marker'
    try {
        try {
            if ($scenario -like 'resume-*') { Invoke-CompatibleFixture }
            else { . "$PSScriptRoot/../implementation.ps1" }
        } catch {
            if ($scenario -eq 'resume-failure-unrelated' -and $_.Exception.Message -eq 'Resume process failed') {
                $records=@(Get-Content "$runDir/sessions.jsonl" | ConvertFrom-Json)
                if ($records.Count -ne 1 -or $records[0].strategy -ne 'Resume') { throw 'Unexpected sandbox fallback' }
                continue
            }
            if ($scenario -eq 'resume-failure-twice' -and $_.Exception.Message -eq 'Fresh process failed') {
                $records=@(Get-Content "$runDir/sessions.jsonl" | ConvertFrom-Json)
                if ($records.Count -ne 2 -or $records[1].reason -ne 'resume-sandbox-failure' -or
                    $records[1].outcome -ne 'FAILED') { throw 'Sandbox fallback repeated or lost telemetry' }
                continue
            }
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
        } elseif ($scenario -in 'resume-failure','resume-blocked') {
            $expectedOutcome=if ($scenario -eq 'resume-blocked') { 'BLOCKED' } else { 'FAILED' }
            if ($records.Count -ne 2 -or $records[0].strategy -ne 'Resume' -or $records[0].usedBrief -or
                $records[0].outcome -ne $expectedOutcome -or $records[1].strategy -ne 'Fresh' -or
                $records[1].reason -ne 'resume-sandbox-failure' -or $records[1].attempt -ne 0) {
                throw 'Incorrect one-time sandbox fallback'
            }
        } elseif ($records.Count -ne 1) { throw 'Unexpected attempt count' }
        $logged=$records[-1]
        if ($scenario -eq 'resume-success' -and ($logged.strategy -ne 'Resume' -or
            $logged.implementation.input_tokens -ne 700)) { throw 'Compatible Resume was not used' }
        if ($scenario -eq 'retry' -and !$records[0].usedBrief) { throw 'Brief omitted on initial fresh run' }
        $expectedBrief=$scenario -in 'small','large','missing','retry','resume-failure','resume-blocked'
        if ($logged.usedBrief -ne $expectedBrief) { throw "Incorrect brief telemetry for $scenario" }
        if ($scenario -eq 'analysis-failure' -and ($logged.attempt -ne 1 -or $logged.strategy -ne 'Fresh' -or
            $logged.reason -ne 'retry' -or (Get-Content $LogFile -Raw) -notmatch 'Retry after issue analysis failure')) {
            throw 'Analysis failure did not use configured fallback'
        }
        if ($logged.outcome -ne 'COMPLETE' -or $logged.implementation.output_tokens -ne 200) { throw 'Missing result' }
        # Compare the actual prompt sizes against both thresholds independently of the permission veto.
        if ($scenario -eq 'large') {
            if ($logged.contextEstimate -ne 30300) { throw 'Large issue estimate' }
            Assert-Decision $logged.contextEstimate $logged.freshPromptEstimate Fresh thresholds-met
        }
        if ($scenario -eq 'small') {
            if ($logged.contextEstimate -ne 1400) { throw 'Small issue estimate' }
            Assert-Decision $logged.contextEstimate $logged.freshPromptEstimate Resume low-savings
        }
        if ($scenario -eq 'broken' -and $logged.reason -ne 'missing-thread') { throw 'Unsafe thread fallback' }
        if ($scenario -in 'small','large','missing' -and
            ($logged.strategy -ne 'Fresh' -or $logged.reason -ne 'incompatible-session-permissions')) {
            throw 'Read-only analysis must start fresh'
        }
    } finally {
        Remove-Item -LiteralPath $runDir -Recurse -Force
    }
}
'PASS: session thresholds, policy, analysis, handoff, fallback, usage and outcomes'

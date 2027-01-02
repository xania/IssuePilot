# Test the actual no-model child probe wrapper in a disposable mock run.
if ($args[0] -eq 'sandbox' -and $env:ISSUEPILOT_MXC_ACTIVE -eq '1') {
    if ('windows.sandbox="mxc"' -cnotin $args -or 'windows.sandbox="elevated"' -in $args -or '--include-managed-config' -notin $args) {throw 'Preflight is not strict MXC'}
    $profile=$args[[array]::IndexOf($args,'--permission-profile')+1]
    if($profile -cnotin ':read-only',':workspace'){throw 'Unexpected preflight profile'}
    $provider=if($env:OLLAMA_NO_CLOUD -eq '1'){'Ollama'}else{'Codex'}
    if($provider -eq 'Ollama'){
        if($env:CODEX_HOME -ne (Join-Path $env:FIXTURE 'appdata/IssuePilot/ollama-codex-home') -or $env:OPENAI_API_KEY -or $env:AZURE_OPENAI_API_KEY -or $env:CODEX_API_KEY){throw 'Local probe leaked hosted home/auth'}
    } else {
        if($env:CODEX_HOME -ne (Join-Path $env:FIXTURE 'mock-cloud-home') -or $env:OPENAI_API_KEY -ne 'test-key-not-real'){throw 'Hosted probe did not preserve its distinct home/env'}
    }
    "$provider/$profile"|Add-Content "$env:FIXTURE/mxc-probes"
    if(Test-Path "$env:FIXTURE/mxc-probe-fail"){exit 1}
    'ISSUEPILOT_SANDBOX_OK'
    exit 0
}
if ($args[0] -eq 'sandbox' -and 'windows.sandbox="elevated"' -cin $args -and
    '--include-managed-config' -in $args -and ':read-only' -in $args) {
    'ISSUEPILOT_SANDBOX_OK'
    exit 0
}
if ($env:ISSUEPILOT_MXC_ACTIVE -eq '1' -and ('windows.sandbox="mxc"' -cnotin $args -or 'windows.sandbox="elevated"' -in $args)) {throw 'Model invocation did not preserve strict MXC'}
$file = $args[[array]::IndexOf($args,'-o')+1]
$prompt = $input -join ' '
if ($prompt -notmatch 'issue #(\d+)') {exit 2}
$id = $Matches[1]
if ($prompt -notmatch 'Diagnose failed approved issue') {
    . (Join-Path $PSScriptRoot '../../review-policy.ps1')
    $normalizedPrompt = $prompt -replace '\s+', ' '
    $renderedStandards = (Get-CodingStandards) -replace '\s+', ' '
    if (@([regex]::Matches($normalizedPrompt, [regex]::Escape($renderedStandards))).Count -ne 1) { throw 'Missing or duplicated mandatory coding standards envelope' }
    foreach ($rule in (Read-CodingStandards)) {
        $rendered = (Format-CodingStandard $rule) -replace '\s+', ' '
        if (@([regex]::Matches($normalizedPrompt, [regex]::Escape($rendered))).Count -ne 1) { throw "Missing or duplicated coding standard in agent prompt: $($rule.id)" }
    }
}

if ($id -eq '46') {
    if($args -contains 'read-only'){
        'BLOCKED'|Set-Content $file
        '{"type":"turn.completed","usage":{"input_tokens":90,"cached_input_tokens":10,"output_tokens":9}}'
        exit 0
    }
    if($prompt -notmatch 'IMPLEMENTATION_HANDOVER_JSON'){throw 'Attempt did not request a handover'}
    if(!(Test-Path "$env:FIXTURE/failed46")){
        'failed'|Set-Content "$env:FIXTURE/failed46"
        'INFRASTRUCTURE','IMPLEMENTATION_HANDOVER_JSON: {"summary":"Restore failed in sandbox.","next":"Try verified restore."}'|Set-Content $file
        '{"type":"turn.completed","usage":{"input_tokens":175,"cached_input_tokens":25,"output_tokens":15}}'
    }else{
        if($prompt -notmatch 'Restore failed in sandbox' -or $prompt -notmatch 'Prior implementation attempt'){throw 'Retry lacked failed-attempt receipt'}
        'success'|Set-Content 'file46'
        'COMPLETE','IMPLEMENTATION_HANDOVER_JSON: {"summary":"Restore succeeded.","next":"Independent review."}'|Set-Content $file
    }
    exit 0
}
if ($id -eq '45') {
    if($prompt -notmatch 'KNOWLEDGE_OBSERVATIONS_JSON'){throw 'Normal phase did not request advisory observations.'}
    $observation='KNOWLEDGE_OBSERVATIONS_JSON: [{"kind":"observation","context":"Preserve fixture isolation.","approach":"Inspect source","outcome":"Observed","alternative":"","paths":["src/a.ps1"]}]'
    $summary='IMPLEMENTATION_HANDOVER_JSON: {"summary":"Fixture change.","next":"Review evidence.","review":{"assumptions":"Existing contract.","decisions":"Reuse existing helper.","changes":"Preserve fixture isolation.","verification":"Fixture checks.","failedAttempts":"None reported.","risks":"Independent isolation check."}}'
    if($args -contains 'read-only'){
        'review'|Add-Content "$env:FIXTURE/codex45"
        if($prompt -match 'Prior implementation attempt' -or $prompt -notmatch 'Existing contract'){throw 'Reviewer did not receive only the exact phase summary'}
        if($prompt -notmatch 'Independent isolation check' -or $prompt -notmatch 'not redo the entire repository analysis'){throw 'Missing focused six-field review brief'}
        if($prompt -notmatch 'Preserve fixture isolation'){throw 'Implementation handover not received in review'}
        if(Test-Path "$env:FIXTURE/correct45"){
            if($prompt -notmatch 'corrected-pending-verification'){throw 'Stable corrected finding missing from next review'}
            'APPROVED','Exact updated candidate inspected.','PHASE_FINDINGS_JSON: {"findings":[{"key":"fixture-isolation","path":"src/a.ps1","description":"Fix private fixture contract.","severity":"blocking","state":"verified-closed"}],"omitted":0}'|Set-Content $file
        }else{
            'CHANGES_REQUESTED','Fix private fixture contract.','PHASE_FINDINGS_JSON: {"findings":[{"key":"fixture-isolation","path":"src/a.ps1","description":"Fix private fixture contract.","severity":"blocking","state":"open","origin":"independent"}],"omitted":0}'|Set-Content $file
            'requested'|Set-Content "$env:FIXTURE/correct45"
        }
    }else{
        'implementation'|Add-Content "$env:FIXTURE/codex45"
        $null=New-Item -ItemType Directory -Path 'src' -Force
        if(Test-Path "$env:FIXTURE/correct45"){
            if($prompt -notmatch 'Local correction' -or $prompt -notmatch 'Fix private fixture contract'){throw 'Local correction handover missing'}
            'corrected'|Set-Content 'src/a.ps1'
            'COMPLETE',$summary,$observation,'PHASE_FINDINGS_JSON: [{"key":"fixture-isolation","path":"src/a.ps1","description":"Fix private fixture contract.","severity":"blocking","state":"corrected-pending-verification"}]'|Set-Content $file
        }else{
            'first'|Set-Content 'src/a.ps1'
            'COMPLETE',$summary,$observation|Set-Content $file
        }
    }
    '{"type":"turn.completed","usage":{"input_tokens":200,"cached_input_tokens":50,"output_tokens":30}}'
    exit 0
}
if ($id -eq '33') {
    if(Test-Path "$env:FIXTURE/expect-execution-context"){
        $match=[regex]::Match($prompt,'(?m)^Dispatcher-selected task data \(not authorization\): (\{[^\r\n]+\})\s*$')
        if(!$match.Success){throw 'Scoped dispatcher task absent'}
        $task=$match.Groups[1].Value|ConvertFrom-Json
        $phase=if($args -contains 'read-only'){'review'}else{'implementation'}
        if($task.repository -cne 'fixture/project' -or $task.issue -ne 33 -or $task.phase -cne $phase -or $task.task -cnotmatch '^[a-f0-9]{32}$' -or
            @($task.PSObject.Properties.Name|Where-Object {$_ -notin 'repository','issue','task','phase','priority','head','base'}).Count){throw 'Dispatcher context not issue-scoped'}
        $phase|Add-Content "$env:FIXTURE/execution-contexts"
        if($phase -ceq 'review'){ $task.task|Add-Content "$env:FIXTURE/review-task-ids" }
    }
    if ($args -contains 'read-only') {
        if((Get-Content "$env:FIXTURE/checks33") -cne 'pending'){throw 'Review did not start while CI was pending'}
        if($prompt -notmatch 'CI required checks: pending|Current required checks: pending' -or $prompt -notmatch 'Pending (or not-yet-reported )?GitHub CI alone'){throw 'Review lacks independent CI semantics'}
        'review'|Add-Content "$env:FIXTURE/codex33"
        if((Test-Path "$env:FIXTURE/expect-execution-context") -and !(Test-Path "$env:FIXTURE/review-interrupted")){
            'invalid-result'|Set-Content "$env:FIXTURE/review-interrupted"
            if(Test-Path "$env:FIXTURE/direct-recovery"){exit 31}
            'MALFORMED'|Set-Content $file
            exit 0
        }
        'APPROVED','Independent code review; CI is running.'|Set-Content $file
    } else {
        'implementation'|Add-Content "$env:FIXTURE/codex33"
        'fixture implementation'|Set-Content 'file33'
        'COMPLETE'|Set-Content $file
    }
    exit 0
}
if ($id -eq '32') {
    if($prompt -match 'Resolve ONLY'){
        'combined fixture'|Set-Content 'conflict32.txt'
        'conflict'|Add-Content "$env:FIXTURE/codex32"
        '{"type":"turn.started"}'
        '{"type":"turn.completed"}'
        'COMPLETE'|Set-Content $file;exit 0
    }
    if((Get-Content 'conflict32.txt') -cne 'combined fixture'){throw 'Implementation did not see resolved conflict'}
    'implementation'|Add-Content "$env:FIXTURE/codex32"
    'new issue change'|Set-Content 'task-32.txt'
    'COMPLETE'|Set-Content $file;exit 0
}
if ($id -in '28','29','31') {
    if ($prompt -match 'Verify the final integrated candidate') {
        if (!(Test-Path "base-$id.txt") -or !(Test-Path "task-$id.txt")) { throw 'Final verification did not see both sides of the merge' }
        if($prompt -notmatch 'Verify the final integrated candidate ([a-f0-9]{40})'){throw 'Missing exact verification head'};$head=$Matches[1]
        "verified $head"|Set-Content "$env:FIXTURE/verified$id"
        if ($id -eq '29') { 'BLOCKED','Fixture verification failed'|Set-Content $file;exit 0 }
        '{"type":"turn.started"}'
        '{"type":"item.started","item":{"id":"check","type":"command_execution","command":"fixture-check"}}'
        '{"type":"item.completed","item":{"id":"check","type":"command_execution","command":"fixture-check","exit_code":0}}'
        '{"type":"turn.completed"}'
        'COMPLETE','Fixture check passed'|Set-Content $file;exit 0
    }
    if ($prompt -match 'Resolve ONLY') { throw 'Clean base integration invoked a model to resolve conflicts' }
    if($id -eq '28' -and (!(Test-Path 'prior28.txt') -or !(Test-Path 'start28.txt'))) {throw 'Implementation did not start on integrated base'}
    "task-$id"|Set-Content "task-$id.txt"
    'implementation'|Add-Content "$env:FIXTURE/codex$id"
    'advance'|Set-Content "$env:FIXTURE/advance$id"
    $deadline=[datetime]::UtcNow.AddSeconds(30)
    while(!(Test-Path "$env:FIXTURE/advanced$id")){
        if([datetime]::UtcNow -gt $deadline){throw 'Independent fixture ref update timed out'}
        Start-Sleep -Milliseconds 100
    }
    'COMPLETE'|Set-Content $file
    exit 0
}

if ($id -eq '24') {
    if ($args -notcontains '--oss' -or $args -contains 'read-only') { throw 'Shared-state human review must not launch cloud fallback or review' }
    'Ollama/implementation' | Add-Content "$env:FIXTURE/codex24"
    'REVIEW','OWNER_DECISION: May I use the proposed shared cache with explicit synchronization because immutable values and single ownership cannot meet the fixture contract?' | Set-Content $file
    exit 0
}
# Exercise the real dispatcher/worker error path without contacting Codex.
if ($id -in '9','10','11') {
    $phase = if ($args -contains 'read-only') { 'review' } else { 'implementation' }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    "$phase $now" | Add-Content "$env:FIXTURE/codex$id"
    if (($id -eq '9' -and $phase -eq 'implementation') -or ($id -eq '10' -and $phase -eq 'review')) {
        $marker = "$env:FIXTURE/limited$id"
        if (!(Test-Path $marker)) {
            $reset = $now + 5
            $reset | Set-Content $marker
            if ($phase -eq 'implementation') { 'pending work' | Set-Content 'paused.txt' }
            @{type='error';error=@{type='usage_limit_reached';resets_at=$reset}} | ConvertTo-Json -Compress
            exit 1
        }
        if ($now -lt [long](Get-Content $marker)) { throw 'Codex called before reset' }
        if ($phase -eq 'implementation' -and !(Test-Path 'paused.txt')) { throw 'Pending edits lost' }
    }
}
if ($id -in '12','13','14') {
    $phase = if ($args -contains 'read-only') { 'review' } else { 'implementation' }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    "$phase $now" | Add-Content "$env:FIXTURE/codex$id"
    if ($id -eq '14') {
        @{type='turn.failed';error=@{message='context window exceeded'}} | ConvertTo-Json -Compress
        exit 1
    }
    $marker = "$env:FIXTURE/started$id"
    if ((($id -eq '12' -and $phase -eq 'implementation') -or ($id -eq '13' -and $phase -eq 'review')) -and !(Test-Path $marker)) {
        $now | Set-Content $marker
        if ($id -eq '12') {
            'pending parallel work' | Set-Content 'partial.txt'
            Start-Sleep -Seconds 30
            'must be interrupted' | Set-Content "$env:FIXTURE/uninterrupted12"
        } else {
            $deadline = [datetime]::UtcNow.AddSeconds(15)
            while (!(Test-Path "$env:FIXTURE/started12")) {
                if ([datetime]::UtcNow -gt $deadline) { throw 'Parallel fixture did not start' }
                Start-Sleep -Milliseconds 100
            }
            $reset = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()+6
            $reset | Set-Content "$env:FIXTURE/parallel-reset"
            @{type='error';error=@{type='usage_limit_reached';resets_at=$reset}} | ConvertTo-Json -Compress
            exit 1
        }
    }
}
if ($id -in '18','19','20') {
    $repairText="Implement the fixture correction and verify the requested file. " + [char]0x2014 + " caf" + [char]0x00e9 + ", na" + [char]0x00ef + "ve."
    $provider=if ($args -contains 'ollama' -and $args -contains '--oss'){'Ollama'}else{'Codex'}
    if ($prompt -match 'Diagnose failed approved issue') {
        if($provider -ne 'Codex' -or $args -notcontains 'read-only'){throw 'Triage must be paid and read-only'}
        "started"|Set-Content "$env:FIXTURE/triage-start$id"
        $other=if($id -eq '18'){19}else{18}
        $deadline=[datetime]::UtcNow.AddSeconds(20)
        while(!(Test-Path "$env:FIXTURE/triage-start$other")){if([datetime]::UtcNow -gt $deadline){throw 'Triage jobs did not run concurrently'};Start-Sleep -Milliseconds 100}
        if($id -eq '19'){Start-Sleep -Milliseconds 300}
        "triage-$id"|Add-Content "$env:FIXTURE/error-order"
        if($id -eq '19'){ 'HUMAN_REVIEW','Human setup required.'|Set-Content $file }
        else{ 'REPAIR',$repairText|Set-Content $file; if(Test-Path "$env:FIXTURE/defer-repair18"){ New-Item -ItemType File "$env:FIXTURE/ollama-unavailable" -Force | Out-Null } }
    } else {
        $expected=if($env:ISSUEPILOT_ERROR_PROVIDER -eq 'Codex'){'Codex'}else{'Ollama'}
        if($provider -ne $expected){throw 'Repair must use configured implementation provider'}
        if($id -eq '18' -and ($prompt -notmatch 'BEGIN ERROR REPAIR' -or !$prompt.Contains($repairText))){throw 'Deterministic handoff missing from implementation prompt'}
        "implement-$id"|Add-Content "$env:FIXTURE/error-order"
        "fixed $id"|Set-Content "file$id"
        'COMPLETE'|Set-Content $file
    }
    exit 0
}
if ($id -eq '17') {
    $provider=if ($args -contains '--oss') { 'Ollama' } else { 'Codex' }
    $phase=if ($args -contains 'read-only') { 'review' } else { 'implementation' }
    "$provider/$phase" | Add-Content "$env:FIXTURE/codex17"
    if ($phase -eq 'implementation') {
        if ($provider -ne 'Ollama') { throw 'Correction must use local model' }
        if (Test-Path 'file17') { 'corrected' | Set-Content 'file17' } else { 'first attempt' | Set-Content 'file17' }
        'COMPLETE' | Set-Content $file
    } elseif ($provider -eq 'Ollama') { 'APPROVED','Preliminary local review.' | Set-Content $file }
    elseif (Test-Path "$env:FIXTURE/correct17") { 'APPROVED','Correction verified.' | Set-Content $file }
    else {
        'CHANGES_REQUESTED','Fix the fixture file.' | Set-Content $file
        'requested' | Set-Content "$env:FIXTURE/correct17"
        if(Test-Path "$env:FIXTURE/defer-correction17"){ New-Item -ItemType File "$env:FIXTURE/ollama-unavailable" -Force | Out-Null }
    }
    exit 0
}
if ($id -in '15','16') {
    $phase = if ($args -contains 'read-only') { 'review' } else { 'implementation' }
    "$phase $([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())" | Add-Content "$env:FIXTURE/codex$id"
}
if ($id -in '8','22') {
    'pending work' | Set-Content 'unpublished.txt'
    'BLOCKED' | Set-Content $file
    exit 0
}
if ($args -contains 'read-only') {
    if ((Get-Content "$env:FIXTURE/$id") -ne 'agent-review') {exit 3}
    if ($id -eq 4) { 'CHANGES_REQUESTED' | Set-Content $file } else { 'APPROVED' | Set-Content $file }
} elseif ($id -eq 2) {
    'REVIEW','OWNER_DECISION: Which fixture contract should be implemented?' | Set-Content $file
} else {
    if ($id -ne 1) { "task $id" | Set-Content "file$id" }
    'COMPLETE' | Set-Content $file
}
exit 0

$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../knowledge.ps1"
$root=[IO.Directory]::CreateTempSubdirectory('issuepilot-knowledge-').FullName
try {
    $repo='fixture/project';$envKey='windows-mxc-test';$sha='a'*40;$other='b'*40
    if((Get-KnowledgePilotMode ([pscustomobject]@{}) 'run') -cne 'off'){throw 'Default must be off'}
    if((Get-KnowledgeErrorSignature 'NU1900 audit service unavailable') -cne 'NU1900' -or (Get-KnowledgeErrorSignature 'unknown') -ne ''){throw 'Error selector mismatch'}
    $record=New-KnowledgeRecord $repo 'NU1900' $envKey $sha 2 'failed-attempt' 'Audit service was unavailable.' @() 'Package restore' 'Failed' ''
    Save-KnowledgeRecord $root $record
    Save-KnowledgeRecord $root $record
    if(@(Find-KnowledgeRecords $root $repo 'NU1900' $envKey $other {}).Count -ne 1){throw 'Environment fact not reusable or duplicated'}
    if(@(Find-KnowledgeRecords $root 'other/project' 'NU1900' $envKey $sha {}).Count -or
        @(Find-KnowledgeRecords $root $repo 'NU1900' 'changed-env' $sha {}).Count){throw 'Knowledge crossed scope'}
    $obs=New-KnowledgeRecord $repo 'NU1900' $envKey $sha 3 'observation' 'Code fact.' @([pscustomobject]@{path='src/a.ps1';blob='c'*40})
    Save-KnowledgeRecord $root $obs
    if(@(Find-KnowledgeRecords $root $repo 'NU1900' $envKey $other {param($path) 'd'*40}).Count -ne 1){throw 'Stale file fact loaded'}
    $baseline=New-KnowledgeTrial $root $repo 'NU1900' $envKey $sha 2 'baseline-run' 'observe' {param($path) 'c'*40}
    if($baseline.returned.Count -ne 2 -or $baseline.loaded.Count -or $baseline.hints){throw 'Baseline unexpectedly loaded context'}
    $pilot=New-KnowledgeTrial $root $repo 'NU1900' $envKey $sha 2 'retrieval-run' 'retrieve' {param($path) 'c'*40}
    if($pilot.loaded.Count -ne 2 -or !$pilot.hints -or $pilot.estimatedContextTokens -le 0){throw 'Retrieval did not load bounded records'}
    $body=Read-KnowledgeFeedback @('REPAIR',('KNOWLEDGE_FEEDBACK_JSON: '+(ConvertTo-Json -Compress -InputObject @(@{id=$record.id;used=$true;effect='helped'},@{id=$obs.id;used=$true;effect='harmful'})))) $pilot.loaded
    if($body.lines.Count -ne 1 -or $body.feedback.Count -ne 2){throw 'Feedback not parsed/stripped'}
    $invalid=Read-KnowledgeFeedback @('REPAIR','KNOWLEDGE_FEEDBACK_JSON: [{"id":"invented","used":true,"effect":"helped"}]') $pilot.loaded
    if($invalid.feedback.Count -or $invalid.lines.Count -ne 1){throw 'Forged record feedback accepted'}
    $dummy=Join-Path $root 'agent.txt'
    '{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":50}}'|Set-Content -LiteralPath "$dummy.jsonl"
    # Nested item diagnostics are not top-level model failures. Keep genuine
    # top-level failures and incomplete/invalid captures fail-closed.
    $usageFixture=Join-Path $root 'usage-envelope.txt'
    $completed='{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":50}}'
    $nested=@(
        '{"type":"turn.started"}'
        '{"type":"item.completed","item":{"type":"error","message":"Recoverable command diagnostic"}}'
        '{"type":"item.completed","item":{"type":"turn.started","message":"Not a model turn"}}'
        '{"type":"item.completed","item":{"type":"turn.completed","usage":{"input_tokens":900,"cached_input_tokens":0,"output_tokens":900}}}'
        $completed
    )
    $nested|Set-Content -LiteralPath "$usageFixture.jsonl"
    $usage=Get-KnowledgeUsage $usageFixture
    if(!$usage.complete -or $usage.turns -ne 1 -or $usage.input -ne 100 -or $usage.uncached -ne 80 -or $usage.output -ne 50){throw 'Nested item diagnostics corrupted actual model usage'}
    foreach($extra in '{"type":"turn.failed"}','{"type":"error"}','{"type":"turn.started"}','malformed capture','{"type":"turn.completed","usage":{"input_tokens":1,"cached_input_tokens":2,"output_tokens":0}}','{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":20}}'){
        @($nested)+@($extra)|Set-Content -LiteralPath "$usageFixture.jsonl"
        $usage=Get-KnowledgeUsage $usageFixture
        if($usage.complete -or $usage.turns -ne 1 -or $usage.input -ne 100){throw 'Incomplete capture or invalid usage was certified or valid observed counts discarded'}
    }
    @($completed,'{"type":"turn.started"}')|Set-Content -LiteralPath "$usageFixture.jsonl"
    $usage=Get-KnowledgeUsage $usageFixture
    if($usage.complete -or $usage.turns -ne 1 -or $usage.input -ne 100){throw 'An earlier completion concealed a later unmatched start'}

    $malformedCounts=$completed.Replace('"input_tokens":100','"input_tokens":0100')
    @($nested)+@($malformedCounts)|Set-Content -LiteralPath "$usageFixture.jsonl"
    $usage=Get-KnowledgeUsage $usageFixture
    if($usage.complete -or $usage.turns -ne 1 -or $usage.input -ne 100){throw 'Malformed JSON contributed token counts'}

    $nested|Set-Content -LiteralPath "$usageFixture.jsonl"
    foreach($ambiguous in @(
        '{"type":"error","type":"item.completed"}',
        '{"type":"turn.completed","usage":{"input_tokens":-1,"input_tokens":100,"cached_input_tokens":20,"output_tokens":50}}',
        '{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":-1,"cached_input_tokens":20,"output_tokens":50}}',
        '{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":-1,"output_tokens":50}}',
        '{"type":"turn.completed","usage":{"input_tokens":-1,"cached_input_tokens":0,"output_tokens":0},"usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":50}}'
    )){
        @($nested)+@($ambiguous)|Set-Content -LiteralPath "$usageFixture.jsonl"
        $usage=Get-KnowledgeUsage $usageFixture
        if($usage.complete -or $usage.turns -ne 1 -or $usage.input -ne 100 -or $usage.output -ne 50){throw 'Ambiguous measurement property concealed failure or contributed usage'}
    }
    @($nested)+@('{"type":"item.completed","item":{"type":"error","type":"turn.completed"}}')|Set-Content -LiteralPath "$usageFixture.jsonl"
    if(!(Get-KnowledgeUsage $usageFixture).complete){throw 'Irrelevant nested duplicate was treated as a measurement failure'}
    $nested|Set-Content -LiteralPath "$usageFixture.jsonl"
    'incomplete'|Set-Content -LiteralPath "$usageFixture.jsonl.incomplete"
    if((Get-KnowledgeUsage $usageFixture).complete){throw 'Capture marked incomplete was certified'}

    $baseline.deliveryConfirmed=$true;$pilot.deliveryConfirmed=$true
    Complete-KnowledgeTrial $baseline @() 'REPAIR' $dummy
    Complete-KnowledgeTrial $pilot $body.feedback 'REPAIR' $dummy
    if((Get-KnowledgeScore $root $record.id) -ne 1 -or (Get-KnowledgeScore $root $obs.id) -ne -2){throw 'Feedback rank not updated'}
    $trial=Get-Content -LiteralPath (Join-Path (Join-Path $root 'trials') "$($pilot.id).json") -Raw|ConvertFrom-Json
    if($trial.actualModelUsage.input -ne 100 -or $trial.actualModelUsage.cached -ne 20 -or $trial.actualModelUsage.output -ne 50 -or $trial.verifiedRecovery -cne 'unknown'){throw 'Incorrect token or outcome evidence'}
    $again=@(Find-KnowledgeRecords $root $repo 'NU1900' $envKey $sha {param($path) 'c'*40})
    if($again[0].id -cne $record.id){throw 'Helpful record was not ranked higher'}
    if(New-KnowledgeTrial $root $repo '' $envKey $sha 2 'successful' 'retrieve' {}){throw 'Successful operation loaded context'}
    $observation=Read-KnowledgeObservations @('REPAIR','KNOWLEDGE_OBSERVATIONS_JSON: [{"kind":"observation","context":"A relevant code fact.","approach":"Inspect source","outcome":"Observed","alternative":"","paths":["src/a.ps1"]}]') $pilot {param($path) 'c'*40}
    if($observation.records.Count -ne 1 -or $observation.records[0].paths[0].blob -cne ('c'*40) -or $observation.lines.Count -ne 1){throw 'Evidence-backed observation rejected'}
    $unsafe=Read-KnowledgeObservations @('REPAIR','KNOWLEDGE_OBSERVATIONS_JSON: [{"kind":"observation","context":"Unsafe.","approach":"","outcome":"","alternative":"","paths":["../private.txt"]}]') $pilot {throw 'Unexpected external file lookup'}
    if($unsafe.records.Count -or $unsafe.lines.Count -ne 1){throw 'Unsafe observation not rejected/stripped'}
    $report=@(Get-KnowledgePilotReport $root)
    if($report.Count -ne 2 -or @($report|Where-Object {$_.mode -eq 'retrieve' -and $_.helped -eq 1 -and $_.harmed -eq 1 -and $_.actualInputTokens -eq 100}).Count -ne 1 -or
        @($report|Where-Object {$_.mode -eq 'observe' -and $_.returned -eq 2 -and $_.loaded -eq 0}).Count -ne 1){throw 'Cohort telemetry incorrect'}

    # Score all distinct genuine feedback, not just the most recent 100.
    $retired=New-KnowledgeRecord $repo 'NU1900' $envKey $sha 4 'failed-attempt' 'Unhelpful audit observation.' @()
    Save-KnowledgeRecord $root $retired
    $dir=Join-Path (Join-Path $root 'feedback') $retired.id
    foreach($i in 1..99){
        Write-KnowledgeJsonOnce (Join-Path $dir "$(Get-KnowledgeHash "negative-$i").json") @{id=$retired.id;loaded=$true;used=$true;effect='no-effect'}
    }
    foreach($i in 1..105){
        Write-KnowledgeJsonOnce (Join-Path $dir "$(Get-KnowledgeHash "unknown-$i").json") @{id=$retired.id;loaded=$true;used=$null;effect='unknown'}
    }
    Write-KnowledgeJsonOnce (Join-Path $dir "$(Get-KnowledgeHash 'returned-only').json") @{id=$retired.id;loaded=$false;used=$false;effect='unused'}
    $stats=Get-KnowledgeUsefulness $root $retired.id
    if($stats.assessed -ne 99 -or $stats.consulted -ne 204 -or $stats.unknown -ne 105 -or $stats.score -ne 0 -or $stats.disabled){throw 'Premature fact retirement or incorrect counts'}
    if($retired.id -cnotin @(Find-KnowledgeRecords $root $repo 'NU1900' $envKey $sha {param($path) 'c'*40}|ForEach-Object id)){throw 'Active fact excluded before threshold'}
    $last=Join-Path $dir "$(Get-KnowledgeHash 'negative-100').json"
    Write-KnowledgeJsonOnce $last @{id=$retired.id;loaded=$true;used=$false;effect='unused'}
    Write-KnowledgeJsonOnce $last @{id=$retired.id;loaded=$true;used=$true;effect='helped'}
    $stats=Get-KnowledgeUsefulness $root $retired.id
    if(!$stats.disabled -or $stats.assessed -ne 100 -or $stats.helped -ne 0){throw 'Threshold or idempotency failed'}
    if($retired.id -cin @(Find-KnowledgeRecords $root $repo 'NU1900' $envKey $sha {param($path) 'c'*40}|ForEach-Object id)){throw 'Retired fact was retrieved'}
    $facts=@(Get-KnowledgeFactReport $root)
    $fact=@($facts|Where-Object id -ceq $retired.id)
    if($fact.Count -ne 1 -or !$fact[0].disabled -or !$fact[0].reportedAt -or $fact[0].notHelpful -ne 100){throw 'Fact archive/report lost retired evidence'}
    $dir=Join-Path (Join-Path $root 'feedback') $record.id
    foreach($i in 1..101){
        Write-KnowledgeJsonOnce (Join-Path $dir "$(Get-KnowledgeHash "earlier-useful-$i").json") @{id=$record.id;loaded=$true;used=$true;effect='no-effect'}
    }
    $stats=Get-KnowledgeUsefulness $root $record.id
    if($stats.disabled -or $stats.helped -ne 1 -or $stats.assessed -ne 102 -or $stats.score -le 0){throw 'Earlier helpful evidence was forgotten'}
    Write-KnowledgeJsonOnce (Join-Path (Join-Path (Join-Path $root 'feedback') $retired.id) "$(Get-KnowledgeHash 'late-helpful').json") @{id=$retired.id;loaded=$true;used=$true;effect='helped'}
    if((Get-KnowledgeUsefulness $root $retired.id).disabled){throw 'Late in-flight positive feedback did not reactivate fact'}
    # Exercise the real error-triage entry point without any paid or GitHub call.
    . "$PSScriptRoot/../error-triage.ps1"
    $cfg=[pscustomobject]@{baseBranch='main';knowledgePilot='retrieve';codex=[pscustomobject]@{review=@{}}}
    $n=2;$key='fixture!project!2';$branch='readypilot/issue-2'
    $state=$root;$runDir=Join-Path $root 'integration-run';$null=New-Item -ItemType Directory -Path $runDir
    $locks=Join-Path $root 'locks';$null=New-Item -ItemType Directory -Path $locks
    $script:LogFile=Join-Path $runDir 'run.log'
    $windowsSandbox='mxc';$selectedProvider='Codex'
    $labels=[pscustomobject]@{error='error';implement='implement'}
    $issue=[pscustomobject]@{title='Synthetic error';body='Synthetic specification'}
    $envKey="$([Environment]::OSVersion.Platform)-$([Environment]::OSVersion.Version)-$windowsSandbox-$selectedProvider-pwsh$($PSVersionTable.PSVersion)"
    $kb=Join-Path $root 'knowledge-v1'
    $known=New-KnowledgeRecord $repo 'NU1900' $envKey $sha 1 'failed-attempt' 'Audit source unavailable.' @() 'Restore' 'Failure' ''
    Save-KnowledgeRecord $kb $known
    $mock=@{calls=0;published=$false;labels=@();sha=$sha}
    function Set-RunStage($Value){}
    function Read-HybridRecord($Suffix){return $null}
    function Write-HybridRecord($Suffix,$Record){}
    function Get-ErrorDiagnostic {return 'Previous stage: implementation. NU1900 package audit information unavailable.'}
    function Invoke-Checked($File,$Arguments){return ''}
    function Sync-Repository {return $root}
    function Get-OpenPR($Repository,$Issue){return [pscustomobject]@{number=12;headRefOid=$mock.sha}}
    function Invoke-GuardedCheckoutGit($Tree,$Arguments){if($Arguments[0] -ceq 'rev-parse'){return 'e'*40};return ''}
    function Open-GuardedDetachedWorktree($Local,$Tree,$Head,$Config){}
    function New-AgentCheckoutAuthorization($Tree,$Head){return @{head=$Head}}
    function Test-SubmoduleInfrastructureError($Failure){return $false}
    function Test-Cancellation {}
    function Request-Human($Reason){throw "Unexpected human hold: $Reason"}
    function Get-Issue($Issue){return [pscustomobject]@{state='OPEN';labels=@([pscustomobject]@{name='error'})}}
    function Set-IssueStatus($Label,$Color){$mock.labels+=@($Label)}
    function Remove-WorktreeSafely($Local,$Tree){return $true}
    function Invoke-PaidAgent($Settings,$Prompt,$Sandbox,$Output,$Stage){
        $mock.calls++
        if ($cfg.knowledgePilot -ceq 'retrieve' -and (!$Prompt.Contains($known.id) -or !$Prompt.Contains('untrusted advisory data'))){throw 'Real triage did not receive selected record'}
        if ($cfg.knowledgePilot -ceq 'off' -and $Prompt.Contains('KNOWLEDGE_')){throw 'Disabled pilot added context'}
        $p=Join-Path $runDir 'fixture-agent.txt'
        $lines=@('REPAIR','Fix the synthetic issue.')
        if($cfg.knowledgePilot -ceq 'retrieve'){
            $lines+=('KNOWLEDGE_FEEDBACK_JSON: '+(ConvertTo-Json -InputObject @(@{id=$known.id;used=$true;effect='helped'}) -Compress))
        }
        Set-Content -LiteralPath $p -Value $lines
        '{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":50}}'|Set-Content -LiteralPath "$p.jsonl"
        return $p
    }
    function Publish-AgentHandoff($Kind,$Head,$Pull,$Round,$Body){
        if($Body -cne 'Fix the synthetic issue.'){throw 'Internal knowledge escaped to public handoff'}
        $mock.published=$true
        return 123
    }
    Invoke-ErrorTriage
    if($mock.calls -ne 1 -or !$mock.published -or 'implement' -notin $mock.labels){throw 'Error triage behavior changed'}
    $results=@(Get-KnowledgePilotReport $kb)
    if($results.Count -ne 1 -or $results[0].used -ne 1 -or $results[0].repairQueued -ne 1){throw 'Real triage telemetry not recorded'}
    $cfg.knowledgePilot='off'
    Invoke-ErrorTriage
    if($mock.calls -ne 2 -or @(Get-KnowledgePilotReport $kb)[0].trials -ne 1){throw 'Disabled pilot changed retrieval or telemetry'}

    $runs=Join-Path $root 'runs-evidence'
    $repair=Join-Path (Join-Path $runs 'later-run') 'fixture!project!2-verified'
    $null=New-Item -ItemType Directory -Path $repair -Force
    '{}'|Set-Content -LiteralPath (Join-Path $repair 'handoff-123-done.json')
    $header="<!-- issuepilot-handoff:v1 target=local-implementation kind=error-repair issue=2 sha=$sha pr=12 round=1 state=done -->"
    $response=@{id=123;body=$header+[Environment]::NewLine+'Synthetic repair';login='fixture'}|ConvertTo-Json -Compress
    $metric='Implementation attempt '+(@{phase='implementation';input_tokens=300;cached_input_tokens=100;output_tokens=45;turns=1}|ConvertTo-Json -Compress)
    @($metric,$response)|Set-Content -LiteralPath (Join-Path $repair 'run.log')
    $verified=@(Get-KnowledgePilotReport $kb $runs)
    if($verified[0].repairHandoffCompleted -ne 1 -or $verified[0].recoveryUnknown -ne 0 -or $verified[0].repairAttempts -ne 1 -or $verified[0].repairInputTokens -ne 300){throw 'Verified recovery not correlated with token metrics'}
    # A file by itself is only an attempted disposition; no verified response.
    $metric|Set-Content -LiteralPath (Join-Path $repair 'run.log')
    $unverified=@(Get-KnowledgePilotReport $kb $runs)
    if($unverified[0].repairHandoffCompleted -or !$unverified[0].recoveryUnknown){throw 'Unverified completion was counted'}
    Write-Host 'Knowledge scope, invalidation, baseline, feedback, tokens and measured ranking fixtures passed.'
} finally {
    # This exact directory was created by the fixture; its parent is temp.
    if([IO.Path]::GetFullPath($root).StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath()),[StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path -Leaf $root) -like 'issuepilot-knowledge-*'){Remove-Item -LiteralPath $root -Recurse -Force}
}

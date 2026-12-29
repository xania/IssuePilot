$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../review-policy.ps1')
$codingStandards=Get-CodingStandards
# This is a workflow behavior test, separate from generic schema validation.
$stateRule=@((Read-CodingStandards) | Where-Object { $_.id -ceq 'no-shared-mutable-state' })
if ($stateRule.Count -ne 1 -or $stateRule[0].level -cne 'hard') { throw 'Shared-state human escalation must remain a hard rule' }
foreach ($rule in (Read-CodingStandards)) {
    if ($rule.level -cne 'hard') { throw "Coding rule $($rule.id) is not mandatory" }
}
foreach ($status in 'REVIEW','NEEDS_CLOUD','COMPLETE','CHANGES_REQUESTED','HUMAN_REVIEW') {
    if ($codingStandards -cnotmatch "\b$status\b") { throw "Mandatory rule envelope must specify $status routing" }
}
. (Join-Path $PSScriptRoot '../cloud-fallback.ps1')
. (Join-Path $PSScriptRoot '../native.ps1')
. (Join-Path $PSScriptRoot '../hybrid-review.ps1')
$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
$root=(New-Item -ItemType Directory -Path (Join-Path $temp ('issuepilot-hybrid-test-'+[guid]::NewGuid().ToString('N')))).FullName
$locks=$root
$local=$root
$repo='fixture/project'
$checkLink='https://github.com/fixture/project/actions/runs/46/job/100'
$staleHead='abcdef0123456789abcdef0123456789abcdef01'
$n=36
$branch='readypilot/issue-36'
$pr=[pscustomobject]@{number=44;url='https://example.invalid/pr/44';headRefOid='0123456789abcdef0123456789abcdef01234567';baseRefName='main'}
$cfg=@{codex=@{implementation=@{};fallback=@{model=$null};review=@{};maxFallbackAttempts=1}}
$labels=@{human='human-review';implement='implement';approved='agent-approved'}
$cancel=Join-Path $root 'cancel'
$issue=@{title='Fixture';body='Do the task and verify with tests.'}
$Mode='Pipeline'
$AllowHybridReview=$true
$AllowAutoMerge=$true
$AllowCloudFallback=$true
function Test-Cancellation {}
function Test-UsagePauseError($ErrorRecord) { return [bool]$ErrorRecord.Exception.Data['test-quota'] }
function Get-BlockingUsagePause { return $null }
function Save-IssueChanges($Message) { $script:saved=$true }
function Get-OpenPR($Repo,$Number) { return $pr }
function Request-Human($Message) { $script:disposition='human-review'; $script:reason=$Message }
function Set-IssueStatus($Label,$Color) { $script:disposition=$Label }
function Set-ClosedPRStatus($Pull) { throw 'Unexpected closed PR' }
function Start-Sleep {}
function gh {
    $global:LASTEXITCODE=0
    $state=switch ($script:checks) {
        'failed' { 'FAILURE' }
        'pending' { 'IN_PROGRESS' }
        default { 'SUCCESS' }
    }
    if ($args[0] -eq 'api') {
        if ($args[1] -cne "repos/$repo/commits/$($pr.headRefOid)/check-runs?per_page=100") { throw 'CI query used the wrong commit' }
        if ($script:moveHead) { $script:head=$staleHead }
        if ($script:checks -eq 'missing') { return }
        $runHead=if ($script:checks -eq 'stale') { $staleHead } else { $pr.headRefOid }
        $conclusion=if ($state -ne 'IN_PROGRESS') { $state.ToLowerInvariant() }
        @{head_sha=$runHead;details_url=$checkLink;status='in_progress';conclusion=$conclusion;output=('large test logs' * 5000)} | ConvertTo-Json -Compress
        return
    }
    if ($args[0] -ne 'pr' -or $args[1] -ne 'checks') {throw 'Unexpected gh call'}
    if($script:checks -eq 'missing'){return '[]'}
    $bucket=switch ($script:checks) {
        'failed' { $global:LASTEXITCODE=1; 'fail' }
        'pending' { $global:LASTEXITCODE=8; 'pending' }
        default { 'pass' }
    }
    ConvertTo-Json -InputObject @(@{bucket=$bucket;state=$state;link=$checkLink}) -Compress
}
function Invoke-Checked($File,$Arguments) {
    if ($File -eq 'git' -and '--name-status' -in $Arguments) { return 'M src/File.cs' }
    if ($File -ne 'gh') { throw 'Unexpected mock command' }
    switch ($Arguments[1]) {
        'view' { return @{number=44;url=$pr.url;headRefOid=$script:head;baseRefOid='base';baseRefName='main';headRefName=$branch;state=$script:prState;isDraft=$script:draft;isCrossRepository=$false;mergeable='MERGEABLE';mergeStateStatus='CLEAN';reviewDecision='APPROVED'}|ConvertTo-Json -Compress }
        'comment' { $script:comment=Get-Content -LiteralPath $Arguments[-1] -Raw; return }
        'ready' { $script:draft=$false;return }
        'merge' {
            if ('--admin' -in $Arguments -or '--match-head-commit' -notin $Arguments -or $Arguments[-1] -ne $pr.headRefOid -or $script:checks -ne 'passed') { throw 'Unsafe merge arguments/evidence' }
            $script:merges++;$script:prState='MERGED'; return
        }
    }
    throw 'Unexpected mocked GitHub operation'
}
function Publish-AgentHandoff($Kind,$Sha,$Pull,$Round,$Text) {
    $script:mockHandoffText=$Text
    return 123L
}
function Claim-AgentHandoffs($Kind,$Sha,$Pull,$ExpectedId,[switch]$Resume) {
    if ($ExpectedId -ne 123L) {throw 'Incorrect handoff ID'}
    return $script:mockHandoffText
}
function Invoke-Codex($Settings,$PromptText,$Sandbox,$OutputFile) {
    if (@([regex]::Matches($PromptText, [regex]::Escape((Get-CodingStandards)))).Count -ne 1) { throw 'Shared coding standard missing or duplicated in hybrid prompt' }
    $script:calls+= "$selectedProvider/$Sandbox"
    if ($selectedProvider -eq 'Codex' -and $script:quotaOnce) {
        $script:quotaOnce=$false
        $e=[InvalidOperationException]::new('Mock quota pause')
        $e.Data['test-quota']=$true
        throw $e
    }
    if ($Sandbox -eq 'read-only') {
        if ($selectedProvider -eq 'Codex') { $script:paidPrompt=$PromptText }
        if ($selectedProvider -eq 'Codex' -and $PromptText -notmatch 'BEGIN LOCAL REVIEW|CI required checks:') {throw 'Paid reviewer did not receive review evidence'}
        $verdict=if($selectedProvider -eq 'Codex'){$script:paidReview}else{'APPROVED'}
        if($script:diagnostic){ $verdict,$script:diagnostic | Set-Content -LiteralPath $OutputFile }
        elseif($verdict -eq 'CHANGES_REQUESTED'){ $verdict,'Fix fixture source.' | Set-Content -LiteralPath $OutputFile } else { $verdict | Set-Content -LiteralPath $OutputFile }
    } else {
        $verdict=if($selectedProvider -eq 'Codex'){if($script:primaryVerdict -and $script:calls.Count -eq 1){$script:primaryVerdict}else{'COMPLETE'}}else{$script:localVerdict}
        if($script:diagnostic){ $verdict,$script:diagnostic | Set-Content -LiteralPath $OutputFile }
        elseif($verdict -eq 'CHANGES_REQUESTED'){ $verdict,'Fix fixture source.' | Set-Content -LiteralPath $OutputFile }
        elseif($verdict -eq 'REVIEW'){ $verdict,'Proposed shared mutable state requires explicit human approval.' | Set-Content -LiteralPath $OutputFile }
        else { $verdict | Set-Content -LiteralPath $OutputFile }
        if(($script:testFailure -and $script:calls.Count -eq 1) -or ($script:fallbackTestFailure -and $script:calls.Count -eq 2)) {
            $output=if($script:testInfra){'CreateProcessSecurityEnvironment: Access denied'}else{'Expected access denied but received success'}
            @{type='item.completed';item=@{type='command_execution';command='dotnet test';exit_code=1;aggregated_output=$output}} | ConvertTo-Json -Compress | Set-Content -LiteralPath "$OutputFile.jsonl"
        }
        if($script:stderrFailure -and $script:calls.Count -eq 1) {
            'CreateProcessSecurityEnvironment: Access denied (1101753)' | Set-Content -LiteralPath "$OutputFile.stderr"
            throw "Agent exited with code 1. See $OutputFile.stderr"
        }
    }
}
function Reset-Test($Name) {
    $script:paidPrompt='';$script:moveHead=$false
    $script:key=$Name
    $script:runDir=(New-Item -ItemType Directory -Path (Join-Path $root $Name)).FullName
    $script:LogFile=Join-Path $runDir 'run.log'
    $script:cloudFallbackMarker=Join-Path $locks "$key.cloud-fallback"
    $script:calls=@();$script:saved=$false;$script:disposition='';$script:reason='';$script:comment='';$script:merges=0
    $script:head=$pr.headRefOid;$script:prState='OPEN';$script:draft=$true;$script:checks='passed';$script:localVerdict='COMPLETE';$script:paidReview='APPROVED'
    $script:testFailure=$false;$script:fallbackTestFailure=$false;$script:testInfra=$false;$script:stderrFailure=$false;$script:quotaOnce=$false;$script:primaryVerdict='';$script:diagnostic=''
    $script:selectedProvider='Ollama'; $script:AllowCloudFallback=$true
}
$implementation=Join-Path $PSScriptRoot '../implementation.ps1'
try {
    Reset-Test 'complete'; . $implementation
    if (($calls -join ',') -ne 'Ollama/workspace-write' -or !$saved) {throw 'Successful local run used paid model'}
    Reset-Test 'fallback';$localVerdict='NEEDS_CLOUD'; . $implementation
    if (($calls -join ',') -ne 'Ollama/workspace-write,Codex/workspace-write' -or !$saved -or $selectedProvider -ne 'Ollama') {throw 'Provider fallback incorrect'}
    Reset-Test 'human';$localVerdict='REVIEW'; . $implementation
    if ($calls.Count -ne 1 -or $outcome -ne 'REVIEW' -or (Get-Content $report -Raw) -notmatch 'shared mutable state requires explicit human approval') {throw 'Shared-state human decision launched paid fallback or lost its rationale'}
    Reset-Test 'verification';$testFailure=$true; . $implementation
    if ($calls.Count -ne 2 -or $calls[1] -ne 'Codex/workspace-write') {throw 'Unresolved verification did not use fallback'}
    Reset-Test 'quota';$localVerdict='NEEDS_CLOUD';$quotaOnce=$true;. $implementation
    if (($calls -join ',') -ne 'Ollama/workspace-write,Codex/workspace-write,Codex/workspace-write') {throw 'Quota retry repeated local model'}
    Reset-Test 'disabled';$localVerdict='BLOCKED';$AllowCloudFallback=$false;$failed=$false
    try {. $implementation} catch {$failed=$true}
    if (!$failed -or $calls.Count -ne 1) {throw 'Cloud-disable switch failed'}
    foreach ($provider in 'Ollama','Codex') {
        foreach ($status in 'BLOCKED','INFRASTRUCTURE','NEEDS_CLOUD') {
            Reset-Test "no-fallback-$provider-$status"
            $selectedProvider=$provider
            $localVerdict=$status
            $primaryVerdict=$status
            if ($status -eq 'NEEDS_CLOUD') { $diagnostic='Strict MXC probe access denied (1101753) before analysis' }
            $cfg.codex.fallback.model='fixture-strong-model'
            $failed=$false
            try { . $implementation } catch { $failed=$true }
            if (!$failed -or $calls.Count -ne 1 -or $saved -or (Test-Path $cloudFallbackMarker)) { throw "Unsafe fallback for $provider/$status" }
        }
        Reset-Test "code-failure-$provider"
        $selectedProvider=$provider
        $localVerdict='NEEDS_CLOUD'
        $primaryVerdict='NEEDS_CLOUD'
        $cfg.codex.fallback.model='fixture-strong-model'
        . $implementation
        if ($calls.Count -ne 2 -or !$saved) { throw "Known code failure did not trigger configured fallback for $provider" }
    }
    foreach($provider in 'Ollama','Codex') {
        Reset-Test "complete-code-failure-$provider"; $selectedProvider=$provider
        $cfg.codex.fallback.model='fixture-strong-model';$testFailure=$true
        . $implementation
        if($calls.Count -ne 2 -or !$saved){throw "Unresolved code verification did not fallback for $provider"}
        Reset-Test "complete-infra-failure-$provider";$selectedProvider=$provider
        $cfg.codex.fallback.model='fixture-strong-model';$testFailure=$true;$testInfra=$true
        $failed=$false;try{. $implementation}catch{$failed=$true}
        if(!$failed -or $calls.Count -ne 1 -or $saved){throw "False COMPLETE or paid fallback for $provider infrastructure"}
        Reset-Test "stderr-infra-$provider";$selectedProvider=$provider
        $cfg.codex.fallback.model='fixture-strong-model';$localVerdict='NEEDS_CLOUD';$primaryVerdict='NEEDS_CLOUD';$stderrFailure=$true
        $failed=$false;try{. $implementation}catch{$failed=$true}
        if(!$failed -or $calls.Count -ne 1 -or $saved){throw "Stderr infrastructure triggered fallback for $provider"}
        Reset-Test "fallback-invalid-complete-$provider";$selectedProvider=$provider
        $cfg.codex.fallback.model='fixture-strong-model';$localVerdict='NEEDS_CLOUD';$primaryVerdict='NEEDS_CLOUD';$fallbackTestFailure=$true
        $failed=$false;try{. $implementation}catch{$failed=$true}
        if(!$failed -or $calls.Count -ne 2 -or $saved){throw "Cloud fallback accepted unresolved verification for $provider"}
    }
    Reset-Test 'infra-structured-tool-event'
    $report=Join-Path $runDir 'diagnostic.txt'
    'NEEDS_CLOUD' | Set-Content -LiteralPath $report
    '{"type":"item.completed","item":{"type":"command_execution","exit_code":1,"aggregated_output":"CreateProcessSecurityEnvironment: Access denied"}}' | Set-Content -LiteralPath "$report.jsonl"
    if ((Get-ImplementationFallbackReason $report '') -ne 'infrastructure-or-verification') {throw 'Failed command infrastructure evidence missed'}
    '{"type":"turn.failed","error":{"message":"CreateProcessSecurityEnvironment: Access denied"}}' | Set-Content -LiteralPath "$report.jsonl"
    if ((Get-ImplementationFallbackReason $report '') -ne 'infrastructure-or-verification') {throw 'Structured turn failure missed'}
    '{"type":"item.completed","item":{"type":"reasoning","text":"Access denied"}}' | Set-Content -LiteralPath "$report.jsonl"
    if ((Get-ImplementationFallbackReason $report '') -ne 'substantive-code-failure') {throw 'Unrelated reasoning altered fallback'}
    # A successful retry clears its prior failed command; application assertions
    # mentioning authorization are code defects, not OS/agent permissions.
    @(
        '{"type":"item.completed","item":{"type":"command_execution","command":"dotnet restore","exit_code":1,"aggregated_output":"NU1301 unable to load the service index"}}'
        '{"type":"item.completed","item":{"type":"command_execution","command":"dotnet restore","exit_code":0,"aggregated_output":"Success"}}'
        '{"type":"item.completed","item":{"type":"command_execution","command":"dotnet test","exit_code":1,"aggregated_output":"Expected access denied but received success"}}'
    ) | Set-Content -LiteralPath "$report.jsonl"
    if ((Get-ImplementationFallbackReason $report '') -ne 'substantive-code-failure') {throw 'Recovered infrastructure or test assertion prevented substantive fallback'}
    'NEEDS_CLOUD','Strict MXC probe access denied (1101753)' | Set-Content -LiteralPath $report
    '{"type":"item.completed","item":{"type":"command_execution","command":"git status","exit_code":0,"aggregated_output":"clean"}}' | Set-Content -LiteralPath "$report.jsonl"
    if ((Get-ImplementationFallbackReason $report '') -ne 'infrastructure-or-verification') {throw 'Unrelated successful command suppressed terminal infrastructure evidence'}
    $cfg.codex.fallback.model=$null
    Reset-Test 'recover';'pending' | Set-Content $cloudFallbackMarker; . $implementation
    if (($calls -join ',') -ne 'Codex/workspace-write') {throw 'Recovered fallback repeated local model'}
    Reset-Test 'review-correction';$paidReview='CHANGES_REQUESTED'; Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) $pr.headRefOid 'base'
    if (($calls -join ',') -ne 'Ollama/read-only,Codex/read-only' -or $disposition -ne 'implement' -or !(Test-Path (Join-Path $runDir 'pipeline-next')) -or $merges) {throw 'Correction dispatch incorrect'}
    if ((Get-LocalCorrectionPrompt) -notmatch 'BEGIN FINDINGS') {throw 'Correction findings missing'}
    $calls=@();Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) $pr.headRefOid 'base'
    if($calls.Count -or $disposition -ne 'human-review'){throw 'Unchanged correction caused another model call'}
    $historicLink='https://github.com/fixture/project/actions/runs/1'
    $reviewTask="Issue #37 for PR #46. Historical CI failed at $staleHead. See $historicLink." + [Environment]::NewLine + (Get-CodingStandards)
    foreach ($cloudOnly in $false,$true) {
        Reset-Test "review-pass-$cloudOnly"
        Invoke-HybridReview $reviewTask $pr.headRefOid 'base' -CloudOnly:$cloudOnly
        if ($merges -ne 1 -or $prState -ne 'MERGED') {throw 'Verified approved review did not merge exact head'}
        $evidence=[regex]::Match($paidPrompt,'(?s)--- BEGIN CURRENT CI EVIDENCE ---.*?--- END CURRENT CI EVIDENCE ---').Value
        if (!$evidence.Contains("GitHub PR head: $($pr.headRefOid)") -or !$evidence.Contains($checkLink) -or
            !$evidence.Contains('CI required checks: passed. All checks: passed.') -or $evidence.Contains($historicLink) -or
            $paidPrompt.Contains('large test logs') -or $evidence.Length -gt 500) {throw 'Actual paid review prompt did not contain compact current-head evidence'}
    }
    foreach ($scenario in 'missing','stale','failed','pending') {
        Reset-Test "evidence-$scenario"
        $checks=$scenario
        Invoke-HybridReview $reviewTask $pr.headRefOid 'base' -CloudOnly
        $expected=switch ($scenario) { 'failed' {'blocked'} 'pending' {'pending'} default {'unverified'} }
        if (!$paidPrompt.Contains("CI required checks: $expected. All checks: $expected.") -or
            ($paidPrompt.Contains($checkLink) -ne ($scenario -in 'failed','pending')) -or
            $merges -or $disposition -ne 'human-review' -or (Test-Path (Join-Path $locks "$key.approved"))) {
            throw "CI evidence did not fail closed for $scenario"
        }
    }
    Reset-Test 'head-changed-during-evidence'
    $moveHead=$true
    Invoke-HybridReview $reviewTask $pr.headRefOid 'base' -CloudOnly
    if ($calls.Count -or $merges -or (Get-Content (Join-Path $runDir 'pipeline-next')) -ne 'review') {
        throw 'Changed head did not invalidate the review request'
    }
    Reset-Test 'hard-rule-review';$paidReview='HUMAN_REVIEW';Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) $pr.headRefOid 'base'
    if ($merges -or $disposition -ne 'human-review' -or (Test-Path (Join-Path $runDir 'pipeline-next'))) {throw 'Confirmed hard-rule violation permitted automatic merge or correction'}
    Reset-Test 'no-ci';$checks='missing';Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) $pr.headRefOid 'base'
    if ($merges -or $disposition -ne 'human-review') {throw 'Missing CI permitted merge'}
    Reset-Test 'failed-ci';$checks='failed';Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) $pr.headRefOid 'base'
    if ($merges -or $disposition -ne 'human-review') {throw 'Failed CI permitted merge'}
    foreach($provider in 'Codex','Ollama') {
        Reset-Test "direct-$provider"; $selectedProvider=$provider
        Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) $pr.headRefOid 'base' -CloudOnly
        if (($calls -join ',') -ne 'Codex/read-only' -or $merges -ne 1) { throw "Direct review failed for $provider" }
        Reset-Test "direct-missing-ci-$provider"; $selectedProvider=$provider; $checks='missing'
        Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) $pr.headRefOid 'base' -CloudOnly
        if (($calls -join ',') -ne 'Codex/read-only' -or $merges -or $disposition -ne 'human-review') { throw "Direct review ignored CI for $provider" }
    }
    'PASS: fallback, quota recovery, privacy override, local/cloud reviews, direct paid review for both providers, correction loop, exact-head CI merge gate'
} finally {
    $resolved=[IO.Path]::GetFullPath($root)
    if ($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and ([IO.Path]::GetFileName($resolved) -match '^issuepilot-hybrid-test-[a-f0-9]{32}$')) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}

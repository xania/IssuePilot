. (Join-Path $PSScriptRoot '../submodules.ps1')
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../review-policy.ps1')
$codingStandards=Get-CodingStandards
# This is a workflow behavior test, separate from generic schema validation.
$compositionRule = @((Read-CodingStandards) | Where-Object { $_.id -ceq 'function-composition' })
if ($compositionRule.Count -ne 1 -or $compositionRule[0].level -cne 'hard') {
    throw 'Composition must retain its stable hard-rule ID'
}
foreach ($label in 'Function composition', 'Process composition', 'Module composition', 'Necessary dependency') {
    if (@($compositionRule[0].examples | Where-Object { $_.label -ceq $label }).Count -ne 1) {
        throw "Composition rule must include exactly one example labeled '$label'"
    }
}
$stateRule=@((Read-CodingStandards) | Where-Object { $_.id -ceq 'no-shared-mutable-state' })
if ($stateRule.Count -ne 1 -or $stateRule[0].level -cne 'hard') { throw 'Shared-state human escalation must remain a hard rule' }
foreach ($rule in (Read-CodingStandards)) {
    if ($rule.id -ceq 'complexity-and-coupling-heuristics') { if($rule.level -cne 'advisory'){throw 'Complexity must remain advisory'} } elseif($rule.level -cne 'hard'){throw "Existing hard rule $($rule.id) was weakened"}
}
foreach ($status in 'REVIEW','NEEDS_CLOUD','COMPLETE','CHANGES_REQUESTED','HUMAN_REVIEW') {
    if ($codingStandards -cnotmatch "\b$status\b") { throw "Mandatory rule envelope must specify $status routing" }
}
. (Join-Path $PSScriptRoot '../cloud-fallback.ps1')
. (Join-Path $PSScriptRoot '../native.ps1')
. (Join-Path $PSScriptRoot '../hybrid-review.ps1')
. (Join-Path $PSScriptRoot '../phase-knowledge.ps1')
# Load only read-only approval helpers; common.ps1 otherwise initializes live state.
$commonAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../common.ps1'),[ref]$null,[ref]$null)
foreach($name in 'Read-CiReviewApproval','Test-CiReviewApproval','Move-StateFileWithRetry','Test-OnlyApprovedIssue','Get-ReviewApprovalOrigin','Get-RetainableReviewApproval'){
    $definition=$commonAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    . ([scriptblock]::Create($definition.Extent.Text))
}

. (Join-Path $PSScriptRoot '../error-triage.ps1')
$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
$root=(New-Item -ItemType Directory -Path (Join-Path $temp ('issuepilot-hybrid-test-'+[guid]::NewGuid().ToString('N')))).FullName
$locks=(New-Item -ItemType Directory (Join-Path $root 'locks')).FullName
$local=$root
$repo='fixture/project'
$n=36
$branch='readypilot/issue-36'
$pr=[pscustomobject]@{number=44;url='https://example.invalid/pr/44';headRefOid='head';baseRefName='main'}
$cfg=@{codex=@{implementation=@{};fallback=@{model=$null};review=@{};maxFallbackAttempts=1}}
$labels=@{human='human-review';implement='implement';approved='agent-approved';review='agent-review';error='error';inProgress='in-progress';changes='changes-requested'}
$cancel=Join-Path $root 'cancel'
$issue=@{title='Fixture';body='Do the task and verify with tests.'}
$Mode='Pipeline'
$AllowHybridReview=$true
$AllowAutoMerge=$true
$AllowCloudFallback=$true
function Test-Cancellation {}
function Invoke-GuardedCheckoutGit($Path,$Arguments) { Invoke-Checked git (@('-C',$Path)+$Arguments) }
function Confirm-MergeSubmoduleSnapshot($Sha,$BaseSha) {
    if ($Sha -cne 'head' -or $BaseSha -cne 'base') {throw 'Wrong merge snapshot'}
    if ($key -eq 'submodule-trust-blocked') {
        $failure=[InvalidOperationException]::new('Fixture untrusted module')
        $failure.Data['issuepilot-submodule-infrastructure']=$true
        $failure.Data['issuepilot-submodule-public']='Fixture foreign pin'
        throw $failure
    }
}
function Set-RunStage($Stage) {}
function Get-Issue($Number){return @{state='open';labels=@(@{name='agent-approved'})}}
function Test-Blocked($Item,$Name){return $false}
function Test-UsagePauseError($ErrorRecord) { return [bool]$ErrorRecord.Exception.Data['test-quota'] }
function Get-BlockingUsagePause { return $null }
function Save-IssueChanges($Message) { $script:saved=$true }
function Get-LiveBranchCommit($Repository,$Name) {
    if ($Name -eq 'main') {
        if ($key -eq 'advanced-base') { return 'new-base' }
        return 'base'
    }
    if ($Name -eq $branch -and $key -eq 'advanced-head') { return 'new-head' }
    if ($Name -eq $branch) { return $script:head }
    throw 'Unexpected branch queried'
}
function Get-OpenPR($Repo,$Number) { return $pr }
function Request-Human($Message) { $script:disposition='human-review'; $script:reason=$Message }
function Request-TechnicalHold($Code,$Message) { $script:disposition='technical-hold'; $script:reason=$Message }
$ownerDecisionAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../worker.ps1'),[ref]$null,[ref]$null)
$ownerDecision=$ownerDecisionAst.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Request-OwnerDecisionOrTechnicalHold'},$true)
. ([scriptblock]::Create($ownerDecision.Extent.Text))
function Request-TechnicalReviewRetry($Message) { $script:disposition='technical-retry'; $script:reason=$Message }
function Set-IssueStatus($Label,$Color) { $script:disposition=$Label }
function Set-ClosedPRStatus($Pull) { throw 'Unexpected closed PR' }
function Start-Sleep {}
function gh {
    if ($args[0] -ne 'pr' -or $args[1] -ne 'checks') {throw 'Unexpected gh call'}
    $global:LASTEXITCODE=0
    if($script:checks -eq 'missing'){return '[]'}
    if($script:checks -eq 'required-missing-all-pending'){
        if('--required' -in $args){return '[]'}
        $global:LASTEXITCODE=8;return '[{"bucket":"pending","name":"tests","state":"IN_PROGRESS"}]'
    }
    if($script:checks -eq 'required-failed-all-pending'){
        if('--required' -in $args){$global:LASTEXITCODE=1;return '[{"bucket":"fail","name":"tests","state":"FAILURE"}]'}
        $global:LASTEXITCODE=8;return '[{"bucket":"pending","name":"tests","state":"IN_PROGRESS"}]'
    }
    if($script:checks -eq 'failed'){$global:LASTEXITCODE=1;return '[{"bucket":"fail","name":"tests","state":"FAILURE"}]'}
    if($script:checks -eq 'pending'){$global:LASTEXITCODE=8;return '[{"bucket":"pending","name":"tests","state":"IN_PROGRESS"}]'}
    return '[{"bucket":"pass","name":"tests","state":"SUCCESS"}]'
}
function Invoke-Checked($File,$Arguments) {
    if($File -eq 'gh' -and $Arguments[0] -eq 'api' -and $Arguments[1] -match '/commits/([^/]+)/(check-runs|status)\?'){
        $sha=$Matches[1];$endpoint=$Matches[2]
        if($endpoint -eq 'check-runs'){
            $evidenceSha=if($key -eq 'stale-ci-evidence'){'previous-head'}else{$sha}
            return @{name='tests';head_sha=$evidenceSha;status='completed';conclusion='success';id=456;details_url='https://github.com/fixture/project/actions/runs/123/job/456';suite=11;app=15368}|ConvertTo-Json -Compress
        }
        return @{sha=$sha;statuses=@()}|ConvertTo-Json -Compress
    }
    if ($File -eq 'git' -and '--name-status' -in $Arguments) { return 'M src/File.cs' }
    if ($File -eq 'git' -and '--name-only' -in $Arguments) { return 'src/File.cs' }
    if ($File -ne 'gh') { throw 'Unexpected mock command' }
    switch ($Arguments[1]) {
        'view' { return @{number=44;url=$pr.url;headRefOid=$script:head;baseRefOid='base';baseRefName='main';headRefName=$branch;state=$script:prState;isDraft=$script:draft;isCrossRepository=$false;mergeable='MERGEABLE';mergeStateStatus='CLEAN';reviewDecision='APPROVED'}|ConvertTo-Json -Compress }
        'comment' {
            $script:comment=if('--body-file' -in $Arguments){Get-Content -LiteralPath $Arguments[-1] -Raw}else{$Arguments[-1]}
            return
        }
        'ready' { $script:draft=$false;return }
        'merge' {
            if ('--admin' -in $Arguments -or '--match-head-commit' -notin $Arguments -or $Arguments[-1] -ne 'head' -or $script:checks -ne 'passed') { throw 'Unsafe merge arguments/evidence' }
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
    if ($key -in 'unavailable-correction','unavailable-error-repair') { throw 'Handoff claimed before readiness was verified' }
    return $script:mockHandoffText
}
$localModel='fixture-local-model'
function Assert-LocalModelReady([string]$Model) {
    if ($Model -cne 'fixture-local-model') { throw 'Unexpected model readiness check' }
    if ($key -in 'recover','unavailable-correction','unavailable-error-repair') { throw 'Fixture model is unavailable' }
}
function Invoke-Codex($Settings,$PromptText,$Sandbox,$OutputFile) {
    if (@([regex]::Matches($PromptText, [regex]::Escape((Get-CodingStandards)))).Count -ne 1) { throw 'Shared coding standard missing or duplicated in hybrid prompt' }
    if ($key -eq 'self-maintenance-fallback' -and ($PromptText -notmatch 'including candidate worker.ps1' -or $PromptText -notmatch 'Never modify the live installation' -or $PromptText -match 'Do not change the worker')) { throw 'Self-maintenance scope lost in implementation or fallback' }
    if ($key -eq 'ordinary-restriction' -and $PromptText -notmatch 'Do not change the worker') { throw 'Ordinary restriction lost' }
    $script:calls+= "$selectedProvider/$Sandbox"
    if ($key -eq 'self-maintenance-quota-denial' -or $key -like 'self-maintenance-evidence-*') {
        Invoke-VerifiedCodexFixture $Settings $PromptText $Sandbox $OutputFile
        return
    }
    if ($selectedProvider -eq 'Codex' -and $script:quotaOnce) {
        $script:quotaOnce=$false
        $e=[InvalidOperationException]::new('Mock quota pause')
        $e.Data['test-quota']=$true
        throw $e
    }
    if ($Sandbox -eq 'read-only') {

        if ($selectedProvider -eq 'Codex' -and $PromptText -notmatch 'BEGIN LOCAL REVIEW|CI required checks:') {throw 'Paid reviewer did not receive review evidence'}
        if($selectedProvider -eq 'Codex' -and $key -like 'ci-evidence-prompt-*'){
            if($PromptText -notmatch [regex]::Escape('https://github.com/fixture/project/actions/runs/123/job/456') -or
                $PromptText -notmatch 'Exact head: head\. Base: base\.' -or
                $PromptText -notmatch 'CI required checks: passed\. All checks: passed\.' -or
                $PromptText -notmatch 'CI assertions elsewhere in issue text or preliminary findings may be historical' -or
                $PromptText -match 'OLD_RUN_SHOULD_NOT_APPEAR'){throw 'Independent review received incorrect or missing exact-head CI evidence'}
        }
        if($selectedProvider -eq 'Codex' -and $key -cin 'ci-evidence-cloud','ci-evidence-hybrid','ci-evidence-rerun'){
            # Assert against the prompt in the actual invocation, not a shared
            # capture variable which can survive between test cases.
            $expectedState=if($key -ceq 'ci-evidence-rerun'){'unverified'}else{'passed'}
            $expectedHead='a'*40
            if(!$PromptText.Contains("Exact head: $expectedHead.") -or
                !$PromptText.Contains("CI required checks: $expectedState. All checks: $expectedState. Exact commit verification: $expectedState.") -or
                !$PromptText.Contains('Historical issue CI failed.') -or $PromptText.Length -gt 16000){
                throw 'Independent review request lost compact exact-head evidence'
            }
            $expectedJob='https://github.com/fixture/project/actions/runs/123/job/456'
            if($key -ceq 'ci-evidence-rerun'){
                if(!$PromptText.Contains('result links unavailable') -or $PromptText.Contains('https://github.com/fixture/project/actions/runs/123/job/457') -or
                    $PromptText.Contains($expectedJob)){throw 'Same-head rerun presented superseded CI evidence or a mismatched link'}
            }elseif(!$PromptText.Contains($expectedJob)){throw 'Verified exact-head job link missing from paid review request'}
        }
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
        if($key -like 'self-maintenance-mixed-denial-*') {
            if ($key -like 'self-maintenance-mixed-denial-cloud-*' -and $selectedProvider -eq 'Codex') {
                ($key.Split('-')[-1]),'Read succeeded but MXC denied the worker.ps1 write.' | Set-Content -LiteralPath $OutputFile
            }
            @{type='turn.started'}|ConvertTo-Json -Compress|Set-Content "$OutputFile.jsonl"
            @{type='turn.completed'}|ConvertTo-Json -Compress|Add-Content "$OutputFile.jsonl"
            Assert-SelfMaintenanceAttemptResult $selfMaintenanceRoot $Sandbox $OutputFile
        }
        if($script:stderrFailure -and $script:calls.Count -eq 1) {
            'CreateProcessSecurityEnvironment: Access denied (1101753)' | Set-Content -LiteralPath "$OutputFile.stderr"
            throw "Agent exited with code 1. See $OutputFile.stderr"
        }
    }
}
function Reset-Test($Name) {
    $script:key=$Name
    $script:runDir=(New-Item -ItemType Directory -Path (Join-Path $root $Name)).FullName
    $script:LogFile=Join-Path $runDir 'run.log'
    $script:cloudFallbackMarker=Join-Path $locks "$key.cloud-fallback"
    $script:calls=@();$script:saved=$false;$script:disposition='';$script:reason='';$script:comment='';$script:merges=0
    $script:head='head';$script:prState='OPEN';$script:draft=$true;$script:checks='passed';$script:localVerdict='COMPLETE';$script:paidReview='APPROVED'
    $script:testFailure=$false;$script:fallbackTestFailure=$false;$script:testInfra=$false;$script:stderrFailure=$false;$script:quotaOnce=$false;$script:primaryVerdict='';$script:diagnostic=''
    $script:selectedProvider='Ollama'; $script:AllowCloudFallback=$true
}
$implementation=Join-Path $PSScriptRoot '../implementation.ps1'
try {
    Reset-Test 'complete'; . $implementation
    if (($calls -join ',') -ne 'Ollama/workspace-write' -or !$saved) {throw 'Successful local run used paid model'}
    & {
        . (Join-Path $PSScriptRoot '../workspace.ps1')
        # Restore the fixture save hook shadowed by dot-sourcing the policy helpers.
        function Save-IssueChanges($Message) { $script:saved=$true }
        $selfMaintenanceRoot='C:\fixture\isolated-candidate'
        Reset-Test 'self-maintenance-fallback'; $script:localVerdict='NEEDS_CLOUD'; . $implementation
        if (($calls -join ',') -ne 'Ollama/workspace-write,Codex/workspace-write' -or !$saved) {throw 'Self-maintenance fallback scope failed'}
        foreach($verdict in 'BLOCKED','CODE_FAILURE','REVIEW') {
            Reset-Test "self-maintenance-mixed-denial-$verdict"
            $script:localVerdict=$verdict;$script:diagnostic='Read succeeded but MXC denied the worker.ps1 write.'
            $held=$false
            try {. $implementation} catch {if(!(Test-SelfMaintenanceIsolationError $_)){throw};$held=$true}
            if(!$held -or $calls.Count -ne 1 -or $saved -or (Test-Path $cloudFallbackMarker)){throw 'Mixed denial escaped primary implementation into fallback or commit'}
        }
        foreach($verdict in 'BLOCKED','REVIEW'){
            Reset-Test "self-maintenance-mixed-denial-cloud-$verdict";$script:localVerdict='NEEDS_CLOUD'
            $held=$false
            try {. $implementation} catch {if(!(Test-SelfMaintenanceIsolationError $_)){throw};$held=$true}
            if(!$held -or ($calls -join ',') -ne 'Ollama/workspace-write,Codex/workspace-write' -or $saved){throw 'Mixed cloud-fallback denial escaped into commit or another model'}
        }
        $workerAst=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../worker.ps1'),[ref]$null,[ref]$null)
        $entry=$workerAst.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Codex'},$true)
        if(!$entry){throw 'Missing verified agent entry'}
        . ([scriptblock]::Create($entry.Extent.Text.Replace('function Invoke-Codex(','function Invoke-VerifiedCodexFixture(')))
        $state=$root;$baseSha="fixture";$worktree=$root
        function Assert-SelfMaintenanceAgentPreflight {}
        function Assert-AgentWorktreeSubmodules {}
        function Invoke-CodexProcess($Settings,$PromptText,$Sandbox,$OutputFile,$Authorization) {
            if($key -like 'self-maintenance-evidence-*'){
                $verdict=$key.Split('-')[-1]
                $verdict|Set-Content $OutputFile
                $log="$OutputFile.jsonl"
                if($key -like '*-missinglog-*'){return}
                if($key -like '*-emptylog-*'){''|Set-Content $log;return}
                @{type='turn.started'}|ConvertTo-Json -Compress|Set-Content $log
                function Write-FixtureRecord($Kind,$Item,$Path){
                    @{type=$Kind;item=$Item}|ConvertTo-Json -Compress|Add-Content -LiteralPath $Path
                }
                function Write-FixtureCommand($Id,$Command,$Code,$Output,$Path){
                    Write-FixtureRecord 'item.started' @{type='command_execution';id=$Id;command=$Command} $Path
                    Write-FixtureRecord 'item.completed' @{type='command_execution';id=$Id;command=$Command;exit_code=$Code;aggregated_output=$Output} $Path
                }
                if($key -like '*-native-*'){
                    Write-FixtureCommand 'one' 'Set-Content fixture' 1 "Set-Content: Access to the path 'C:\candidate\worker.ps1' is denied." $log
                    Write-FixtureCommand 'two' 'Set-Content fixture' 0 'Retried command' $log
                } elseif($key -like '*-zeroexit-*'){
                    Write-FixtureCommand 'one' 'Set-Content fixture' 0 ([char]27+'[31;1m'+"Set-Content: Access to the path 'C:\candidate\worker.ps1' is denied."+[char]27+'[0m') $log
                } elseif($key -like '*-unknownrecord-*'){
                    '{"type":"unrecognized.event"}'|Set-Content -LiteralPath $log
                    throw 'Agent exited with code 1'
                } elseif($key -like '*-updatederror-*'){
                    Write-FixtureRecord 'item.updated' @{type='error';message='MXC denied write'} $log
                } elseif($key -like '*-updatedcommand-*'){
                    Write-FixtureRecord 'item.started' @{type='command_execution';id='one';command='native fixture'} $log
                    Write-FixtureRecord 'item.updated' @{type='command_execution';id='one';command='native fixture';aggregated_output='Access is denied.'} $log
                    Write-FixtureRecord 'item.completed' @{type='command_execution';id='one';command='native fixture';exit_code=0;aggregated_output=''} $log
                } elseif($key -like '*-structureditem-*'){
                    Write-FixtureRecord 'item.completed' @{type='error';message='MXC denied write'} $log
                } elseif($key -like '*-genericcmdlet-*'){
                    Write-FixtureCommand 'one' 'native fixture' 0 "Export-Csv: Access to the path 'C:\candidate\worker.ps1' is denied." $log
                } elseif($key -like '*-plaindenial-*'){
                    Write-FixtureCommand 'one' 'native fixture' 0 "Access is denied.`nUnrelated successful command" $log
                } elseif($key -like '*-missingoutput-*'){
                    Write-FixtureRecord 'item.started' @{type='command_execution';id='one';command='Set-Content fixture'} $log
                    Write-FixtureRecord 'item.completed' @{type='command_execution';id='one';command='Set-Content fixture';exit_code=1} $log
                } elseif($key -like '*-invalidoutput-*'){
                    Write-FixtureCommand 'one' 'Set-Content fixture' 1 @('not a scalar') $log
                } elseif($key -like '*-invalidexit-*'){
                    Write-FixtureCommand 'one' 'Set-Content fixture' '0' '' $log
                } elseif($key -like '*-missingitem-*'){
                    @{type='item.completed'}|ConvertTo-Json -Compress|Add-Content $log
                } elseif($key -like '*-unmatched-*'){
                    Write-FixtureRecord 'item.started' @{type='command_execution';id='one';command='native fixture'} $log
                    return
                } elseif($key -like '*-unmatchedcompletion-*'){
                    Write-FixtureRecord 'item.completed' @{type='command_execution';id='one';command='native fixture';exit_code=0;aggregated_output=''} $log
                } elseif($key -like '*-mismatch-*'){
                    Write-FixtureRecord 'item.started' @{type='command_execution';id='one';command='native fixture'} $log
                    Write-FixtureRecord 'item.completed' @{type='command_execution';id='one';command='another command';exit_code=0;aggregated_output=''} $log
                } elseif($key -like '*-duplicate-*'){
                    Write-FixtureCommand 'one' 'native fixture' 0 '' $log
                    Write-FixtureCommand 'one' 'native fixture' 0 '' $log
                } elseif($key -like '*-incompleteturn-*'){
                    Write-FixtureCommand 'one' 'native fixture' 0 '' $log
                    return
                } elseif($key -like '*-source-*'){
                    foreach($source in 'workspace.ps1','tests/self-maintenance.ps1'){
                        $content=Get-Content -LiteralPath (Join-Path $PSScriptRoot "../$source") -Raw
                        Write-FixtureCommand $source "Get-Content $source" 0 $content $log
                    }
                    'Pending CI; publication is a dispatcher responsibility.'|Add-Content $OutputFile
                } elseif($key -like '*-stderr-*'){
                    'MXC denied write.'|Set-Content "$OutputFile.stderr"
                    1..100|ForEach-Object {"Unrelated diagnostic $_"}|Add-Content "$OutputFile.stderr"
                } elseif($key -like '*-exception-*'){
                    throw [UnauthorizedAccessException]::new("Access to the path 'C:\candidate\worker.ps1' is denied.")
                } else {
                    '{not-json'|Add-Content $log
                }
                @{type='turn.completed'}|ConvertTo-Json -Compress|Add-Content $log
                return
            }
            'MXC denied the requested write before an external quota pause.'|Set-Content "$OutputFile.stderr"
            $e=[InvalidOperationException]::new('Mock external quota pause')
            $e.Data['test-quota']=$true
            throw $e
        }
        foreach($evidence in 'native','zeroexit','unknownrecord','updatederror','updatedcommand','structureditem','genericcmdlet','plaindenial','stderr','exception','malformed','missingoutput','invalidoutput','invalidexit','missingitem','unmatched','unmatchedcompletion','mismatch','duplicate','missinglog','emptylog','incompleteturn'){
            foreach($verdict in 'CODE_FAILURE','REVIEW'){
                Reset-Test "self-maintenance-evidence-$evidence-$verdict"
                $held=$false
                try {. $implementation} catch {if(!(Test-SelfMaintenanceIsolationError $_)){throw};$held=$true}
                if(!$held -or $calls.Count -ne 1 -or $saved -or (Test-Path $cloudFallbackMarker)){throw "Central verification lost $evidence evidence for $verdict"}
            }
        }
        Reset-Test 'self-maintenance-evidence-source-COMPLETE'
        . $implementation
        if($calls.Count -ne 1 -or !$saved){throw 'Successful source inspection was incorrectly classified as denial'}
        Reset-Test 'self-maintenance-evidence-source-REVIEW'
        . $implementation
        if($calls.Count -ne 1 -or $outcome -ne 'REVIEW'){throw 'Successful source inspection lost REVIEW disposition'}
        Reset-Test 'self-maintenance-quota-denial'
        $held=$false
        try {Invoke-PaidAgent $cfg.codex.fallback $codingStandards 'workspace-write' 'fixture' 'fixture quota'|Out-Null}
        catch {if(!(Test-SelfMaintenanceIsolationError $_)){throw};$held=$true}
        if(!$held -or $calls.Count -ne 1 -or $saved){throw 'Captured denial reached paid quota retry'}
        $handoffId=Publish-AgentHandoff 'error-repair' 'head' 44 1 'Fixture recovery'
        Write-HybridRecord 'error-repair' @{state='pending';sha='head';pr=44;round=1;commentId=$handoffId}
        if ((Get-ErrorRepairPrompt) -notmatch 'including candidate worker.ps1'){throw 'Recovery scope lost'}
    }
    Reset-Test 'ordinary-restriction'; . $implementation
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
    # Valid private historical observations are not live diagnostics. Malformed
    # private suffixes and real command/terminal diagnostics still fail closed.
    'COMPLETE','PHASE_SUMMARY_JSON: {"approach":"Historical NU1301","decisions":"","contractImpact":"","openQuestions":""}','KNOWLEDGE_OBSERVATIONS_JSON: [{"context":"Earlier permission denied"}]'|Set-Content $report
    '{"type":"turn.started"}','{"type":"turn.completed"}'|Set-Content "$report.jsonl"
    if(Test-ImplementationVerificationBlocked $report){throw 'History incorrectly blocked implementation'}
    if(Test-SelfMaintenanceEvidence $report ''){throw 'History incorrectly triggered self-maintenance denial'}
    'COMPLETE','PHASE_SUMMARY_JSON: {','"openQuestions":"NU1301"}'|Set-Content $report
    if(!(Test-ImplementationVerificationBlocked $report)){throw 'Malformed private suffix accepted'}
    $malformed=$false;try{$null=Test-SelfMaintenanceEvidence $report ''}catch{$malformed=$true}
    if(!$malformed){throw 'Self-maintenance accepted ambiguous private suffix'}
    'COMPLETE','PHASE_SUMMARY_JSON: {"approach":"Historical NU1301","decisions":"","contractImpact":"","openQuestions":""}'|Set-Content $report
    'NU1301'|Set-Content "$report.stderr"
    if(!(Test-ImplementationVerificationBlocked $report) -or !(Test-SelfMaintenanceEvidence $report '')){throw 'Real stderr diagnostic was suppressed'}
    Remove-Item -LiteralPath "$report.stderr"
    # A successful rg -n source citation is duplicated in CLI stderr; the
    # actual reported denial fixture is not a runtime denial.
    $trustedLines=@(Get-Content -LiteralPath $PSCommandPath)
    $lineIndex=0
    while($lineIndex -lt $trustedLines.Count -and $trustedLines[$lineIndex] -notmatch 'Read succeeded but MXC denied the worker.ps1 write.'){ $lineIndex++ }
    if($lineIndex -ge $trustedLines.Count){throw 'Missing trusted source citation fixture'}
    $citation="tests/hybrid-workflow.ps1:$($lineIndex+1):"+$trustedLines[$lineIndex]
    $searchCommand="rg -n 'MXC denied' tests/hybrid-workflow.ps1"
    $startItem=@{type='command_execution';id='rg-fixture';command=$searchCommand}
    $completeItem=@{type='command_execution';id='rg-fixture';command=$searchCommand;exit_code=0;aggregated_output=$citation}
    $events=@(@{type='turn.started'},@{type='item.started';item=$startItem},@{type='item.completed';item=$completeItem},@{type='turn.completed'})
    @($events|ForEach-Object {ConvertTo-Json -InputObject $_ -Depth 5 -Compress})|Set-Content "$report.jsonl"
    $citation,$citation|Set-Content "$report.stderr"
    if(Test-SelfMaintenanceEvidence $report ''){throw 'Correlated successful fixture-source citation incorrectly blocked self-maintenance'}
    # A matching but fabricated source line and an arbitrary command naming rg
    # cannot authenticate a source citation even with successful exit status.
    $fake='tests/nonexistent.ps1:123:    MXC denied the worker write.'
    $completeItem.aggregated_output=$fake
    $fake|Set-Content "$report.stderr"
    @($events|ForEach-Object {ConvertTo-Json -InputObject $_ -Depth 5 -Compress})|Set-Content "$report.jsonl"
    if(!(Test-SelfMaintenanceEvidence $report '')){throw 'Fabricated fixture source excused denial'}
    $completeItem.aggregated_output=$citation
    $startItem.command=$completeItem.command="Write-Output 'fixture citation'; # rg -n"
    $citation|Set-Content "$report.stderr"
    @($events|ForEach-Object {ConvertTo-Json -InputObject $_ -Depth 5 -Compress})|Set-Content "$report.jsonl"
    if(!(Test-SelfMaintenanceEvidence $report '')){throw 'Arbitrary command spoofed numbered search'}
    foreach($badCommand in @(
        'rg -n ''NONMATCHING_PATTERN_123'' tests/hybrid-workflow.ps1',
        'rg -n ''--help'' tests/hybrid-workflow.ps1',
        '"C:\candidate\pwsh.exe" -Command "rg -n ''MXC denied'' tests/hybrid-workflow.ps1"'
    )){
        $startItem.command=$completeItem.command=$badCommand
        @($events|ForEach-Object {ConvertTo-Json -InputObject $_ -Depth 5 -Compress})|Set-Content "$report.jsonl"
        if(!(Test-SelfMaintenanceEvidence $report '')){throw 'Untrusted launcher or nonmatching search authenticated a denial'}
    }
    $startItem.command=$completeItem.command=$searchCommand
    @($events|ForEach-Object {ConvertTo-Json -InputObject $_ -Depth 5 -Compress})|Set-Content "$report.jsonl"
    ($citation+' different')|Set-Content "$report.stderr"
    if(!(Test-SelfMaintenanceEvidence $report '')){throw 'Unmatched stderr citation was suppressed'}
    $citation,'Access is denied.'|Set-Content "$report.stderr"
    if(!(Test-SelfMaintenanceEvidence $report '')){throw 'Real stderr denial was suppressed by a correlated citation'}
    $citation|Set-Content "$report.stderr"
    $completeItem.exit_code=1
    @($events|ForEach-Object {ConvertTo-Json -InputObject $_ -Depth 5 -Compress})|Set-Content "$report.jsonl"
    if(!(Test-SelfMaintenanceEvidence $report '')){throw 'Failed command incorrectly excused stderr denial'}
    Remove-Item -LiteralPath "$report.stderr"
    $cfg.codex.fallback.model=$null
    Reset-Test 'recover';'pending' | Set-Content $cloudFallbackMarker; . $implementation
    if (($calls -join ',') -ne 'Codex/workspace-write') {throw 'Recovered fallback repeated local model'}
    Reset-Test 'review-correction';$paidReview='CHANGES_REQUESTED'; Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base'
    if (($calls -join ',') -ne 'Ollama/read-only,Codex/read-only' -or $disposition -ne 'implement' -or !(Test-Path (Join-Path $runDir 'pipeline-next')) -or $merges) {throw 'Correction dispatch incorrect'}
    if ((Get-LocalCorrectionPrompt (Get-LocalCorrectionHandoff)) -notmatch 'BEGIN FINDINGS') {throw 'Correction findings missing'}
    $calls=@();Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base'
    if($calls.Count -or $disposition -ne 'technical-hold'){throw 'Unchanged correction caused another model call'}
    & {
        $locks=(New-Item -ItemType Directory (Join-Path $root 'phase-locks')).FullName
        $cfg=[pscustomobject]@{codex=$cfg.codex;knowledgePilot='retrieve'}
        $worktree=$root
        Reset-Test 'phase-correction-limit'
        Write-HybridRecord 'correction' @{pr=44;sha='previous-head';base='base';round=2}
        $script:paidReview='CHANGES_REQUESTED'
        $script:diagnostic="Fix fixture source.`nPHASE_SUMMARY_JSON: {""approach"":""private fixture detail""}"
        Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
        if($disposition -cne 'technical-hold' -or $comment -notmatch 'Fix fixture source' -or $comment -match 'private fixture detail|PHASE_SUMMARY_JSON'){
            throw 'Correction-limit escalation did not preserve only the public findings'
        }
        Reset-Test 'phase-multiline-private'
        $script:paidReview='HUMAN_REVIEW'
        $script:diagnostic="Fix fixture source.`nPHASE_SUMMARY_JSON: {`n""approach"":""private fixture detail""`n}"
        Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
        if($disposition -cne 'technical-retry' -or $comment -or $reason -match 'private fixture detail'){throw 'Hybrid review published an ambiguous report'}
    }
    foreach($cloud in $false,$true) {
        Reset-Test "launch-infrastructure-$cloud"
        $held=& {
            function Invoke-Codex {
                $failure=[InvalidOperationException]::new('Fixture launch guard failed')
                $failure.Data['issuepilot-submodule-infrastructure']=$true
                throw $failure
            }
            try {
                Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly:$cloud
                return $false
            } catch { return (Test-SubmoduleInfrastructureError $_) }
        }
        if (!$held -or $merges -or (Read-HybridRecord 'local-review')) {throw 'Launch guard failure was treated as a model result'}
    }
    function Record-IndependentReviewFollowups($Review,$Repository,$Issue,$Pull,$Head,$Directory,$Label) {
        if($Repository -cne 'fixture/project' -or $Issue -ne 36 -or $Pull -ne 44 -or $Head -cne 'head' -or $Review.warnings.Count -ne 1){throw 'Incorrect review follow-up handoff'}
        $script:recordedFollowups++
    }
    foreach($v in 'APPROVED','CHANGES_REQUESTED','HUMAN_REVIEW'){
        Reset-Test "review-followups-$v";$paidReview=$v;$script:recordedFollowups=0
        $diagnostic="Concrete blocking evidence when applicable.`nFOLLOW_UPS_JSON: [{`"code`":`"NAMING`",`"location`":`"src/File.cs`",`"message`":`"Clarify names.`"}]"
        Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
        if($script:recordedFollowups -ne 1 -or @($calls).Count -ne 1){throw 'Follow-up forced another review or was not recorded'}
        if($v -ceq 'APPROVED' -and $merges -ne 1){throw 'Optional review finding blocked verified approval'}
        if($v -ceq 'CHANGES_REQUESTED' -and ($merges -or $disposition -ne 'implement' -or $script:mockHandoffText -match 'FOLLOW_UPS_JSON|Clarify names')){throw 'Optional review finding leaked into blocking correction'}
        if($v -ceq 'HUMAN_REVIEW' -and ($merges -or $disposition -ne 'technical-hold')){throw 'Optional review finding weakened hard-rule verdict'}
    }
    Reset-Test 'review-malformed-followup';$diagnostic='FOLLOW_UPS_JSON: [{"code":"CRITICAL","location":"src/File.cs","message":"Actual security defect."}]'
    Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
    if($merges -or $disposition -ne 'technical-retry'){throw 'Malformed critical follow-up did not fail technically'}
    Reset-Test 'review-pass';Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base'
    if ($merges -ne 1 -or $prState -ne 'MERGED' -or
        (Get-Content -LiteralPath (Join-Path $runDir 'pipeline-next')) -cne 'post-merge-rescan'){throw 'Verified exact merge did not request immediate repository rescan'}
    foreach ($race in 'advanced-base','advanced-head') {
        Reset-Test $race
        Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
        if ($merges -or $disposition -ne 'agent-review') {throw "Stale PR metadata allowed a merge after $race"}
    }
    # Real exact record + marker with only live base moved must not remove
    # approval or permit merge; scanner will prove integration independently.
    foreach($staleCase in 'base-only','head-changed','user-review','missing-marker','malformed-origin'){
        Reset-Test "retention-stale-$staleCase"
        & {
            $oldHead='a'*40;$oldBase='b'*40;$newBase='c'*40
            $pr=@{number=44;url='https://github.com/fixture/project/pull/44';headRefOid=$oldHead;baseRefName='main'}
            $current=@{number=44;url=$pr.url;state='OPEN';headRefOid=$oldHead;baseRefOid=$oldBase;
                headRefName=$branch;baseRefName='main';isCrossRepository=$false}
            function Get-LiveBranchCommit($Repository,$Name){
                if($Name -ceq 'main'){return $newBase}
                if($Name -ceq $branch){if($staleCase -ceq 'head-changed'){return ('d'*40)};return $oldHead}
                throw 'Unexpected ref'
            }
            function Get-Issue($Number){return @{state='open';labels=@(@{name=$(if($staleCase -ceq 'user-review'){'agent-review'}else{'agent-approved'})})}}
            $record=@{pr=44;url=$pr.url;sha=$oldHead;base=$oldBase;verdict='APPROVED';reviewedAt='2026-12-30T08:00:00Z'}
            if($staleCase -ceq 'malformed-origin'){$record.retainedFrom=@{sha=$oldHead;base='invalid'}}
            Write-HybridRecord 'ci-review' $record
            if($staleCase -cne 'missing-marker'){"44:$oldHead"|Set-Content -LiteralPath (Join-Path $locks "$key.approved")}
            if($staleCase -ceq 'base-only'){
                $record=Read-CiReviewApproval $key
                $eligible=Test-OnlyApprovedIssue (Get-Issue $n) $labels
                $proof=Get-RetainableReviewApproval $key $current (Get-Issue $n) $labels $oldHead $oldBase
                if(!$proof){throw "Exact base-only fixture proof missing: record=$($record|ConvertTo-Json -Compress); approved=$eligible; marker=$((Get-Content -LiteralPath (Join-Path $locks "$key.approved") -Raw).Trim()); pull=$($current|ConvertTo-Json -Compress)"}
            }
            Requeue-StaleReview $current $oldHead $oldBase
            $next=Get-Content -LiteralPath (Join-Path $runDir 'pipeline-next')
            if($staleCase -ceq 'base-only'){
                if($disposition -or $merges -or $next -cne 'rescan' -or (Read-CiReviewApproval $key).sha -cne $oldHead){throw 'Approved base-only stale check lost evidence or bypassed fresh CI'}
            }elseif($disposition -cne 'agent-review' -or $merges -or $next -cne 'review'){throw "$staleCase incorrectly retained approval"}
        }
    }
    # Real Git tree-delta proof in a local synthetic repository; no remote
    # transport is involved. The full merge-conflict fixture covers publication.
    & {
        $proofDir=Join-Path $root 'review-retention-git'
        $null=New-Item -ItemType Directory $proofDir
        . (Join-Path $PSScriptRoot '../native.ps1')
        . (Join-Path $PSScriptRoot '../workspace.ps1')
        . (Join-Path $PSScriptRoot '../merge-conflict.ps1')
        function Invoke-Checked($File,$Arguments){
            $r=Invoke-NativeCaptured $File $Arguments
            if($r.exitCode -ne 0){throw "Fixture Git command failed: $($Arguments -join ' ')"}
            return $r.output
        }
        $env:GIT_AUTHOR_NAME=$env:GIT_COMMITTER_NAME='Review fixture'
        $env:GIT_AUTHOR_EMAIL=$env:GIT_COMMITTER_EMAIL='review@example.invalid'
        $null=Invoke-Checked git @('init','-q','-b','main',$proofDir)
        'initial'|Set-Content (Join-Path $proofDir 'feature.txt')
        $null=Invoke-Checked git @('-C',$proofDir,'add','.')
        $null=Invoke-Checked git @('-C',$proofDir,'commit','-qm','initial')
        $oldBase=Invoke-Checked git @('-C',$proofDir,'rev-parse','HEAD')
        $null=Invoke-Checked git @('-C',$proofDir,'switch','-qc','topic')
        'topic'|Set-Content (Join-Path $proofDir 'feature.txt')
        $null=Invoke-Checked git @('-C',$proofDir,'commit','-qam','topic')
        $oldHead=Invoke-Checked git @('-C',$proofDir,'rev-parse','HEAD')
        $null=Invoke-Checked git @('-C',$proofDir,'switch','-q','main')
        'base'|Set-Content (Join-Path $proofDir 'base.txt')
        $null=Invoke-Checked git @('-C',$proofDir,'add','.')
        $null=Invoke-Checked git @('-C',$proofDir,'commit','-qm','base')
        $newBase=Invoke-Checked git @('-C',$proofDir,'rev-parse','HEAD')
        $null=Invoke-Checked git @('-C',$proofDir,'switch','-q','topic')
        $null=Invoke-GuardedCheckoutGit $proofDir @('merge','--no-edit','--no-ff',$newBase)
        $newHead=Invoke-Checked git @('-C',$proofDir,'rev-parse','HEAD')
        $expectedTree=Invoke-Checked git @('-C',$proofDir,'rev-parse',($newHead+'^{tree}'))
        if(!(Test-UnchangedReviewIntegration $proofDir $oldBase $oldHead $newBase $newHead $expectedTree)){throw 'Real unchanged feature delta did not retain'}
        if(Test-UnchangedReviewIntegration $proofDir $oldBase $oldHead $newBase $newHead ('f'*40)){throw 'Wrong merge tree retained'}
        # Create a two-parent commit with a changed feature blob using the
        # same exact parents; the raw tree delta must reject that candidate.
        'altered topic'|Set-Content (Join-Path $proofDir 'feature.txt')
        $null=Invoke-Checked git @('-C',$proofDir,'add','--','feature.txt')
        $changedTree=Invoke-Checked git @('-C',$proofDir,'write-tree')
        $changedHead=Invoke-Checked git @('-C',$proofDir,'commit-tree',$changedTree,'-p',$oldHead,'-p',$newBase,'-m','changed delta')
        if(Test-UnchangedReviewIntegration $proofDir $oldBase $oldHead $newBase $changedHead $changedTree){throw 'Changed feature delta retained'}
        # Repeated refresh must prove that the first derived pair still has
        # the original delta and that both original commit identities survive.
        $null=Invoke-Checked git @('-C',$proofDir,'reset','--hard',$newHead)
        $null=Invoke-Checked git @('-C',$proofDir,'switch','-q','main')
        'next base'|Set-Content (Join-Path $proofDir 'next-base.txt')
        $null=Invoke-Checked git @('-C',$proofDir,'add','.')
        $null=Invoke-Checked git @('-C',$proofDir,'commit','-qm','another base')
        $secondBase=Invoke-Checked git @('-C',$proofDir,'rev-parse','HEAD')
        $null=Invoke-Checked git @('-C',$proofDir,'switch','-q','topic')
        $null=Invoke-GuardedCheckoutGit $proofDir @('merge','--no-edit','--no-ff',$secondBase)
        $secondHead=Invoke-Checked git @('-C',$proofDir,'rev-parse','HEAD')
        $secondTree=Invoke-Checked git @('-C',$proofDir,'rev-parse',($secondHead+'^{tree}'))
        $firstReceipt=[pscustomobject]@{sha=$newHead;base=$newBase;retainedFrom=[pscustomobject]@{sha=$oldHead;base=$oldBase}}
        $origin=Get-ReviewApprovalOrigin $firstReceipt
        if(!$origin -or $origin.sha -cne $oldHead -or $origin.base -cne $oldBase -or
            !(Test-ReviewRetentionOrigin $proofDir $origin $newHead $newBase) -or
            !(Test-UnchangedReviewIntegration $proofDir $newBase $newHead $secondBase $secondHead $secondTree)){throw 'Second real Git refresh lost original provenance'}
        if(Test-ReviewRetentionOrigin $proofDir ([pscustomobject]@{sha=$changedHead;base=$oldBase}) $newHead $newBase){throw 'Unrelated derived origin accepted'}
    }
    Reset-Test 'malformed-derived-exact-approval'
    & {
        $exactHead='a'*40;$exactBase='b'*40
        $pr=@{number=44;url='https://github.com/fixture/project/pull/44';headRefOid=$exactHead;baseRefName='main'}
        Write-HybridRecord 'ci-review' @{pr=44;url=$pr.url;sha=$exactHead;base=$exactBase;verdict='APPROVED';reviewedAt='2026-12-30T08:00:00Z';retainedFrom=@{sha='invalid';base=('c'*40)}}
        "44:$exactHead"|Set-Content -LiteralPath (Join-Path $locks "$key.approved")
        if(Read-CiReviewApproval $key){throw 'Malformed derived receipt accepted by exact approval reader'}
        Invoke-HybridAutoMerge $exactHead $exactBase
        if($merges -or $disposition -cne 'technical-hold'){throw 'Malformed derived exact-current receipt permitted merge'}
    }
    Reset-Test 'stale-approval'
    '44:previous-head' | Set-Content (Join-Path $locks "$key.approved")
    Invoke-HybridAutoMerge 'head' 'base'
    if ($merges -or $disposition -ne 'technical-hold') {throw 'Previous-head approval permitted a merge'}
    Reset-Test 'hard-rule-review';$paidReview='HUMAN_REVIEW';Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base'
    if ($merges -or $disposition -ne 'technical-hold' -or (Test-Path (Join-Path $runDir 'pipeline-next'))) {throw 'Confirmed hard-rule violation permitted automatic merge or correction'}
    Reset-Test 'no-ci';$checks='missing';Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base'
    if($merges -or $disposition -ne 'agent-approved'){throw 'Missing CI merged or prematurely invalidated code approval'}
    Invoke-HybridAutoMerge 'head' 'base' -Wait
    if ($merges -or $disposition -ne 'agent-approved' -or $calls.Count -ne 2) {throw 'Persistent missing CI permitted merge or another model'}
    Reset-Test 'failed-ci';$checks='failed';Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base'
    if ($merges -or $disposition -ne 'technical-hold') {throw 'Failed CI permitted merge or paid triage'}
    Reset-Test 'review-before-ci';$checks='pending'
    Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
    if(($calls -join ',') -ne 'Codex/read-only' -or $disposition -ne 'agent-approved' -or $merges -or
        (Get-Content (Join-Path $runDir 'pipeline-next')) -ne 'ci-gate' -or
        !(Test-CiReviewApproval (Read-CiReviewApproval $key) (Get-HybridPR))){throw 'Pending CI did not preserve independent code approval'}
    # A new worker reads the saved approval, sees CI green, and uses no model.
    $checks='passed'
    Invoke-HybridAutoMerge 'head' 'base' -Wait
    if($merges -ne 1 -or ($calls -join ',') -ne 'Codex/read-only'){throw 'CI status required another paid review'}

    # A final required aggregate build may not exist until pending jobs finish.
    Reset-Test 'required-aggregate-pending';$checks='required-missing-all-pending'
    Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
    if((Get-ExactReviewChecks 'head' 'base').State -cne 'pending'){throw 'Missing aggregate despite running checks was not marked pending'}
    & {function Start-Sleep {throw 'Pending CI occupied a worker'}; Invoke-HybridAutoMerge 'head' 'base' -Wait}
    if($merges -or $disposition -ne 'agent-approved' -or !(Read-CiReviewApproval $key) -or $calls.Count -ne 1){throw 'Pending aggregate discarded review or merged'}
    $checks='passed';Invoke-HybridAutoMerge 'head' 'base' -Wait
    if($merges -ne 1 -or $calls.Count -ne 1){throw 'Completed aggregate did not resume exact approval'}
    Reset-Test 'failed-among-pending';$checks='required-failed-all-pending'
    Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
    if($merges -or $disposition -ne 'technical-hold' -or $calls.Count -ne 1){throw 'Pending CI hid an actual required failure'}
    # A transient failure to inspect CI expansion cannot override observed live
    # pending checks, nor hide a real failure while expansion itself is pending.
    Reset-Test 'ci-expansion-pending-precedence'
    & {
        $repo='xania/IssuePilot'
        function Get-HybridCheckState($Url,[switch]$Required) {
            return [pscustomobject]@{State=if($Required){$requiredState}else{$allState};Names=@('Plan CI')}
        }
        function Read-HybridRecord($Suffix) { if($Suffix -ceq 'ci-expansion'){return @{fixture=$true}} }
        function Advance-CiExpansion($Expansion,$Current,$Sha,$BaseSha) {return $expansionState}
        foreach($case in @(
            @{required='unverified';all='pending';expansion='unverified';expected='pending'},
            @{required='blocked';all='pending';expansion='pending';expected='failed'},
            @{required='blocked';all='pending';expansion='unverified';expected='failed'},
            @{required='unverified';all='unverified';expansion='unverified';expected='unverified'}
        )){
            $requiredState=$case.required;$allState=$case.all;$expansionState=$case.expansion
            if((Get-ExactReviewChecks 'head' 'base').State -cne $case.expected){throw 'CI expansion incorrectly displaced observed check evidence'}
        }
    }
    Reset-Test 'submodule-trust-blocked';$checks='pending'
    Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
    $checks='passed'
    Invoke-HybridAutoMerge 'head' 'base' -Wait
    if($merges -or $disposition -ne 'technical-hold' -or $reason -cne 'Repository fixture/project; branch readypilot/issue-36. Fixture foreign pin' -or !(Test-Path (Join-Path $locks "$key.integration-hold")) -or ($calls -join ',') -ne 'Codex/read-only'){throw 'Resumed CI gate bypassed submodule trust hold'}
    Reset-Test 'submodule-unmerged';$checks='passed'
    & {
        $dependencyMerged=$false
        function Confirm-MergeSubmoduleSnapshot($Sha,$BaseSha) {
            if($Sha -cne 'head' -or $BaseSha -cne 'base'){throw 'Wrong merge snapshot'}
            if(!$dependencyMerged){throw (New-SubmoduleMergePending 'fixture/module' ('a'*40))}
        }
        Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
        if($merges -or $disposition -ne 'agent-approved' -or
            !(Test-CiReviewApproval (Read-CiReviewApproval $key) (Get-HybridPR)) -or
            (Test-Path (Join-Path $locks "$key.integration-hold")) -or
            (Get-Content (Join-Path $runDir 'pipeline-next')) -ne 'ci-gate' -or
            ($calls -join ',') -ne 'Codex/read-only'){
            throw 'Unmerged submodule discarded review approval, started a model or allowed merge.'
        }
        $dependencyMerged=$true
        Invoke-HybridAutoMerge 'head' 'base' -Wait
        if($merges -ne 1 -or ($calls -join ',') -ne 'Codex/read-only'){
            throw 'Merged submodule dependency did not resume the saved approval without paid review.'
        }
    }
    Reset-Test 'stale-ci-evidence';$checks='passed'
    Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
    if($merges -or $disposition -ne 'agent-approved'){throw 'Stale CI evidence permitted merge or discarded code review'}
    Invoke-HybridAutoMerge 'head' 'base' -Wait
    if($merges -or $disposition -ne 'agent-approved' -or ($calls -join ',') -ne 'Codex/read-only'){throw 'Stale check evidence permitted merge or another reviewer'}
    # Capture exact-head Actions results, never a stale run or an arbitrary URL.
    & {
        $actual='a'*40
        function Invoke-Checked($File,$Arguments) {
            if($File -cne 'gh'){throw 'Unexpected exact-head lookup'}
            switch -Wildcard ($Arguments[1]) {
                "repos/fixture/project/commits/$actual/check-runs?filter=latest&per_page=100" {
                    @(
                        @{head_sha=$actual;app=15368;suite=11;id=456;details_url='https://github.com/fixture/project/actions/runs/123/job/456'}
                        @{head_sha=$actual;app=15368;suite=11;id=457;details_url='https://github.com/fixture/project/actions/runs/999/job/457'}
                        @{head_sha=$actual;app=15368;suite=11;id=458;details_url='https://github.com/fixture/project/actions/runs/123/job/459'}
                        @{head_sha=$actual;app=15368;suite=11;id=460;details_url='https://github.com/fixture/project/actions/runs/222/job/460'}
                        @{head_sha=$actual;app=9;suite=11;id=456;details_url='https://github.com/fixture/project/actions/runs/123'}
                        @{head_sha=('b'*40);app=15368;suite=11;id=456;details_url='https://github.com/fixture/project/actions/runs/999/job/457'}
                        @{head_sha=$actual;app=15368;suite=11;id=456;details_url='https://github.com/foreign/project/actions/runs/444'}
                        @{head_sha=$actual;app=15368;suite=11;id=456;details_url='https://example.invalid/actions/runs/555'}
                        @{head_sha=$actual;app=15368;suite=11;id=456;details_url='https://github.com/fixture/project/actions/runs/123/job/456'}
                    )|ForEach-Object {$_|ConvertTo-Json -Compress};return
                }
                'repos/fixture/project/actions/runs/123' { @{id=123;head_sha=$actual;repository='fixture/project';head_repository='fixture/project';suite=11}|ConvertTo-Json -Compress;return }
                'repos/fixture/project/actions/runs/999' { @{id=999;head_sha=('b'*40);repository='fixture/project';head_repository='fixture/project';suite=11}|ConvertTo-Json -Compress;return }
                'repos/fixture/project/actions/runs/222' { @{id=222;head_sha=$actual;repository='fixture/project';head_repository='foreign/project';suite=11}|ConvertTo-Json -Compress;return }
                'repos/fixture/project/actions/runs/222/jobs?per_page=100' {
                    @{id=460;run_id=222;head_sha=$actual;html_url='https://github.com/fixture/project/actions/runs/222/job/460';check_run_url='https://api.github.com/repos/fixture/project/check-runs/460'}|ConvertTo-Json -Compress;return
                }
                'repos/fixture/project/actions/runs/123/jobs?per_page=100' {
                    @{id=456;run_id=123;head_sha=$actual;html_url='https://github.com/fixture/project/actions/runs/123/job/456';check_run_url='https://api.github.com/repos/fixture/project/check-runs/456'}|ConvertTo-Json -Compress
                    @{id=459;run_id=123;head_sha=$actual;html_url='https://github.com/fixture/project/actions/runs/123/job/459';check_run_url='https://api.github.com/repos/fixture/project/check-runs/459'}|ConvertTo-Json -Compress;return
                }
                default {throw 'Unexpected Actions association lookup'}
            }
        }
        $runs=@(Get-ExactCommitCheckRuns 'fixture/project' $actual)
        $links=@(Get-ExactReviewRunLinks 'fixture/project' $actual $runs)
        if($links.Count -ne 1 -or $links[0] -cne 'https://github.com/fixture/project/actions/runs/123/job/456'){throw 'Unverified or stale run link accepted'}
        if(@(Get-ExactReviewRunLinks 'fixture/project' 'head' $runs).Count){throw 'Unverified head accepted'}
    }
    foreach($cloud in $true,$false){
        Reset-Test "ci-evidence-prompt-$cloud"
        & {
            function Get-ExactReviewRunLinks { return 'https://github.com/fixture/project/actions/runs/123/job/456' }
            Invoke-HybridReview ("Historical issue CI failed. " + (Get-CodingStandards)) 'head' 'base' -CloudOnly:$cloud
        }
        if($calls -notcontains 'Codex/read-only' -or $merges -ne 1){throw 'Independent review did not complete with exact evidence'}
    }
    foreach($case in 'cloud','hybrid','rerun'){
        Reset-Test "ci-evidence-$case"
        $paidReview='HUMAN_REVIEW'
        & {
            $actual='a'*40
            $script:head=$actual
            $latestJob=if($case -ceq 'rerun'){457}else{456}
            $snapshotJob='https://github.com/fixture/project/actions/runs/123/job/456'
            $rerunJob='https://github.com/fixture/project/actions/runs/123/job/457'
            $checkResponses=@(
                @{name='tests';head_sha=$actual;status='completed';conclusion='success';app=15368;suite=11;id=456;details_url=$snapshotJob}
                if($case -ceq 'rerun'){
                    @{name='tests';head_sha=$actual;status='in_progress';conclusion=$null;app=15368;suite=11;id=$latestJob;details_url=$rerunJob}
                }else{
                    @{name='tests';head_sha=$actual;status='completed';conclusion='success';app=15368;suite=11;id=456;details_url=$snapshotJob}
                }
            ).GetEnumerator()
            $invokeFixture=Get-Command Invoke-Checked
            function Invoke-Checked($File,$Arguments) {
                if($File -ceq 'gh' -and $Arguments[0] -ceq 'api'){
                    switch -Wildcard ($Arguments[1]) {
                        "repos/fixture/project/commits/$actual/check-runs?*" {
                            if(!$checkResponses.MoveNext()){throw 'Unexpected extra check records query'}
                            $checkResponses.Current|ConvertTo-Json -Compress
                            return
                        }
                        'repos/fixture/project/actions/runs/123' {
                            @{id=123;head_sha=$actual;repository='fixture/project';head_repository='fixture/project';suite=11}|ConvertTo-Json -Compress;return
                        }
                        'repos/fixture/project/actions/runs/123/jobs?*' {
                            @{id=$latestJob;run_id=123;head_sha=$actual;html_url="https://github.com/fixture/project/actions/runs/123/job/$latestJob";check_run_url="https://api.github.com/repos/fixture/project/check-runs/$latestJob"}|ConvertTo-Json -Compress;return
                        }
                    }
                }
                & $invokeFixture $File $Arguments
            }
            Invoke-HybridReview ("Historical issue CI failed. " + (Get-CodingStandards)) $actual 'base' -CloudOnly:($case -cne 'hybrid')
            if($calls -notcontains 'Codex/read-only' -or $disposition -ne 'technical-hold' -or $merges){throw 'Exact-head evidence case did not invoke the independent reviewer'}
        }
    }
    Reset-Test 'ci-evidence-stale'
    & {
        function Get-ExactReviewRunLinks { $script:head='changed-head'; return 'https://github.com/fixture/project/actions/runs/123/job/456' }
        Invoke-HybridReview ("Historical issue CI failed. " + (Get-CodingStandards)) 'head' 'base' -CloudOnly
    }
    if($calls.Count -or $merges -or $disposition -ne 'agent-review'){throw 'Changed head reached paid reviewer'}
    Reset-Test 'pending-ci-failure';$checks='pending'
    Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
    $checks='failed';Invoke-HybridAutoMerge 'head' 'base' -Wait
    if($merges -or $disposition -ne 'technical-hold' -or ($calls -join ',') -ne 'Codex/read-only' -or !(Read-CiReviewApproval $key)){throw 'Failed CI lost exact review evidence or used another model'}
    Reset-Test 'pending-ci-cancel';$checks='pending'
    Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
    $checks='passed'
    & {function Test-Cancellation {throw 'Fixture cancelled'};try {Invoke-HybridAutoMerge 'head' 'base' -Wait;throw 'Cancellation was ignored'}catch{if($_.Exception.Message -ne 'Fixture cancelled'){throw}}}
    if($merges -or ($calls -join ',') -ne 'Codex/read-only'){throw 'Cancellation merged or started model'}
    Reset-Test 'pending-head-change';$checks='pending'
    Invoke-HybridReview ("Review fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
    $head='another-head';$checks='passed'
    Invoke-HybridAutoMerge 'head' 'base' -Wait
    if($merges -or $disposition -ne 'agent-review' -or ($calls -join ',') -ne 'Codex/read-only'){throw 'A changed head used old review approval'}

    foreach($provider in 'Codex','Ollama') {
        Reset-Test "direct-$provider"; $selectedProvider=$provider
        Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
        if (($calls -join ',') -ne 'Codex/read-only' -or $merges -ne 1) { throw "Direct review failed for $provider" }
        Reset-Test "direct-missing-ci-$provider"; $selectedProvider=$provider; $checks='missing'
        Invoke-HybridReview ("Review this fixture." + [Environment]::NewLine + (Get-CodingStandards)) 'head' 'base' -CloudOnly
        if (($calls -join ',') -ne 'Codex/read-only' -or $merges -or $disposition -ne 'agent-approved') { throw "Direct review ignored pending CI for $provider" }
        Invoke-HybridAutoMerge 'head' 'base' -Wait
        if ($merges -or $disposition -ne 'agent-approved' -or $calls.Count -ne 1) { throw "Direct review ignored persistent missing CI for $provider" }
    }
    'PASS: fallback, quota recovery, privacy override, local/cloud reviews, direct paid review for both providers, correction loop, exact-head CI merge gate'
} finally {
    $resolved=[IO.Path]::GetFullPath($root)
    if ($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and ([IO.Path]::GetFileName($resolved) -match '^issuepilot-hybrid-test-[a-f0-9]{32}$')) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}

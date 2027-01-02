# No GitHub, actual models, global locks, or quota writes.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$root=Split-Path $PSScriptRoot -Parent
. "$root/model-routing.ps1"
function Import-Function([string]$Path,[string]$Name){
    $tokens=$null;$errors=$null
    $ast=[System.Management.Automation.Language.Parser]::ParseFile($Path,[ref]$tokens,[ref]$errors)
    if($errors){throw 'Invalid source syntax.'}
    $node=$ast.Find({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $Name},$true)
    if(!$node){throw "Missing $Name"}
    $node.Extent.Text
}
. ([scriptblock]::Create((Import-Function "$root/worker.ps1" Invoke-Codex)))
. ([scriptblock]::Create((Import-Function "$root/common.ps1" Test-JobMode)))
. ([scriptblock]::Create((Import-Function "$root/common.ps1" Get-AgentArguments)))
. ([scriptblock]::Create((Import-Function "$root/cloud-fallback.ps1" Invoke-PaidAgent)))
function Require([bool]$Condition,[string]$Message){if(!$Condition){throw $Message}}
function Reject([scriptblock]$Action){$rejected=$false;try{&$Action}catch{$rejected=$true};Require $rejected 'Expected rejection'}
$cfg=[pscustomobject]@{modelRouting=(Get-Content "$root/model-routing.example.json" -Raw|ConvertFrom-Json);codex=[pscustomobject]@{profile=$null}}
$modelRoutingPolicy=Get-ModelRoutingPolicy $cfg 'Ollama'
$QueuedModelRoutingMode='local-only'
Require ($modelRoutingPolicy.Mode -ceq 'local-only') 'Expected local-only'
Require ((Get-DispatcherModelRoute $modelRoutingPolicy implementation).Model -ceq 'issuepilot-gpt-oss:20b') 'Wrong default model'
foreach($role in 'repair','conflict','integration-verification'){Require ((Get-DispatcherModelRoute $modelRoutingPolicy $role).Tier -ceq 'elevated') "Wrong tier $role"}
foreach($role in 'review','triage','fallback','preliminary-review'){Require ((Get-ModelRoute $modelRoutingPolicy $role).State -ceq 'blocked') "Paid route leak $role"}
foreach($role in 'ci-gate','closed','deterministic'){Require ((Get-ModelRoute $modelRoutingPolicy $role).State -ceq 'model-free') "Deterministic phase bought model"}
Reject {Get-ModelRoutingPolicy $cfg Codex}
Reject {Get-ModelRoute $modelRoutingPolicy 'agent-selected-model'}
$AllowPaidReview=$true;$AllowErrorTriage=$true
Require (!(Test-JobMode review Pipeline)) 'Review queue bypass'
Require (!(Test-JobMode triage Pipeline)) 'Triage queue bypass'
Require (Test-JobMode closed Pipeline) 'Housekeeping blocked'
Require (Test-JobMode merge-conflict Pipeline) 'Clean Git integration blocked'
Require (Test-JobMode implement Pipeline) 'Local implementation blocked'
$runDir=Join-Path ([IO.Path]::GetTempPath()) ("routing-fixture-"+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $runDir
$selectedProvider='Ollama'
$localModel='not-authorized'
. ([scriptblock]::Create((Import-Function "$root/common.ps1" Get-Key)))
$repo='xania/Fixture';$n=1;$kind='implement';$locks=$runDir
$ModelAdmissionJson=ConvertTo-ModelAdmission (Get-ModelImplementationSelection $modelRoutingPolicy $kind $repo $n $locks) $repo $n
$script:available=$true
$script:readinessCalls=0
$script:launchBoundary=0
function Assert-LocalModelReady($Name){$script:readinessCalls++;Require ($Name -ceq 'issuepilot-gpt-oss:20b') 'Wrong model passed to readiness';if(!$script:available){throw 'mock unavailable'}}
function Get-WindowsSandboxArguments($ProviderName){@()}
function Test-Cancellation {
    # Real selection wrapper and actual CLI argument construction, intercepted
    # before authorization checks and any native process creation.
    $script:launchBoundary++
    $actual=Get-AgentArguments $Settings 'workspace-write' 'fixture' 'fixture'
    Require ('--oss' -in $actual -and 'ollama' -in $actual -and 'issuepilot-gpt-oss:20b' -in $actual -and 'not-authorized' -notin $actual) 'CLI selection mismatch'
    throw 'fixture stopped before process'
}
try{
    Reject {Invoke-Codex ([pscustomobject]@{model='not-authorized'}) 'prompt selecting arbitrary model' 'workspace-write' 'fixture' -ModelRole implementation}
    Require ($script:launchBoundary -eq 1 -and $script:readinessCalls -eq 1) 'Did not reach safe boundary'
    $r=Get-Content (Join-Path $runDir 'model-routes.jsonl') | ConvertFrom-Json
    Require ($r.profile -ceq 'local-coding' -and $r.model -ceq 'issuepilot-gpt-oss:20b') 'Wrong persisted route'
    $script:available=$false
    Reject {Invoke-Codex $null '' 'workspace-write' 'fixture' -ModelRole implementation}
    Require ($script:launchBoundary -eq 1 -and $script:readinessCalls -eq 2) 'Unavailable model reached launch'
    $selectedProvider='Codex'
    foreach($role in 'review','triage','fallback','implementation','ci-gate'){
        Reject {Invoke-Codex $null '' 'read-only' 'fixture' -ModelRole $role}
    }
    Reject {Invoke-PaidAgent $null '' 'read-only' 'fixture' 'error triage cloud'}
    Require ($script:launchBoundary -eq 1 -and $script:readinessCalls -eq 2) 'Blocked phase reached launch'
    Require (@(Get-Content (Join-Path $runDir 'model-routes.jsonl')).Count -eq 1) 'Blocked phase persisted as selected'
    $savedPolicy=$modelRoutingPolicy;$modelRoutingPolicy=$null
    . ([scriptblock]::Create((Import-Function "$root/merge-conflict.ps1" Invoke-ConflictAgent)))
    foreach($role in 'conflict','integration-verification','review','triage','preliminary-review'){
        $deferred=$false
        try{Invoke-Codex $null '' 'read-only' 'fixture' -ModelRole $role}catch{$deferred=Test-ModelRouteDeferralError $_}
        Require $deferred "Removed policy bypass for queued $role"
    }
    Reject {Invoke-PaidAgent $null '' 'read-only' 'fixture' 'error triage cloud'}
    Reject {Invoke-ConflictAgent @('fixture-file')}
    Require ($script:launchBoundary -eq 1 -and $script:readinessCalls -eq 2) 'Queued nonimplementation model started after policy removal'
    Require ((Test-JobMode closed Pipeline)) 'Model-free housekeeping blocked by policy removal'
    $modelRoutingPolicy=$savedPolicy
    $hybrid=Get-Content "$root/model-routing.example.json" -Raw|ConvertFrom-Json
    $hybrid.mode='hybrid'
    $hybrid.profiles|Add-Member NoteProperty 'cloud-review' ([pscustomobject]@{provider='Codex';model='owner-review-model';reasoningEffort='medium'})
    $hybrid.roles|Add-Member NoteProperty review ([pscustomobject]@{standard=$null;elevated='cloud-review'})
    $policy=Get-ModelRoutingPolicy ([pscustomobject]@{modelRouting=$hybrid}) 'Ollama'
    Require ((Get-DispatcherModelRoute $policy review).Model -ceq 'owner-review-model') 'Explicit hybrid review not selected'
    Require ((Get-ModelRoute $policy review).State -ceq 'blocked') 'Unknown risk did not block'
    Require ((Get-DispatcherModelRoute $policy fallback).State -ceq 'blocked') 'Fallback escalation'
    $hybrid.mode='local-only'
    Reject {Get-ModelRoutingPolicy ([pscustomobject]@{modelRouting=$hybrid}) 'Ollama'}
    $hybrid.mode='hybrid'
    $hybrid.profiles.'cloud-review'.reasoningEffort='xhigh'
    Reject {Get-ModelRoutingPolicy ([pscustomobject]@{modelRouting=$hybrid}) 'Ollama'}
    Require ($null -eq (Get-ModelRoutingPolicy ([pscustomobject]@{}) 'Codex')) 'Legacy config broken'
    Write-Host 'Model routing regression passed.'
}finally{
    $path=Join-Path $runDir 'model-routes.jsonl'
    if(Test-Path -LiteralPath $path){Remove-Item -LiteralPath $path}
    Remove-Item -LiteralPath $runDir
}

# Exercise the actual dispatcher/worker admission blocks, stopping before
# the following claim statements; no model or GitHub process is launched.
. "$root/handoff.ps1"
. ([scriptblock]::Create((Import-Function "$root/common.ps1" Get-Key)))
. ([scriptblock]::Create((Import-Function "$root/common.ps1" Get-JobKind)))
. ([scriptblock]::Create((Import-Function "$root/common.ps1" Test-CiReviewApproval)))
. ([scriptblock]::Create((Import-Function "$root/common.ps1" Read-CiReviewApproval)))
. ([scriptblock]::Create((Import-Function "$root/implement.ps1" Select-DispatchableCandidates)))
function Import-AdmissionBlock($Path,$Needle){
    $t=$null;$e=$null;$ast=[Management.Automation.Language.Parser]::ParseFile($Path,[ref]$t,[ref]$e)
    $nodes=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.IfStatementAst] -and $n.Extent.Text.StartsWith($Needle)},$true))
    Require ($nodes.Count -eq 1) 'Admission block not unique'
    [scriptblock]::Create($nodes[0].Extent.Text)
}
$dispatcherAdmission=Import-AdmissionBlock "$root/implement.ps1" 'if($modelRoutingPolicy -and $item.Kind'
$workerAdmission=Import-AdmissionBlock "$root/worker.ps1" 'if(($modelRoutingPolicy -or $ModelAdmissionJson) -and $kind'
$runDir=Join-Path ([IO.Path]::GetTempPath()) ("routing-admission-"+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $runDir
$run=$runDir;$locks=$runDir;$repo='xania/Fixture';$n=42;$kind='implement';$key=Get-Key $repo $n
$cfg=[pscustomobject]@{modelRouting=(Get-Content "$root/model-routing.example.json" -Raw|ConvertFrom-Json);autoMerge=$true;pollSeconds=60}
$cfg.modelRouting.profiles|Add-Member NoteProperty 'local-correction' ([pscustomobject]@{provider='Ollama';model='fixture-correction:20b'})
$cfg.modelRouting.roles.implementation.elevated='local-correction'
$modelRoutingPolicy=Get-ModelRoutingPolicy $cfg Ollama
$selectedProvider='Ollama'
$script:pr=[pscustomobject]@{number=44;url='https://github.com/xania/Fixture/pull/44';state='OPEN';headRefOid=('a'*40);baseRefOid=('b'*40);headRefName="readypilot/issue-$n";baseRefName='main';isCrossRepository=$false}
function Get-OpenPR($Name,$Number){$script:pr}
function Get-TrackedPR($Name,$Number){$script:pr}
function Test-ManagedIntegrationCandidate($Pull,$Number,$Name){$false}
function Get-TechnicalHoldLabel($Labels){'technical-hold'}
function Get-IssueTechnicalHoldPath($LockDirectory,$Name,$Number){Join-Path $LockDirectory 'no-hold'}
function Test-RecordedProcess($Path){$false}
function Sort-IssueQueue($Items){$Items}
$labels=[pscustomobject]@{implement='implement';inProgress='in-progress';review='agent-review';approved='agent-approved';changes='changes-requested';human='human-review';error='error'}
$item=[pscustomobject]@{Key=$key;Kind='implement';Repo=$repo;Number=$n;Priority='normal';Reason=''}
$correctionPath=Join-Path $locks "$key.correction.json"
$approvalPath=Join-Path $locks "$key.ci-review.json"
$deferralPath=Join-Path $run "$key.model-route-deferred.json"
$pausedPath=Join-Path $runDir 'paused'
$record=[ordered]@{version=1;transport='local-v1';repository=$repo.ToLowerInvariant();issue=$n;pr=$script:pr.number;sha=$script:pr.headRefOid;base=$script:pr.baseRefOid;round=1;state='pending';text='Synthetic review finding.'}
$record.id=Get-LocalReviewCorrectionId $repo $n $record.pr $record.sha $record.base $record.round $record.text
$record|ConvertTo-Json -Compress|Set-Content -LiteralPath $correctionPath
$original=Get-Content -LiteralPath $correctionPath -Raw
$script:attempted=0;$script:available=$false;$script:readinessCalls=0
function Assert-LocalModelReady($Name){$script:readinessCalls++;Require ($Name -ceq 'fixture-correction:20b') 'Relabelled correction used ordinary profile';if(!$script:available){throw 'Unavailable fixture'}}
try{
    $settledThisRun=@{};$pool='agent';$globalCapacity=@{agent=0}
    foreach($item in @($item)){. $dispatcherAdmission;$script:attempted++}
    Require ($script:attempted -eq 0 -and $script:readinessCalls -eq 1) 'Dispatcher claimed unavailable correction'
    Require ($settledThisRun.ContainsKey($key)) 'No bounded recheck state'
    Require (@(Select-DispatchableCandidates @($item) $settledThisRun @{}).Count -eq 0) 'Unavailable model immediately rescheduled'
    $deferral=Get-Content -LiteralPath $deferralPath -Raw|ConvertFrom-Json
    Require ($deferral.profile -ceq 'local-correction' -and $deferral.correctionidentity -ceq $record.id -and [datetime]$deferral.retryAt -gt [datetime]::UtcNow) 'Deferral not tied to exact correction/model/retry'
    $ModelAdmissionJson=ConvertTo-ModelAdmission (Get-ModelImplementationSelection $modelRoutingPolicy $kind $repo $n $locks) $repo $n
    & ([scriptblock]::Create($workerAdmission.ToString()+[Environment]::NewLine+'$script:attempted++'))
    Require ($script:attempted -eq 0 -and $script:readinessCalls -eq 2) 'Worker mutated state after unavailable route'
    Require ((Get-Content -LiteralPath $pausedPath -Raw).Trim() -ceq 'model-routing') 'Worker did not emit deferred outcome'
    Require ((Get-Content -LiteralPath $correctionPath -Raw) -ceq $original) 'Unavailable correction mutated handoff'
    $script:available=$true
    $settledThisRun.Clear()
    foreach($item in @($item)){. $dispatcherAdmission;$script:attempted++}
    Require ($script:attempted -eq 1 -and $script:readinessCalls -eq 3) 'Fresh availability not resumed'
    $expected=$ModelAdmissionJson
    $workerFixture=[scriptblock]::Create($workerAdmission.ToString()+[Environment]::NewLine+'$script:attempted++')
    Remove-Item -LiteralPath $correctionPath
    & $workerFixture
    Require ($script:attempted -eq 1 -and $script:readinessCalls -eq 3) 'Disappearing correction reached worker claim'
    $record.state='done';$record|ConvertTo-Json -Compress|Set-Content -LiteralPath $correctionPath
    & $workerFixture
    Require ($script:attempted -eq 1 -and $script:readinessCalls -eq 3) 'Done correction silently downgraded'
    $record.state='pending';$original|Set-Content -LiteralPath $correctionPath -NoNewline
    $cfg.modelRouting.profiles.'local-correction'.model='changed-profile:20b'
    $modelRoutingPolicy=Get-ModelRoutingPolicy $cfg Ollama
    & $workerFixture
    Require ($script:attempted -eq 1 -and $script:readinessCalls -eq 3) 'Changed configuration reached claim'
    $cfg.modelRouting.profiles.'local-correction'.model='fixture-correction:20b'
    $modelRoutingPolicy=Get-ModelRoutingPolicy $cfg Ollama
    $ModelAdmissionJson=''
    & $workerFixture
    Require ($script:attempted -eq 1 -and $script:readinessCalls -eq 3) 'Missing dispatcher admission reached claim'
    $ModelAdmissionJson=$expected
    $modelRoutingPolicy=$null
    & $workerFixture
    Require ($script:attempted -eq 1 -and $script:readinessCalls -eq 3) 'Removed routing policy reached claim'
    $modelRoutingPolicy=Get-ModelRoutingPolicy $cfg Ollama
    # The actual initial invocation checks again after a correction is claimed.
    $record.state='claimed';$record|ConvertTo-Json -Compress|Set-Content -LiteralPath $correctionPath
    $correctionHandoff=Get-Content -LiteralPath $correctionPath -Raw|ConvertFrom-Json
    Remove-Item -LiteralPath $correctionPath
    $deferred=$false
    try{Invoke-Codex $null '' 'workspace-write' 'fixture' -ModelRole implementation}catch{$deferred=Test-ModelRouteDeferralError $_}
    Require ($deferred -and $script:readinessCalls -eq 3 -and $script:launchBoundary -eq 1) 'Post-claim disappearance escaped bound launch'
    $record.state='pending';$original|Set-Content -LiteralPath $correctionPath -NoNewline
    $correctionHandoff=$null
    $cfg.modelRouting.roles.implementation.elevated=$null
    $modelRoutingPolicy=Get-ModelRoutingPolicy $cfg Ollama
    foreach($item in @($item)){. $dispatcherAdmission;$script:attempted++}
    Require ($script:attempted -eq 1 -and $script:readinessCalls -eq 3) 'Blocked elevated route downgraded'
    $cfg.modelRouting.roles.implementation.elevated='local-correction'
    $modelRoutingPolicy=Get-ModelRoutingPolicy $cfg Ollama
    $script:pr.baseRefOid=('c'*40)
    foreach($item in @($item)){. $dispatcherAdmission;$script:attempted++}
    Require ($script:attempted -eq 1 -and $script:readinessCalls -eq 3) 'Stale exact correction downgraded'
    Require ((Get-Content -LiteralPath $correctionPath -Raw) -ceq $original) 'Stale correction mutated'
    $AllowAutoMerge=Test-LocalOnlyMergePermission $cfg $true
    $AllowPaidReview=$false;$AllowErrorTriage=$false;$AllowHybridReview=$false
    Require ($AllowAutoMerge -and !(Test-LocalOnlyMergePermission $cfg $true $true) -and !(Test-LocalOnlyMergePermission $cfg $false)) 'Explicit merge or legacy no-cloud authority incorrect'
    $queueIssue=[pscustomobject]@{number=$n;state='open';labels=@([pscustomobject]@{name='agent-approved'})}
    @{verdict='APPROVED';pr=$script:pr.number;url=$script:pr.url;sha=$script:pr.headRefOid;base=$script:pr.baseRefOid}|ConvertTo-Json -Compress|Set-Content -LiteralPath $approvalPath
    Require ((Get-JobKind $queueIssue $repo) -ceq 'ci-gate' -and (Test-JobMode ci-gate Pipeline)) 'Exact prior CI gate not admitted locally'
    $script:pr.headRefOid=('d'*40)
    Require ((Get-JobKind $queueIssue $repo) -ceq 'review' -and !(Test-JobMode review Pipeline)) 'Stale approval became merge eligibility'
    Require ($script:readinessCalls -eq 3) 'CI gate invoked model readiness'
    Write-Host 'Exact correction deferred admission and independent CI queue gate passed.'
    # Actual process entry, mocked only at lock/authorized native start.
    # Change live correction/refs while acquiring the serialized local lease.
    . ([scriptblock]::Create((Import-Function "$root/worker.ps1" Invoke-CodexProcess)))
    . ([scriptblock]::Create((Import-Function "$root/worker.ps1" Confirm-RepairModelStart)))
    . "$root/ci-failure-handover.ps1"
    $script:pr.headRefOid=$record.sha;$script:pr.baseRefOid=$record.base
    $script:liveBase=$script:pr.baseRefOid
    function Get-LiveBranchCommit($Name,$Branch){if($Branch -ceq 'main'){$script:liveBase}else{$script:pr.headRefOid}}
    $record.state='claimed';$record|ConvertTo-Json -Compress|Set-Content -LiteralPath $correctionPath
    $correctionHandoff=Get-Content -LiteralPath $correctionPath -Raw|ConvertFrom-Json
    $kind='recover'
    $route=Get-ModelImplementationSelection $modelRoutingPolicy $kind $repo $n $locks
    $route|Add-Member NoteProperty ReadinessAt ([datetime]::UtcNow)
    $ModelAdmissionJson=ConvertTo-ModelAdmission $route $repo $n
    $cfg|Add-Member NoteProperty codex ([pscustomobject]@{executable='pwsh';profile=$null})
    $ConfigPath=Join-Path $runDir 'config.json'
    $cfg|ConvertTo-Json -Depth 10|Set-Content -LiteralPath $ConfigPath
    $provider='Ollama';$selectedProvider='Ollama';$localModel=$route.Model
    $worktree=$runDir;$selfMaintenanceRoot=$null;$stage='implementation';$authorization=$null
    $workflowSlot=[pscustomobject]@{Name=(Join-Path $runDir 'slot.lock')}
    $output=Join-Path $runDir 'process-fixture'
    $script:nativeStarts=0;$script:leaseRace='branch'
    function Set-RunStage($Stage){}
    function Test-Cancellation{}
    function Set-LocalAgentEnvironment($Info){}
    function Complete-UsageProbe($Probe){}
    function Test-ModelLeaseBlocked($LockDirectory,$Identity,[switch]$Local,$Except){$false}
    function Enter-Lock($Name){
        Require ($Name -ceq 'ollama-agent') 'Wrong local gate'
        if($script:leaseRace -ceq 'branch'){$script:liveBase=('e'*40)}
        elseif($script:leaseRace -ceq 'policy'){'{}'|Set-Content -LiteralPath $ConfigPath}
        elseif($script:leaseRace -ceq 'ci'){$script:ciChanged=$true}
        return [IO.MemoryStream]::new()
    }
    function Start-AuthorizedAgentProcess($Info,$Tree,$Config,$Authorization,[switch]$ProtectedAttempt){
        $script:nativeStarts++
        throw 'fixture intercepted native start'
    }
    $before=$script:readinessCalls
    $deferred=$false
    try{Invoke-CodexProcess $route.Settings 'fixture' 'workspace-write' $output $authorization $null $null implementation $route}
    catch{$deferred=(Test-ModelRouteDeferralError $_) -and [bool]$_.Exception.Data['IssuePilotPrelaunchModelRouteDeferral']}
    Require ($deferred -and $script:nativeStarts -eq 0 -and $script:readinessCalls -eq $before) 'Live branch race passed actual post-lease gate'
    $script:liveBase=$script:pr.baseRefOid;$script:leaseRace='none'
    $route.ReadinessAt=[datetime]::UtcNow
    Reject {Invoke-CodexProcess $route.Settings 'fixture' 'workspace-write' $output $authorization $null $null implementation $route}
    Require ($script:nativeStarts -eq 1 -and $script:readinessCalls -eq $before) 'Unchanged fresh route did not reach native boundary or repeated readiness'
    $route.ReadinessAt=[datetime]::UtcNow.AddSeconds(-10)
    Reject {Invoke-CodexProcess $route.Settings 'fixture' 'workspace-write' $output $authorization $null $null implementation $route}
    Require ($script:nativeStarts -eq 2 -and $script:readinessCalls -eq ($before+1)) 'Long wait did not refresh actual local readiness'
    $script:leaseRace='policy'
    $conflictRoute=Get-DispatcherModelRoute $modelRoutingPolicy conflict
    $conflictRoute|Add-Member NoteProperty ReadinessAt ([datetime]::UtcNow)
    $deferred=$false
    try{Invoke-CodexProcess $conflictRoute.Settings 'fixture' 'workspace-write' $output $authorization $null $null conflict $conflictRoute}
    catch{$deferred=(Test-ModelRouteDeferralError $_) -and [bool]$_.Exception.Data['IssuePilotPrelaunchModelRouteDeferral']}
    Require ($deferred -and $script:nativeStarts -eq 2) 'Removed live policy allowed queued conflict model at actual start'
    Write-Host 'Actual post-lease native start route races passed.'
    # Combined boundary: CI receipt invalidated while the local lease was
    # being acquired, with the routed model and exact correction still valid.
    $cfg|ConvertTo-Json -Depth 10|Set-Content -LiteralPath $ConfigPath
    $kind='repair-recover';$implementationResultHead=$null
    $repairRoute=Get-ModelImplementationSelection $modelRoutingPolicy $kind $repo $n $locks
    $repairRoute|Add-Member NoteProperty ReadinessAt ([datetime]::UtcNow)
    $ModelAdmissionJson=ConvertTo-ModelAdmission $repairRoute $repo $n
    $localModel=$repairRoute.Model
    $repairAdmissionIdentity='local-ci/'+('f'*64)
    $script:ciChanged=$false;$script:ciAdmissions=0;$script:ciHolds=0
    function Read-HybridRecord($Suffix){
        Require ($Suffix -ceq 'error-repair') 'Wrong receipt read'
        [pscustomobject]@{state='claimed'}
    }
    function Confirm-CiRepairAdmission($Receipt,$Current,[string]$ExpectedIdentity,[switch]$Claimed){
        Require ($Claimed -and $ExpectedIdentity -ceq $repairAdmissionIdentity) 'Actual start lost bound claimed CI identity'
        $script:ciAdmissions++
        if($script:ciChanged){$script:ciHolds++;return $false}
        return $true
    }
    $script:leaseRace='ci';$stopped=$false
    try{Invoke-CodexProcess $repairRoute.Settings 'fixture' 'workspace-write' $output $authorization $null $null repair $repairRoute}
    catch{$stopped=(Test-CiRepairAdmissionStopError $_) -and [bool]$_.Exception.Data['IssuePilotPrelaunchCiRepairStop']}
    Require ($stopped -and $script:ciAdmissions -eq 1 -and $script:ciHolds -eq 1 -and $script:nativeStarts -eq 2) 'Changed CI receipt passed combined actual-start gate'
    $script:leaseRace='branch';$script:ciChanged=$false;$deferred=$false
    try{Invoke-CodexProcess $repairRoute.Settings 'fixture' 'workspace-write' $output $authorization $null $null repair $repairRoute}
    catch{$deferred=Test-ModelRouteDeferralError $_}
    Require ($deferred -and $script:ciAdmissions -eq 1 -and $script:nativeStarts -eq 2) 'Route failure redundantly queried CI or launched'
    $script:leaseRace='none';$script:liveBase=$script:pr.baseRefOid
    $repairRoute.ReadinessAt=[datetime]::UtcNow
    Reject {Invoke-CodexProcess $repairRoute.Settings 'fixture' 'workspace-write' $output $authorization $null $null repair $repairRoute}
    Require ($script:ciAdmissions -eq 2 -and $script:ciHolds -eq 1 -and $script:nativeStarts -eq 3) 'Valid exact CI plus route did not reach authorized boundary'
    $implementationResultHead=$record.sha
    Confirm-RepairModelStart 'integration-verification'
    Require ($script:ciAdmissions -eq 2) 'Final verification redundantly checked consumed repair receipt'
    $kind='recover';$implementationResultHead=$null
    Write-Host 'Combined actual-start claimed CI receipt and model-route race regression passed.'
    # One same-task readiness retry; explicit config changes never retry old selection.
    $cfg|ConvertTo-Json -Depth 10|Set-Content -LiteralPath $ConfigPath
    $script:sleeps=0;$script:tries=0;$script:changeDuringWait=$false
    function Start-Sleep([int]$Seconds){
        Require ($Seconds -eq 5) 'Unexpected retry delay'
        $script:sleeps++
        if($script:changeDuringWait){'{}'|Set-Content -LiteralPath $ConfigPath}
    }
    $answer=Invoke-ModelRouteReadinessRetry $modelRoutingPolicy $ConfigPath $Provider {
        $script:tries++
        if($script:tries -eq 1){throw (New-ModelRouteDeferralError 'model-unavailable')}
        'same-task-complete'
    }
    Require ($answer -ceq 'same-task-complete' -and $script:tries -eq 2 -and $script:sleeps -eq 1) 'Bounded same-task readiness retry failed'
    $script:sleeps=0;$script:tries=0;$script:changeDuringWait=$true
    Reject {Invoke-ModelRouteReadinessRetry $modelRoutingPolicy $ConfigPath $Provider {$script:tries++;throw (New-ModelRouteDeferralError 'model-unavailable')}}
    Require ($script:sleeps -eq 1 -and $script:tries -eq 1) 'Owner policy change retried old selection'
    $cfg|ConvertTo-Json -Depth 10|Set-Content -LiteralPath $ConfigPath
    $script:sleeps=0;$script:tries=0
    Reject {Invoke-ModelRouteReadinessRetry $modelRoutingPolicy $ConfigPath $Provider {$script:tries++;throw (New-ModelRouteDeferralError)}}
    Require ($script:sleeps -eq 0 -and $script:tries -eq 1) 'Route change retried'
    Reject {Invoke-ModelRouteReadinessRetry $modelRoutingPolicy $ConfigPath $Provider {$script:tries++;throw 'genuine integration failure'}}
    Require ($script:sleeps -eq 0 -and $script:tries -eq 2) 'Real integration error retried'
    # Actual catch clauses: route deferral retains the candidate and never
    # records a terminal integration hold; genuine failures still do.
    function Import-CatchBlock($Path,$Needle){
        $t=$null;$e=$null;$a=[Management.Automation.Language.Parser]::ParseFile($Path,[ref]$t,[ref]$e)
        @($a.FindAll({param($x)$x -is [Management.Automation.Language.CatchClauseAst] -and $x.Extent.Text.Contains($Needle)},$true))
    }
    $mergeCatch=@(Import-CatchBlock "$root/merge-conflict.ps1" 'Merge conflict repair failed:')
    Require ($mergeCatch.Count -eq 1) 'Missing conflict catch'
    $workerCatches=@(Import-CatchBlock "$root/worker.ps1" 'Save-ModelIntegrationDeferredCheckpoint')
    Require ($workerCatches.Count -eq 2) 'Missing base/final integration catch'
    $checkpointPath=Join-Path $locks "$key.model-integration-deferred.json"
    $script:LogFile=Join-Path $runDir 'integration-fixture.log'
    $prepared=$true;$published=$false;$baseSha=$record.base;$worktree=$runDir;$stage='merge conflict Git integration'
    $script:holds=0;$script:holdCode=''
    $pr=$script:pr
    function Get-Issue($Number){[pscustomobject]@{number=$n;state='open';labels=@([pscustomobject]@{name='implement'})}}
    function Test-IntegrationIssue($Issue,$Labels,$Number){$true}
    function Test-SubmoduleInfrastructureError($Failure){$false}
    function Test-SelfMaintenanceIsolationError($Failure){$false}
    function Request-TechnicalHold($Code,$Message){$script:holds++;$script:holdCode=$Code}
    function Assert-GuardedCheckoutPopulation($Tree){Require ($Tree -ceq $runDir) 'Wrong retained tree'}
    function Invoke-GuardedCheckoutGit($Tree,$Arguments){Require ($Tree -ceq $runDir) 'Wrong retained tree';$record.sha}
    function Get-ExactMergeHead($Tree){$record.base}
    function Move-StateFileWithRetry($Source,$Destination){Move-Item -LiteralPath $Source -Destination $Destination -Force}
    $fixtureFailure=New-ModelRouteDeferralError
    $deferred=$false
    try{& ([scriptblock]::Create('try{throw $fixtureFailure} '+$mergeCatch[0].Extent.Text))}
    catch{$deferred=Test-ModelRouteDeferralError $_}
    Require ($deferred -and $script:holds -eq 0) 'Conflict route deferral became terminal hold'
    $checkpoint=Get-Content -LiteralPath $checkpointPath -Raw|ConvertFrom-Json
    Require ($checkpoint.candidate -ceq $record.sha -and $checkpoint.mergeHead -ceq $record.base -and $checkpoint.worktree -ceq $runDir) 'Retained exact checkpoint missing'
    Require ($null -eq (Get-JobKind (Get-Issue $n) $repo)) 'Deferred conflict became ordinary implementation'
    $fixtureFailure=[InvalidOperationException]::new('genuine integration failure')
    & ([scriptblock]::Create('try{throw $fixtureFailure} '+$mergeCatch[0].Extent.Text))
    Require ($script:holds -eq 1 -and $script:holdCode -ceq 'integration-stopped') 'Genuine conflict error no longer held'
    $script:verified=0
    function Get-VerifiedSubmoduleRoots($Tree,$Head){@()}
    $verifyMergeCandidate={param([switch]$StructuralOnly,[string[]]$VerifiedSubmoduleRoots);Require ([bool]$StructuralOnly) 'Unresolved merge not structurally guarded';$script:verified++}
    foreach($workerCatch in $workerCatches){
        $worktree=$runDir;$fixtureFailure=New-ModelRouteDeferralError;$stage='final base integration and verification'
        $deferred=$false
        try{& ([scriptblock]::Create('try{throw $fixtureFailure} '+$workerCatch.Extent.Text))}
        catch{$deferred=Test-ModelRouteDeferralError $_}
        Require $deferred 'Implementation integration catch converted route deferral'
    }
    Require ($script:verified -eq 2 -and $script:holds -eq 1) 'Integration route checkpoint lost structural verification'
    Write-Host 'Exact retained integration deferral, one bounded retry, and real failure disposition passed.'
    # Actual conflict entry uses only the routed wrapper readiness check;
    # legacy local repair retains its original separate check.
    $script:conflictReadiness=0;$script:conflictCalls=0
    $issue=[pscustomobject]@{title='synthetic issue';body='synthetic body'};$codingStandards='fixture standards'
    $selectedProvider='Ollama';$QueuedModelRoutingMode='local-only'
    function Assert-LocalSandboxReady{}
    function Assert-LocalModelReady($Name){$script:conflictReadiness++}
    function Test-UnresolvedLocalVerificationFailure($Path){$false}
    function Invoke-Codex($Settings,$PromptText,$Sandbox,$OutputFile,[string]$ModelRole){
        $script:conflictCalls++
        if($modelRoutingPolicy){
            $r=Get-DispatcherModelRoute $modelRoutingPolicy $ModelRole
            $null=Assert-SelectedModelRoute $r $selectedProvider {param($m) Assert-LocalModelReady $m}
        }
        'COMPLETE'|Set-Content -LiteralPath $OutputFile
    }
    $cfg.codex|Add-Member NoteProperty implementation ([pscustomobject]@{model=$null;reasoningEffort='low'})
    $result=Invoke-ConflictAgent @('fixture.txt')
    Require ($result.Outcome -ceq 'COMPLETE' -and $script:conflictReadiness -eq 1 -and $script:conflictCalls -eq 1) 'Routed conflict duplicated readiness'
    $legacyPolicy=$modelRoutingPolicy;$modelRoutingPolicy=$null;$QueuedModelRoutingMode='legacy'
    $result=Invoke-ConflictAgent @('fixture.txt')
    Require ($result.Outcome -ceq 'COMPLETE' -and $script:conflictReadiness -eq 2 -and $script:conflictCalls -eq 2) 'Legacy readiness lost'
    $hybridGuard=Import-AdmissionBlock "$root/hybrid-review.ps1" 'if ($selectedProvider -eq ''Ollama'' -and !(Get-Variable -Name modelRoutingPolicy'
    $modelRoutingPolicy=$legacyPolicy;$QueuedModelRoutingMode='local-only'
    & $hybridGuard
    Require ($script:conflictReadiness -eq 2) 'Routed preliminary review duplicated readiness'
    $modelRoutingPolicy=$null;$QueuedModelRoutingMode='legacy'
    & $hybridGuard
    Require ($script:conflictReadiness -eq 3) 'Legacy preliminary readiness lost'
    Write-Host 'Routed conflict/preliminary review readiness single-check regression passed.'
}finally{
    foreach($f in $correctionPath,$approvalPath,$deferralPath,$pausedPath,(Join-Path $runDir "$key.model-integration-deferred.json"),(Join-Path $runDir 'integration-fixture.log'),(Join-Path $runDir 'merge-conflict.txt'),(Join-Path $runDir 'config.json'),(Join-Path $runDir 'process-fixture.request.json'),(Join-Path $runDir 'process-fixture.jsonl'),(Join-Path $runDir 'process-fixture.stderr')){if(Test-Path -LiteralPath $f){Remove-Item -LiteralPath $f}}
    Remove-Item -LiteralPath $runDir
}

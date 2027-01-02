#requires -Version 7.0
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. "$PSScriptRoot/../technical-hold.ps1"
. "$PSScriptRoot/../issue-execution.ps1"
. "$PSScriptRoot/../issue-execution-dispatch.ps1"
$root=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-technical-hold-'+[guid]::NewGuid().ToString('N'))
$locks=Join-Path $root 'locks';$null=New-Item -ItemType Directory -Path $locks
$labels=[pscustomobject]@{implement='implement';inProgress='in-progress';review='agent-review';approved='agent-approved';changes='changes-requested';error='agent-error';human='human-review';technical='technical-hold'}
$repo='fixture/project';$issue=4;$head='a'*40;$base='b'*40;$depHead='c'*40;$actor=New-IssueExecutionActorId
$script:dependencyState='OPEN';$script:dependencyHead=$depHead;$script:labelChanges=0;$script:liveHead=$head;$script:liveBase=$base
$script:issueLabel='technical-hold'
function Move-StateFileWithRetry($Source,$Destination){[IO.File]::Move($Source,$Destination,$true)}
function Get-Key($Repository,$Number){$Repository.ToLowerInvariant().Replace('/','!')+"!$Number"}
function Enter-Lock($Key){try{[IO.File]::Open((Join-Path $locks "$Key.lock"),'OpenOrCreate','ReadWrite','None')}catch [IO.IOException]{}}
function Test-RecordedProcess($Path){$false}
function Get-IssuePriority($Names){'normal'}
function Test-Blocked($Item,$Repository){$false}
function Test-IntegrationPR($Pull,$Expected,$Repository,$Number){$true}
function Get-OpenPR($Repository,$Number){[pscustomobject]@{number=9;headRefOid=$script:liveHead;baseRefOid=$script:liveBase;headRefName='readypilot/issue-4';baseRefName='main'}}
function Get-LiveBranchCommit($Repository,$Branch){if($Branch -ceq 'main'){$script:liveBase}else{$script:liveHead}}
function Invoke-Checked($File,$Arguments){
    if($File -cne 'gh'){throw 'Unexpected fixture command'}
    if($Arguments[0] -ceq 'api' -and $Arguments[1] -like '*/labels?*'){return 'technical-hold'}
    if($Arguments[0] -ceq 'api'){return (ConvertTo-Json -InputObject @{state='open';number=$issue;labels=@(@{name=$script:issueLabel})} -Depth 4 -Compress)}
    if($Arguments[0] -ceq 'pr'){
        return (ConvertTo-Json -InputObject @{number=5;url='https://github.com/fixture/dependency/pull/5';state=$script:dependencyState;headRefOid=$script:dependencyHead} -Compress)
    }
    if($Arguments[0] -ceq 'issue' -and $Arguments[1] -ceq 'edit'){
        if('--remove-label' -cnotin $Arguments -or 'technical-hold' -cnotin $Arguments -or 'agent-review' -cnotin $Arguments){throw 'Unexpected label change'}
        $script:issueLabel=$Arguments[[Array]::IndexOf($Arguments,'--add-label')+1];$script:labelChanges++;return ''
    }
    throw 'Unexpected fixture GitHub call'
}
function Assert-Rejected([scriptblock]$Action){$caught=$false;try{& $Action|Out-Null}catch{$caught=$true};if(!$caught){throw 'Expected rejection'}}
# Use actual discovery and worker decision classifier function bodies without
# loading the live dispatcher or creating any real labels/claims.
foreach($spec in @(@{file='common.ps1';name='Get-JobKind'},@{file='worker.ps1';name='Request-OwnerDecisionOrTechnicalHold'},@{file='merge-conflict.ps1';name='Request-ConflictReviewDisposition'})){
    $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path "$PSScriptRoot/.." $spec.file),[ref]$null,[ref]$null)
    $node=$ast.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $spec.name},$true)
    . ([scriptblock]::Create($node.Extent.Text))
}
$script:humanCount=0;$script:technicalCount=0
function Request-Human($Reason){$script:humanCount++}
function Request-TechnicalHold($Code,$Reason){$script:technicalCount++}
try{
    Request-OwnerDecisionOrTechnicalHold 'Missing verification evidence' 'verification-unavailable' 'Fixture technical reason'
    Request-OwnerDecisionOrTechnicalHold 'OWNER_DECISION: Which API contract do you prefer?' 'verification-unavailable' 'Fixture technical reason'
    Request-OwnerDecisionOrTechnicalHold "OWNER_DECISION: Which API?`nOWNER_DECISION: Which version?" 'verification-unavailable' 'Fixture technical reason'
    Request-OwnerDecisionOrTechnicalHold ('OWNER_DECISION: Which API?'+[Environment]::NewLine+'OWNER_DECISION malformed') 'verification-unavailable' 'Fixture technical reason'
    if($script:humanCount -ne 1 -or $script:technicalCount -ne 3){throw 'Owner decision classification incorrect'}
    # Real conflict disposition helper filters private report data before the
    # shared owner classifier. Blank and technical REVIEW must not ask owner.
    Request-ConflictReviewDisposition '' 'https://example.invalid/pr/1'
    Request-ConflictReviewDisposition 'Verification unavailable.' 'https://example.invalid/pr/1'
    Request-ConflictReviewDisposition 'OWNER_DECISION: Which API is intended?' 'https://example.invalid/pr/1'
    if($script:humanCount -ne 2 -or $script:technicalCount -ne 5){throw 'Conflict REVIEW classification incorrect'}
    $attempt=Open-IssueExecutionAttempt $root $repo $issue review normal $actor $head $base
    $dependency=[pscustomobject]@{repository='fixture/dependency';pull=5;head=$depHead}
    $hold=New-IssueTechnicalHold $repo $issue $attempt.context 'dependency-pr-pending' 'Exact dependency PR must merge.' 'review' 'fixture!run-1' $dependency
    $null=Write-IssueTechnicalHold $locks $hold
    $saved=Read-IssueTechnicalHold $locks $repo $issue
    if(!(Test-IssueTechnicalHoldTask $saved $attempt.context)){throw 'Exact held task not persisted'}
    $remote=[pscustomobject]@{state='open';number=$issue;labels=@([pscustomobject]@{name='implement'})}
    if(Get-JobKind $remote $repo){throw 'Stale implementation label bypassed hold'}
    # Old claim is not stolen even after dependency becomes merged.
    $script:dependencyState='MERGED'
    if(Try-ReleaseIssueTechnicalHold $repo $issue $locks $root $labels @('fixture')){throw 'Active claim stolen'}
    if($script:labelChanges){throw 'Remote label changed while claimed'}
    $closed=Close-IssueExecutionAttempt $root $attempt deferred technical
    if($closed.claim -or (Get-IssueExecutionTask $closed $attempt.context.task).status -cne 'deferred'){throw 'Held task not deferred'}
    $script:dependencyState='OPEN'
    if(Try-ReleaseIssueTechnicalHold $repo $issue $locks $root $labels @('fixture')){throw 'Unmerged dependency released'}
    $script:dependencyState='MERGED';$script:dependencyHead='d'*40
    if(Try-ReleaseIssueTechnicalHold $repo $issue $locks $root $labels @('fixture')){throw 'Wrong dependency head released'}
    $script:dependencyHead=$depHead;$script:liveBase='e'*40
    if(Try-ReleaseIssueTechnicalHold $repo $issue $locks $root $labels @('fixture')){throw 'Changed candidate base released'}
    $script:liveBase=$base
    $safety=Join-Path $locks ((Get-Key $repo $issue)+'.isolation-hold')
    Set-Content -LiteralPath $safety 'retained'
    if(Try-ReleaseIssueTechnicalHold $repo $issue $locks $root $labels @('fixture')){throw 'Safety hold bypassed'}
    if(!(Test-Path -LiteralPath $safety)){throw 'Safety hold removed'}
    Remove-Item -LiteralPath $safety
    $resumed=Try-ReleaseIssueTechnicalHold $repo $issue $locks $root $labels @('fixture')
    if(!$resumed -or $script:labelChanges -ne 1 -or (Read-IssueTechnicalHold $locks $repo $issue)){throw 'Satisfied dependency did not clear exact technical hold'}
    # Joint regression: dependency reconciliation is deterministic and may
    # release its exact hold while low quota still forbids starting review.
    & {
        . "$PSScriptRoot/../quota-guard.ps1"
        $cfg=[pscustomobject]@{codex=[pscustomobject]@{executable='fixture';profile=$null}}
        $source=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../common.ps1",[ref]$null,[ref]$null)
        foreach($name in 'Get-BlockingUsagePause','New-UsagePauseError','Test-UsagePauseError','Reserve-UsageProbe','Test-JobUsesPaidModel','Get-StartDeferral','Test-JobCapacity','Get-WorkflowPool','Test-ImplementationKind','Test-CloudTriageKind','Get-IssuePriorityRank'){
            $node=$source.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $name},$true)
            . ([scriptblock]::Create($node.Extent.Text))
        }
        function Enter-UsageLock {return [IO.MemoryStream]::new()}
        function Read-UsagePause {return $null}
        function Test-UsagePause($Record){return $false}
        function Get-QuotaContext($Config){[pscustomobject]@{scope='joint-fixture';executable='fixture';home='fixture';profile=''}}
        function Read-CodexQuota($Config,$Context){
            $now=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            $bucket=[pscustomobject]@{limitId='codex';primary=[pscustomobject]@{usedPercent=95;windowDurationMins=300;resetsAt=$now+300};secondary=[pscustomobject]@{usedPercent=20;windowDurationMins=10080;resetsAt=$now+600}}
            @{observedAt=$now;response=[pscustomobject]@{accountId='fixture';ordinaryUsageAllowed=$true;rateLimits=$bucket}}
        }
        function Get-TrackedPR($Repository,$Number){[pscustomobject]@{number=9;state='OPEN';headRefOid=$head;baseRefOid=$base}}
        function Get-OpenPR($Repository,$Number){Get-TrackedPR $Repository $Number}
        function Test-ManagedIntegrationCandidate {return $false}
        function Read-CiReviewApproval($Key){if($Key -eq (Get-Key $repo 8)){return @{head=$head;base=$base}}}
        function Test-CiReviewApproval($CodeApproval,$Pull){return ($CodeApproval -and $CodeApproval.head -ceq $Pull.headRefOid -and $CodeApproval.base -ceq $Pull.baseRefOid)}
        $AllowAutoMerge=$true
        $quotaHold=Get-BlockingUsagePause
        if(!$quotaHold -or $quotaHold.reason -cne 'headroom'){throw 'Joint fixture missing proactive quota hold'}
        $reviewKind=Get-JobKind $resumed $repo
        if($reviewKind -cne 'review'){throw "Exact released review is not discoverable: $reviewKind"}
        $deferredReview=Get-StartDeferral ([pscustomobject]@{Kind=$reviewKind;Priority='normal'}) @() 'Codex' 5 3 $true $false
        if($deferredReview -cne 'Codex quota paused'){throw 'Released exact review bypassed quota standby'}
        $denied=$false;try{$null=Reserve-UsageProbe}catch{$denied=Test-UsagePauseError $_}
        if(!$denied){throw 'Paid start bypassed quota standby'}
        $ciIssue=[pscustomobject]@{state='open';number=8;labels=@([pscustomobject]@{name='agent-approved'})}
        $ciKind=Get-JobKind $ciIssue $repo
        if($ciKind -cne 'ci-gate' -or (Get-StartDeferral ([pscustomobject]@{Kind=$ciKind;Priority='normal'}) (@('implement','review','triage','repair','merge-conflict') | ForEach-Object {[pscustomobject]@{Kind=$_;Priority='normal'}}) 'Codex' 5 3 $true $false)){throw 'Deterministic CI gate blocked by quota/capacity'}
        $unchanged=Read-IssueExecutionState $root $repo $issue
        if($unchanged.claim -or (Get-IssueExecutionTask $unchanged $attempt.context.task).status -cne 'deferred' -or $script:humanCount -ne 2 -or $script:technicalCount -ne 5){throw 'Quota standby changed deferred task, claimed it, or manufactured human review'}
        'PASS: technical dependency release and quota standby coexist; no paid launch, same deferred task, no human request, deterministic CI remains eligible.'
    }
    $again=Open-IssueExecutionAttempt $root $repo $issue review normal (New-IssueExecutionActorId) $head $base
    if($again.context.task -cne $attempt.context.task){throw 'Technical recovery created a different task'}
    $manual=New-IssueTechnicalHold $repo $issue $again.context 'verification-infrastructure' 'Fixture verification unavailable.' 'verification' 'fixture!run-2'
    $null=Write-IssueTechnicalHold $locks $manual
    $released=Repair-IssueExecutionOwnedClaim $root (Read-IssueExecutionState $root $repo $issue) $again.actor
    if($released.claim -or (Get-IssueExecutionTask $released $again.context.task).status -cne 'deferred' -or
        @($released.events|Where-Object kind -ceq 'technical-deferred').Count){throw 'Interrupted held claim consumed retry or changed task'}
    if(Try-ReleaseIssueTechnicalHold $repo $issue $locks $root $labels @('fixture')){throw 'Manual diagnosis auto-released'}
    $path=Get-IssueTechnicalHoldPath $locks $repo $issue
    Set-Content -LiteralPath $path '{"version":1,"version":2}'
    Assert-Rejected {Read-IssueTechnicalHold $locks $repo $issue}
    if(Get-JobKind $remote $repo){throw 'Malformed hold bypassed discovery'}
    # Exhaust the real bounded interruption retry, then project its terminal
    # technical state to the new label after the claim has been released.
    $issue=5;$script:issueLabel='agent-review'
    $first=Open-IssueExecutionAttempt $root $repo $issue review normal (New-IssueExecutionActorId) $head $base
    $null=Close-IssueExecutionAttempt $root $first interrupted review
    $second=Open-IssueExecutionAttempt $root $repo $issue review normal (New-IssueExecutionActorId) $head $base
    $closed=Close-IssueExecutionAttempt $root $second interrupted review
    $terminal=Get-IssueExecutionTask $closed $second.context.task
    Publish-ExhaustedTechnicalHold $repo $issue $locks $root $terminal $labels 'fixture-exhaustion'
    $exhausted=Read-IssueTechnicalHold $locks $repo $issue
    if(!$exhausted -or $exhausted.code -cne 'technical-retry-exhausted' -or $script:issueLabel -cne 'technical-hold' -or
        $terminal.task -cne $first.context.task -or $terminal.status -cne 'technical-blocked'){throw 'Terminal retry was not labelled/retained'}
    # Real worker function: local marker must exist even when remote label
    # update fails, and no second model is thereby authorized.
    & {
        $n=6;$runDir=Join-Path $root 'fixture-worker';$null=New-Item -ItemType Directory -Path $runDir
        $stage='verification';$executionTask=$null
        $workerAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path "$PSScriptRoot/.." 'worker.ps1'),[ref]$null,[ref]$null)
        $fn=$workerAst.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Request-TechnicalHold'},$true)
        . ([scriptblock]::Create($fn.Extent.Text))
        function Set-IssueStatus($Label,$Color){
            if($Label -cne 'technical-hold' -or !(Read-IssueTechnicalHold $locks $repo $n)){throw 'Missing durable hold before remote label'}
            throw 'Fixture remote update failed'
        }
        Assert-Rejected {Request-TechnicalHold 'verification-unavailable' 'Exact fixture verification failed.'}
        if(!(Test-Path -LiteralPath (Join-Path $runDir 'technical-hold')) -or !(Read-IssueTechnicalHold $locks $repo $n)){throw 'Remote update failure lost local hold'}
    }
    # Production operator enrollment function: start with an ordinary
    # technical diagnosis, then register a precise verified dependency under
    # the existing issue lock. Neither claim nor label is changed at enrollment.
    $issue=7;$script:issueLabel='technical-hold';$script:dependencyState='OPEN'
    $pending=Open-IssueExecutionAttempt $root $repo $issue review normal (New-IssueExecutionActorId) $head $base
    $ordinary=New-IssueTechnicalHold $repo $issue $pending.context 'review-inconclusive' 'Await the prerequisite pull request.' 'review' 'fixture-enrollment'
    $null=Write-IssueTechnicalHold $locks $ordinary
    Assert-Rejected {Register-IssueTechnicalDependency $repo $issue $pending.context.task $dependency $locks $root $labels @('fixture')}
    $null=Close-IssueExecutionAttempt $root $pending deferred technical
    $script:dependencyHead='d'*40
    Assert-Rejected {Register-IssueTechnicalDependency $repo $issue $pending.context.task $dependency $locks $root $labels @('fixture')}
    if((Read-IssueTechnicalHold $locks $repo $issue).trigger -cne 'technical-diagnosis'){throw 'Failed enrollment changed retained hold'}
    $script:dependencyHead=$depHead
    $safety=Join-Path $locks ((Get-Key $repo $issue)+'.integration-hold')
    Set-Content -LiteralPath $safety 'retained'
    Assert-Rejected {Register-IssueTechnicalDependency $repo $issue $pending.context.task $dependency $locks $root $labels @('fixture')}
    Remove-Item -LiteralPath $safety
    $count=$script:labelChanges
    $enrolled=Register-IssueTechnicalDependency $repo $issue $pending.context.task $dependency $locks $root $labels @('fixture')
    if($enrolled.trigger -cne 'exact-dependency-pr-merged' -or $enrolled.task -cne $pending.context.task -or $script:labelChanges -ne $count){throw 'Enrollment changed claim/label/task or did not persist trigger'}
    if(Try-ReleaseIssueTechnicalHold $repo $issue $locks $root $labels @('fixture')){throw 'Enrolled OPEN dependency released'}
    $script:dependencyState='MERGED'
    if(!(Try-ReleaseIssueTechnicalHold $repo $issue $locks $root $labels @('fixture'))){throw 'Enrolled dependency did not release'}
    $resumed=Open-IssueExecutionAttempt $root $repo $issue review normal (New-IssueExecutionActorId) $head $base
    if($resumed.context.task -cne $pending.context.task -or $script:labelChanges -ne ($count+1)){throw 'Enrolled dependency recovery did not resume exact task'}
    Write-Host 'Technical hold: explicit owner decision, unresolved hold, exact dependency recovery, retained safety/claim and same task tests passed.'
}finally{
    $resolved=[IO.Path]::GetFullPath($root);$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -match '^issuepilot-technical-hold-[a-f0-9]{32}$'){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

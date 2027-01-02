. (Join-Path $PSScriptRoot '../technical-hold.ps1')
. (Join-Path $PSScriptRoot '../capacity-lease.ps1')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Load scheduling functions without starting a dispatcher or loading live config.
$sources = @{
    'common.ps1' = @('Assert-Repository','Get-Key','Get-IssuePriority','Get-PhaseRank','Get-IssuePriorityRank','Sort-IssueQueue',
        'Test-JobMode','Test-ImplementationKind','Test-CloudTriageKind','Test-JobCapacity',
        'Test-JobUsesPaidModel','Test-PendingPaidRecovery','Get-StartDeferral','Get-WorkflowPool','Get-GlobalWorkflowCapacity','Get-GlobalWorkflowDeferral','Get-AvailableWorkflowSlot','Enter-Lock')
    'issue-execution.ps1' = @('Get-DispatcherGoalHash')
    'implement.ps1' = @('Find-FollowOnIssues','Get-Queue','Get-PostMergeRescanPlan','Select-DispatchableCandidates')
}
foreach ($source in $sources.Keys) {
    $ast = [Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../$source",[ref]$null,[ref]$null)
    foreach ($name in $sources[$source]) {
        $definition = $ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
        . ([scriptblock]::Create($definition.Extent.Text))
    }
}

function New-Issue([string]$Repository,[int]$Number,[string]$Kind,[string[]]$Labels=@(),[int]$Day=1) {
    [pscustomobject]@{
        repository_url="https://api.github.com/repos/$Repository"; number=$Number; title="Fixture $Number"; body="Goal $Number"
        labels=@($Labels | ForEach-Object { [pscustomobject]@{name=$_} })
        created_at=[datetime]::new(2026,1,$Day); fixtureKind=$Kind
    }
}
$issues = @(
    New-Issue 'fixture/alpha' 12 'review'
    New-Issue 'fixture/alpha' 4 'implement'
    New-Issue 'fixture/beta' 2 'review' @(' PRIORITY-HIGH ','priority-high')
    New-Issue 'fixture/beta' 8 'implement' @('priority-high')
    New-Issue 'fixture/beta' 3 'triage' @('priority-low','verification-warning')
    New-Issue 'fixture/alpha' 5 'repair' @('review-followup','priority-low')
    New-Issue 'fixture/alpha' 6 'triage' @('priority-high')
    New-Issue 'fixture/beta' 7 'recover' @('priority-low','priority-high')
    New-Issue 'fixture/alpha' 9 'review' @('priority-high')
    New-Issue 'fixture/alpha' 10 'review'
    New-Issue 'fixture/alpha' 11 'review' @() 2
    New-Issue 'fixture/beta' 13 'review'
    New-Issue 'fixture/alpha' 14 'recover'
    New-Issue 'fixture/beta' 15 'merge-conflict'
    New-Issue 'outside/project' 1 'implement' @('priority-high')
)
function Find-Issues { $issues + $issues[0] }
function Get-JobKind($Item,$Name) { if($script:invalidMarkerIssue -eq $Item.number){throw 'Recorded process liveness could not be verified.'}; $Item.fixtureKind }
function Test-Blocked($Item,$Name) { return $Item.number -eq 6 }
function Test-IssueClaimed($Key,$LockDirectory) { return $Key -eq 'fixture!alpha!9' }
function Invoke-Checked($File,$Arguments) {
    if ($File -ne 'gh' -or ($Arguments -join ' ') -ne 'api repos/fixture/beta/issues/8') { throw 'Unexpected lookup' }
    New-Issue 'fixture/beta' 8 'review' @('priority-high') | ConvertTo-Json -Depth 4
}

$DryRun = $true
$selectedProvider = 'Codex'
$allowCloudFallback = $false
$Mode = 'Pipeline'
$AllowErrorTriage = $true
$Repo = ''
$allowedRepos=@()
$cfg = @{owners=@('fixture')}
$labels=@{technical='technical-hold'}
$locks = 'unused'
$active = @{}
$script:invalidMarkerIssue=0
$script:failed=0
$candidates = @(Get-Queue)
$ordered = @(Sort-IssueQueue @($candidates | Where-Object { !$_.Reason }))
if (($ordered.Number -join ',') -ne '2,8,15,10,12,13,11,4,14,3,5') { throw "Wrong cross-repository order: $($ordered.Number -join ',')" }
$script:invalidMarkerIssue=12
$beforeFailures=$script:failed
$quarantined=@(Get-Queue 3>&1)
$eligible=@($quarantined|Where-Object {$_ -isnot [Management.Automation.WarningRecord] -and !$_.Reason})
if(12 -in $eligible.Number -or 4 -notin $eligible.Number -or 8 -notin $eligible.Number -or $script:failed -ne $beforeFailures+1){throw 'Ambiguous marker prevented unrelated issue discovery or was scheduled despite uncertainty'}
$script:invalidMarkerIssue=0
$finished = $ordered | Where-Object Number -eq 8
$fresh = Get-Queue @($finished) | Where-Object Number -eq 8
if ($fresh.Kind -ne 'review' -or $fresh.Priority -ne 'high') { throw 'Search lag overrode the fresh follow-on phase' }
foreach ($expected in @(
    @{Number=6; Priority='high'; Reason='open dependencies'},
    @{Number=7; Priority='conflict'; Reason='conflicting priority-high and priority-low labels'},
    @{Number=9; Priority='high'; Reason='already claimed'}
)) {
    $candidate = $candidates | Where-Object Number -eq $expected.Number
    if ($candidate.Priority -ne $expected.Priority -or $candidate.Reason -ne $expected.Reason -or ($expected.Number -eq 9 -and $candidate.Kind -ne 'review')) {
        throw "Missing deferral for issue $($expected.Number)"
    }
}
$Repo = 'fixture/alpha'
$allowedRepos=@('fixture/alpha')
$scoped = @(Sort-IssueQueue @(Get-Queue | Where-Object { !$_.Reason }))
if (($scoped.Number -join ',') -ne '10,12,11,4,14,5') { throw 'Wrong single-repository order' }
$Repo = ''
$allowedRepos=@()
$Mode = 'Review'
$reviews = @(Sort-IssueQueue @(Get-Queue | Where-Object { !$_.Reason }))
if (($reviews.Number -join ',') -ne '2,10,12,13,11') { throw 'Review mode admitted other phases' }

$high = $ordered | Where-Object Number -eq 8
$normal = $ordered | Where-Object Number -eq 10
$low = $ordered | Where-Object Number -eq 3
$working = @([pscustomobject]@{Kind='implement';Priority='normal'})
if ((Get-StartDeferral $high $working Codex 1 1 $false $false) -ne 'capacity occupied' -or
    (Get-StartDeferral $normal $working Codex 2 1 $false $true) -or
    (Get-StartDeferral $low $working Codex 2 1 $false $true) -ne 'higher-priority work waiting for capacity' -or
    (Get-StartDeferral $high @() Codex 2 1 $false $false)) {
    throw 'Unavailable high-priority work should defer low paid work while leaving compatible normal slots usable'
}
$triage = @([pscustomobject]@{Kind='triage';Priority='normal'})
if ((Get-StartDeferral $high $triage Codex 2 1 $false $false) -or
    (Get-StartDeferral ($ordered | Where-Object Number -eq 4) $triage Codex 2 1 $false $false) -ne 'same-priority diagnosis active') {
    throw 'Diagnosis delayed higher-priority work or lost its existing preference at equal priority'
}
$highTriage = @([pscustomobject]@{Kind='triage';Priority='high'})
$normalImplementation = $ordered | Where-Object Number -eq 4
$highDeferral = Get-StartDeferral $high $highTriage Codex 2 1 $false $false
if ($highDeferral -ne 'same-priority diagnosis active' -or
    (Get-StartDeferral $normalImplementation $highTriage Codex 2 1 $false $true $false $high.Priority) -ne 'higher-priority implementation waiting for diagnosis' -or
    (Get-StartDeferral $normal $highTriage Codex 3 1 $false $true $false $high.Priority) -or
    (Get-StartDeferral $normal $highTriage Ollama 2 1 $false $true $false $high.Priority) -ne 'higher-priority implementation waiting for diagnosis' -or
    (Get-StartDeferral $normalImplementation $highTriage Codex 2 1 $false $false) -or
    (Get-StartDeferral $high @() Codex 2 1 $false $false)) {
    throw 'Diagnosis must reserve the implementation slot for eligible higher-priority work while leaving independent slots usable'
}
$gate = [pscustomobject]@{Kind='ci-gate';Priority='low'}
$localFollowup = [pscustomobject]@{Kind='implement';Priority='low'}
if ((Get-StartDeferral $localFollowup @() Ollama 1 1 $false $true) -or
    (Get-StartDeferral $localFollowup @() Ollama 1 1 $false $true $true) -ne 'higher-priority work waiting for capacity') {
    throw 'Low-priority local work should wait only if it can use paid fallback'
}
if ((Get-StartDeferral $high @() Codex 2 1 $true $false) -ne 'Codex quota paused' -or
    (Get-StartDeferral $gate @() Codex 2 1 $true $true) -or
    (Get-StartDeferral $high @() Ollama 1 1 $true $false)) {
    throw 'Quota deferral affected model-free maintenance or local work'
}
$highReview = $ordered | Where-Object Number -eq 2
foreach ($paidKind in 'review','cloud-review','triage') {
    $paidCandidate = [pscustomobject]@{Kind=$paidKind;Priority='high'}
    if ((Get-StartDeferral $paidCandidate @() Ollama 1 1 $true $false) -ne 'Codex quota paused' -or
        (Get-StartDeferral $paidCandidate @() Ollama 1 1 $false $false)) {
        throw "Mixed-provider pause or recovery failed for $paidKind"
    }
}
$mixedOrder = @(Sort-IssueQueue @($normalImplementation,$highReview))
$duringPause = @($mixedOrder | Where-Object { !(Get-StartDeferral $_ @() Ollama 1 1 $true $false) })
$afterPause = @($mixedOrder | Where-Object { !(Get-StartDeferral $_ @() Ollama 1 1 $false $false) })
if (($duringPause.Number -join ',') -ne '4' -or ($afterPause.Number -join ',') -ne '2,4' -or
    (Get-StartDeferral $highReview @($normalImplementation) Ollama 1 1 $false $false) -ne 'capacity occupied') {
    throw 'Paid review must yield to local work while paused and regain priority after recovery without preempting active work'
}
# Reserve the shared slot only when a lower-priority review would consume the last one.
if ((Get-StartDeferral $normal $highTriage Codex 2 1 $false $true $false 'high') -ne 'higher-priority implementation waiting for diagnosis' -or
    (Get-StartDeferral $normal @($highTriage + @([pscustomobject]@{Kind='review';Priority='normal'})) Codex 3 1 $false $true $false 'high') -ne 'higher-priority implementation waiting for diagnosis' -or
    (Get-StartDeferral $normal @($highTriage + @([pscustomobject]@{Kind='review';Priority='normal'})) Codex 4 1 $false $true $false 'high')) {
    throw 'Shared review capacity consumed the final slot reserved for high-priority implementation'
}
$fixtureDir=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-priority-recovery-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory $fixtureDir
try {
    # Simulate another dispatcher holding the machine-wide implementation slot.
    # The worker must immediately return unstarted; newly discovered high
    # priority work wins the next selection, not the previous waiting worker.
    $locks=$fixtureDir
    $held=[IO.File]::Open((Join-Path $locks 'ai-agent-1.lock'),'OpenOrCreate','ReadWrite','None')
    try {
        $watch=[Diagnostics.Stopwatch]::StartNew()
        if(Get-AvailableWorkflowSlot 'implement' 1){throw 'Capacity-busy work acquired a slot'}
        if($watch.Elapsed.TotalSeconds -gt 2){throw 'Capacity-busy worker waited instead of returning'}
        # Use actual lock observation, not the earlier issue-claim mock.
        $ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../common.ps1",[ref]$null,[ref]$null)
        $definition=$ast.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-IssueClaimed'},$true)
        . ([scriptblock]::Create($definition.Extent.Text))
        if((Get-GlobalWorkflowDeferral 'implement' 1 $locks) -cne 'machine-wide agent capacity occupied'){throw 'External capacity was not observed'}
        $newHigh=New-Issue 'fixture/beta' 99 'implement' @('priority-high')
        $newCandidate=[pscustomobject]@{Key='fixture!beta!99';Repo='fixture/beta';Number=99;Kind='implement';Priority='high';Created=$newHigh.created_at}
        $pendingLow=[pscustomobject]@{Key='fixture!alpha!4';Repo='fixture/alpha';Number=4;Kind='implement';Priority='low';Created=[datetime]::new(2026,1,1)}
    }finally{$held.Dispose()}
    $next=@(Sort-IssueQueue @($pendingLow,$newCandidate))
    if($next[0].Number -ne 99 -or (Get-GlobalWorkflowDeferral $next[0].Kind 1 $locks)){throw 'New high-priority work did not regain first free slot'}
    $chosen=Get-AvailableWorkflowSlot $next[0].Kind 1
    if(!$chosen){throw 'Free capacity was not available to new high-priority work'}
    $chosen.Dispose()
    $triage1=Enter-Lock 'ai-agent-1'
    $triage2=Enter-Lock 'ai-agent-2'
    try {
        if((Get-GlobalWorkflowCapacity 'agent' 3 $locks) -ne 1){throw 'Partial external occupancy ignored'}
        $slot=Get-AvailableWorkflowSlot 'cloud-review' 3
        if(!$slot){throw 'Last shared slot not available'}
        try {if((Get-GlobalWorkflowCapacity 'agent' 3 $locks) -ne 0){throw 'Last shared slot double counted'}}finally{$slot.Dispose()}
    }finally{$triage1.Dispose();$triage2.Dispose()}
    $recoveryKey='fixture!alpha!1'
    'pending'|Set-Content (Join-Path $fixtureDir "$recoveryKey.cloud-fallback")
    $paidRecovery=Test-PendingPaidRecovery 'recover' 'Ollama' $true $fixtureDir $recoveryKey
    $paidCandidate=[pscustomobject]@{Kind='recover';Priority='high';PendingCloudFallback=$paidRecovery}
    if (!$paidRecovery -or (Get-StartDeferral $paidCandidate @() Ollama 1 1 $true $false) -ne 'Codex quota paused' -or
        (Get-StartDeferral $paidCandidate @() Ollama 1 1 $false $false) -or
        (Test-PendingPaidRecovery 'recover' 'Ollama' $false $fixtureDir $recoveryKey) -or
        (Test-PendingPaidRecovery 'implement' 'Ollama' $true $fixtureDir $recoveryKey)) {
        throw 'Queued paid recovery was not deferred correctly'
    }
    '{"state":"pending"}'|Set-Content (Join-Path $fixtureDir "$recoveryKey.correction.json")
    if (Test-PendingPaidRecovery 'recover' 'Ollama' $true $fixtureDir $recoveryKey) {throw 'Local correction was misclassified as paid recovery'}
} finally {
    Remove-Item -LiteralPath (Join-Path $fixtureDir "$recoveryKey.cloud-fallback"),(Join-Path $fixtureDir "$recoveryKey.correction.json") -ErrorAction SilentlyContinue
    foreach($slot in 1..5){
        foreach($suffix in 'lock','lease.json','lease.json.lock'){
            $path=Join-Path $fixtureDir "ai-agent-$slot.$suffix"
            if(Test-Path -LiteralPath $path){Remove-Item -LiteralPath $path}
        }
    }
    Remove-Item -LiteralPath $fixtureDir -ErrorAction SilentlyContinue
}
'PASS: issue priority across scopes and phases, scheduler gates, capacity and quota deferrals'

# Real dispatcher loop with only external issue/model boundaries replaced.
$fixtureRoot=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-priority-dispatcher-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory $fixtureRoot


try {
    $fixtureScripts=(New-Item -ItemType Directory "$fixtureRoot/scripts").FullName
    Copy-Item "$PSScriptRoot/../*.ps1","$PSScriptRoot/../coding-standards.json" $fixtureScripts
    $commonFile="$fixtureScripts/common.ps1"
    $commonText=Get-Content -LiteralPath $commonFile -Raw
    $appData='([Environment]::GetFolderPath(''LocalApplicationData''))'
    if(!$commonText.Contains($appData)){throw 'Unable to isolate fixture locks'}
    $commonText.Replace($appData,'(Join-Path (Split-Path -Parent $PSScriptRoot) appdata)')|Set-Content -LiteralPath $commonFile
    @'
function Assert-LocalSandboxReady { param([switch]$IncludeCodex) }
function Get-BlockingUsagePause {
    $dir=(Split-Path -Parent $PSScriptRoot)
    if(Test-Path (Join-Path $dir 'post-merge-quota')){
        return @{resumeAt=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()+60;probe=$false}
    }
    if((Test-Path (Join-Path $dir 'quota-fixture')) -and !(Test-Path (Join-Path $dir 'quota-resumed'))){
        return @{resumeAt=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()+60;probe=$false}
    }
    return $null
}
function Start-Sleep([int]$Milliseconds) {
    $dir=(Split-Path -Parent $PSScriptRoot)
    if(Test-Path (Join-Path $dir 'post-merge-quota')){
        if((Test-Path (Join-Path $dir 'done-83')) -and $active.Count -eq 0){throw 'Fixture post-merge quota scan completed'}
        if([datetime]::UtcNow -gt [datetime]::Parse((Get-Content -LiteralPath (Join-Path $dir 'post-merge-quota')))){throw 'Post-merge quota scan exceeded bounded wait'}
    }
    if((Test-Path (Join-Path $dir 'quota-fixture')) -and !(Test-Path (Join-Path $dir 'quota-resumed'))){
        'yes'|Set-Content -LiteralPath (Join-Path $dir 'quota-resumed')
    }
    if(Test-Path (Join-Path $dir 'scan-failure')){
        $started=@(Get-Content -LiteralPath (Join-Path $dir 'started-order') -ErrorAction SilentlyContinue)
        if((Test-Path (Join-Path $dir 'scan-failed')) -and !(Test-Path (Join-Path $dir 'scan-recovered')) -and $started.Count -gt 1){throw 'Work started from stale queue before successful refresh'}
        if((Test-Path (Join-Path $dir 'done-2')) -and (Test-Path (Join-Path $dir 'done-3')) -and $active.Count -eq 0){throw 'Fixture scan completed'}
        if([datetime]::UtcNow -gt [datetime]::Parse((Get-Content -LiteralPath (Join-Path $dir 'scan-failure')))){throw 'Fixture scan exceeded bounded wait'}
    }
    if(Test-Path (Join-Path $dir 'watch-deferral')){
        $started=@(Get-Content -LiteralPath (Join-Path $dir 'started-order') -ErrorAction SilentlyContinue)
        if($started.Count -gt 4){throw 'Fixture watch repeatedly retried deferred issue'}
        if((Test-Path (Join-Path $dir 'done-6')) -and $active.Count -eq 0){throw 'Fixture watch completed'}
        if([datetime]::UtcNow -gt [datetime]::Parse((Get-Content -LiteralPath (Join-Path $dir 'watch-deferral')))){throw 'Fixture watch exceeded bounded wait'}
    }
    Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds $Milliseconds
}
function Read-UsagePause { return $null }
function Test-Blocked { return $false }
function Get-JobKind($Item,$Name) { if($Item.state -eq 'open'){return $Item.fixtureKind} }
function Get-PriorityFixtureIssue([int]$Number,[switch]$Direct) {
    $dir=(Split-Path -Parent $PSScriptRoot)
    if($Number -in 80,81,82,83){
        $phase=if($Number -in 80,83){'ci-gate'}elseif($Number -eq 81){'merge-conflict'}else{$null}
        $label=if($Number -eq 82){'human-review'}else{'agent-approved'}
        $status=if(Test-Path (Join-Path $dir "done-$Number")){'closed'}else{'open'}
        return [pscustomobject]@{repository_url='https://api.github.com/repos/fixture/project';number=$Number;title="Post-merge fixture $Number";body='Fixture';state=$status;labels=@([pscustomobject]@{name=$label});created_at=[datetime]::new(2026,1,1).AddDays($Number);fixtureKind=$phase}
    }
    $phase=if($Number -in 4,5,7){'cloud-review'}elseif($Number -eq 6){'review'}else{'implement'}
    # Search intentionally lags the directly observed owner promotion.
    $label=if($Number -in 1,4 -or ($Direct -and $Number -eq 3 -and (Test-Path (Join-Path $dir 'promoted'))) -or ($Direct -and $Number -eq 7 -and (Test-Path (Join-Path $dir 'quota-resumed')))){'priority-high'}elseif($Number -in 3,7){'priority-low'}else{'normal'}
    $status=if(Test-Path (Join-Path $dir "done-$Number")){'closed'}else{'open'}
    [pscustomobject]@{repository_url='https://api.github.com/repos/fixture/project';number=$Number;title="Job $Number";body='Fixture';state=$status;labels=@([pscustomobject]@{name=$label});created_at=[datetime]::new(2026,1,1).AddDays($Number);fixtureKind=$phase}
}
function Invoke-Checked([string]$File,[string[]]$Arguments) {
    if($File -ne 'gh'){throw 'Unexpected fixture external command'}
    if($Arguments[1] -match '^repos/fixture/(project|alpha|beta)/issues/(\d+)$'){
        $repoName=$Matches[1];$number=[int]$Matches[2]
        $item=Get-PriorityFixtureIssue $number -Direct
        $item.repository_url="https://api.github.com/repos/fixture/$repoName"
        return ($item|ConvertTo-Json -Depth 5 -Compress)
    }
    if($Arguments -contains 'search/issues'){
        $dir=Split-Path -Parent $PSScriptRoot
        if(Test-Path (Join-Path $dir 'post-merge-fixture')){
            $numbers=if(!(Test-Path (Join-Path $dir 'done-80'))){@(80)}elseif(Test-Path (Join-Path $dir 'post-merge-quota')){@(81,82,83,83)}else{@(81,82,81)}
            if(Test-Path (Join-Path $dir 'done-80')){'fresh'|Add-Content -LiteralPath (Join-Path $dir 'post-merge-searches')}
            $items=@($numbers|ForEach-Object {Get-PriorityFixtureIssue $_}|Where-Object state -eq 'open')
            return (ConvertTo-Json -InputObject @(@{items=$items;incomplete_results=$false;total_count=$items.Count}) -Depth 6 -Compress)
        }
        if((Test-Path (Join-Path $dir 'scan-failure')) -and (Test-Path (Join-Path $dir 'promoted'))){
            if(!(Test-Path (Join-Path $dir 'scan-failed'))){
                'yes'|Set-Content -LiteralPath (Join-Path $dir 'scan-failed')
                throw 'Fixture transient scan failure'
            }
            'yes'|Set-Content -LiteralPath (Join-Path $dir 'scan-recovered')
        }
        if(Test-Path (Join-Path $dir 'multi-repo')){
            $query=@($Arguments|Where-Object {$_ -like 'q=*'})[0]
            $name=if($query -match 'repo:fixture/(alpha|beta)\b'){$Matches[1]}else{throw 'Unscoped multi-repo search'}
            $number=if($name -eq 'alpha'){2}else{1}
            $item=Get-PriorityFixtureIssue $number
            $item.repository_url="https://api.github.com/repos/fixture/$name"
            $outside=Get-PriorityFixtureIssue 3
            $outside.repository_url='https://api.github.com/repos/fixture/excluded'
            $outside.labels=@([pscustomobject]@{name='priority-high'})
            $items=@($item,$outside|Where-Object state -eq 'open')
            return (ConvertTo-Json -InputObject @(@{items=$items;incomplete_results=$false;total_count=$items.Count}) -Depth 6 -Compress)
        }
        $numbers=if(Test-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'dryrun')){4,5}elseif(Test-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'watch-deferral')){1,6}elseif(Test-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'quota-fixture')){5,7}else{1,2,3}
        $items=@($numbers|ForEach-Object {Get-PriorityFixtureIssue $_}|Where-Object state -eq 'open')
        return (ConvertTo-Json -InputObject @(@{items=$items;incomplete_results=$false;total_count=$items.Count}) -Depth 6 -Compress)
    }
    throw "Unexpected GitHub fixture call: $Arguments"
}
'@ | Add-Content -LiteralPath $commonFile
    # The worker fixture emulates successful completion and owner promotion.
    @'
param($ConfigPath,$Repo,$Number,$Checkout,$RunDir)
$dir=(Split-Path -Parent $PSScriptRoot)
$null=New-Item -ItemType Directory $RunDir -Force
$slot=$null
try {
    if($Number -in 4,5,7){
        if($Number -eq 4){Start-Sleep -Milliseconds 700}
        $slotNumber=if($Number -eq 7){1}else{3}
        $slot=[IO.File]::Open((Join-Path $dir "appdata/IssuePilot/locks/ai-agent-$slotNumber.lock"),'OpenOrCreate','ReadWrite','None')
        'acquired'|Set-Content -LiteralPath (Join-Path $RunDir 'workflow-slot-acquired')
    }
    $Number|Add-Content -LiteralPath (Join-Path $dir 'started-order')
    if($Number -eq 80){
        'post-merge-rescan'|Set-Content -LiteralPath (Join-Path $RunDir 'pipeline-next')
    }
    if($Number -eq 1){'high'|Set-Content -LiteralPath (Join-Path $dir 'promoted');if(Test-Path (Join-Path $dir 'simulate-deferral')){return}}
    if($slot){Start-Sleep -Milliseconds 400}
    'done'|Set-Content -LiteralPath (Join-Path $dir "done-$Number")
}finally{if($slot){$slot.Dispose()}}
'@ | Set-Content -LiteralPath "$fixtureScripts/worker.ps1"
    $config=Get-Content "$PSScriptRoot/../implement.example.json" -Raw|ConvertFrom-Json
    $config.provider='Codex';$config.cloneRoot="$fixtureRoot/clones";$config.stateDirectory="$fixtureRoot/state";$config.owners=@('fixture');$config.maxAgents=3;$config.maxTriageAgents=3
    $config.hybridReview=$true;$config.errorTriage=$true;$config.autoMerge=$false
    $config|ConvertTo-Json -Depth 8|Set-Content -LiteralPath "$fixtureRoot/config.json"
    $fixtureLocks=Join-Path $fixtureRoot 'appdata/IssuePilot/locks'
    $null=New-Item -ItemType Directory $fixtureLocks -Force
    $slot1=[IO.File]::Open((Join-Path $fixtureLocks 'ai-agent-1.lock'),'OpenOrCreate','ReadWrite','None')
    $slot2=[IO.File]::Open((Join-Path $fixtureLocks 'ai-agent-2.lock'),'OpenOrCreate','ReadWrite','None')
    try {
        'yes'|Set-Content -LiteralPath "$fixtureRoot/dryrun"
        $preview=(& "$fixtureScripts/implement.ps1" -Repo fixture/project -ConfigPath "$fixtureRoot/config.json" -Mode Pipeline -DryRun 6>&1|Out-String)
        if($preview -notmatch '(?m)^cloud-review fixture/project#4\b' -or $preview -notmatch 'Deferred fixture/project#5\b.*machine-wide agent capacity occupied' -or $preview -match '(?m)^cloud-review fixture/project#5\b'){throw "Partial shared capacity dry run failed: $preview"}
        & "$fixtureScripts/implement.ps1" -Repo fixture/project -ConfigPath "$fixtureRoot/config.json" -Mode Pipeline
        if(((Get-Content -LiteralPath "$fixtureRoot/started-order") -join ',') -cne '4,5'){throw 'Lower priority review raced for the final shared slot'}
        Remove-Item -LiteralPath "$fixtureRoot/started-order"
    }finally{$slot1.Dispose();$slot2.Dispose();Remove-Item -LiteralPath "$fixtureRoot/dryrun"}
    $config.maxAgents=1;$config|ConvertTo-Json -Depth 8|Set-Content -LiteralPath "$fixtureRoot/config.json"
    & "$fixtureScripts/implement.ps1" -Repo fixture/project -ConfigPath "$fixtureRoot/config.json" -Mode Implement
    if(((Get-Content -LiteralPath "$fixtureRoot/started-order") -join ',') -cne '1,3,2'){throw 'Dispatcher did not refresh and prioritize newly promoted waiting issue'}
    Remove-Item -LiteralPath "$fixtureRoot/started-order","$fixtureRoot/promoted","$fixtureRoot/done-1","$fixtureRoot/done-2","$fixtureRoot/done-3"
    [datetime]::UtcNow.AddSeconds(35).ToString('o')|Set-Content -LiteralPath "$fixtureRoot/scan-failure"
    $config.pollSeconds=60;$config|ConvertTo-Json -Depth 8|Set-Content -LiteralPath "$fixtureRoot/config.json"
    try {
        & "$fixtureScripts/implement.ps1" -Repo fixture/project -ConfigPath "$fixtureRoot/config.json" -Mode Pipeline -Watch
        throw 'Scan fixture exited without expected completion sentinel'
    } catch {if($_.Exception.Message -ne 'Fixture scan completed'){throw}}
    if(!(Test-Path -LiteralPath "$fixtureRoot/scan-failed") -or !(Test-Path -LiteralPath "$fixtureRoot/scan-recovered") -or ((Get-Content -LiteralPath "$fixtureRoot/started-order") -join ',') -cne '1,3,2'){throw 'Failed refresh allowed normal issue ahead of promoted high-priority issue'}
    Remove-Item -LiteralPath "$fixtureRoot/started-order","$fixtureRoot/promoted","$fixtureRoot/done-1","$fixtureRoot/done-2","$fixtureRoot/done-3","$fixtureRoot/scan-failure","$fixtureRoot/scan-failed","$fixtureRoot/scan-recovered"
    'yes'|Set-Content -LiteralPath "$fixtureRoot/simulate-deferral"
    & "$fixtureScripts/implement.ps1" -Repo fixture/project -ConfigPath "$fixtureRoot/config.json" -Mode Implement
    if(((Get-Content -LiteralPath "$fixtureRoot/started-order") -join ',') -cne '1,3,2'){throw 'Ordinary unchanged deferral was immediately scheduled again'}
    Remove-Item -LiteralPath "$fixtureRoot/started-order","$fixtureRoot/promoted","$fixtureRoot/done-2","$fixtureRoot/done-3"
    [datetime]::UtcNow.AddSeconds(25).ToString('o')|Set-Content -LiteralPath "$fixtureRoot/watch-deferral"
    $config.pollSeconds=60;$config|ConvertTo-Json -Depth 8|Set-Content -LiteralPath "$fixtureRoot/config.json"
    try {
        & "$fixtureScripts/implement.ps1" -Repo fixture/project -ConfigPath "$fixtureRoot/config.json" -Mode Pipeline -Watch
        throw 'Watch fixture exited without expected completion sentinel'
    } catch {if($_.Exception.Message -ne 'Fixture watch completed'){throw}}
    if(((Get-Content -LiteralPath "$fixtureRoot/started-order") -join ',') -cne '1,6'){throw 'Unchanged high-priority deferral starved runnable normal review'}
    Remove-Item -LiteralPath "$fixtureRoot/started-order","$fixtureRoot/watch-deferral","$fixtureRoot/simulate-deferral","$fixtureRoot/promoted","$fixtureRoot/done-6","$fixtureRoot/done-5"
    'yes'|Set-Content -LiteralPath "$fixtureRoot/quota-fixture"
    $config.provider='Ollama';$config|ConvertTo-Json -Depth 8|Set-Content -LiteralPath "$fixtureRoot/config.json"
    & "$fixtureScripts/implement.ps1" -Repo fixture/project -ConfigPath "$fixtureRoot/config.json" -Mode Pipeline
    if(((Get-Content -LiteralPath "$fixtureRoot/started-order") -join ',') -cne '7,5'){throw 'Mixed quota resume did not refresh promoted candidate before starting work'}
    # Actual scoped dispatcher queries both repositories and sorts globally,
    # rejecting an accidental result from another repository of the same owner.
    Remove-Item -LiteralPath "$fixtureRoot/started-order","$fixtureRoot/quota-fixture"
    $config.provider='Codex';$config|ConvertTo-Json -Depth 8|Set-Content -LiteralPath "$fixtureRoot/config.json"
    'yes'|Set-Content -LiteralPath "$fixtureRoot/multi-repo"
    $preview=(& "$fixtureScripts/implement.ps1" -Repos 'fixture/alpha,fixture/beta' -ConfigPath "$fixtureRoot/config.json" -Mode Implement -DryRun 6>&1|Out-String)
    if($preview -notmatch '(?s)implement fixture/beta#1.*Deferred fixture/alpha#2.*capacity occupied' -or $preview -match 'fixture/excluded'){throw "Multi-repository selection or priority failed: $preview"}
    & "$fixtureScripts/implement.ps1" -Repos 'fixture/alpha,fixture/beta' -ConfigPath "$fixtureRoot/config.json" -Mode Implement
    if(((Get-Content -LiteralPath "$fixtureRoot/started-order") -join ',') -cne '1,2'){throw 'Dispatcher did not schedule across approved scopes'}
    foreach($invalid in 'fixture/alpha,fixture/alpha','fixture/alpha,outside/project','fixture/alpha,'){
        $rejected=$false
        try{& "$fixtureScripts/implement.ps1" -Repos $invalid -ConfigPath "$fixtureRoot/config.json" -Mode Implement -DryRun}catch{$rejected=$true}
        if(!$rejected){throw 'Invalid multi-repository scope accepted'}
    }
    # One initial status-only merge leaves the queue empty. The normal
    # dispatcher must immediately discover the newly stale PR, deduplicate
    # repeated search results, and never start the human-held item.
    Remove-Item -LiteralPath "$fixtureRoot/started-order","$fixtureRoot/multi-repo"
    'yes'|Set-Content -LiteralPath "$fixtureRoot/post-merge-fixture"
    $config.autoMerge=$true;$config.pollSeconds=60;$config|ConvertTo-Json -Depth 8|Set-Content -LiteralPath "$fixtureRoot/config.json"
    & "$fixtureScripts/implement.ps1" -Repo fixture/project -ConfigPath "$fixtureRoot/config.json" -Mode Pipeline
    if(((Get-Content -LiteralPath "$fixtureRoot/started-order") -join ',') -cne '80,81' -or !(Test-Path "$fixtureRoot/post-merge-searches")){throw 'Confirmed merge with empty queue did not rescan exactly once for eligible integration'}
    Remove-Item -LiteralPath "$fixtureRoot/started-order","$fixtureRoot/done-80","$fixtureRoot/done-81","$fixtureRoot/post-merge-searches"
    [datetime]::UtcNow.AddSeconds(25).ToString('o')|Set-Content -LiteralPath "$fixtureRoot/post-merge-quota"
    try{
        & "$fixtureScripts/implement.ps1" -Repo fixture/project -ConfigPath "$fixtureRoot/config.json" -Mode Pipeline
        throw 'Quota fixture exited before completed scan sentinel'
    }catch{if($_.Exception.Message -ne 'Fixture post-merge quota scan completed'){throw}}
    if(((Get-Content -LiteralPath "$fixtureRoot/started-order") -join ',') -cne '80,83' -or !(Test-Path "$fixtureRoot/post-merge-searches")){throw 'Confirmed merge under quota did not refresh status-only work or launched model/held work'}
    # Same-phase suppression is relaxed only for an eligible merge-conflict
    # previously settled successfully in the advancing repository.
    function New-SettledCandidate($Key,$Repo,$Kind,$Reason=''){
        [pscustomobject]@{Key=$Key;Repo=$Repo;Kind=$Kind;Reason=$Reason;Priority='normal';Number=90;Created=[datetime]::UtcNow}
    }
    $eligible=New-SettledCandidate 'ok' 'fixture/project' 'merge-conflict'
    $failed=New-SettledCandidate 'failed' 'fixture/project' 'merge-conflict'
    $held=New-SettledCandidate 'held' 'fixture/project' 'merge-conflict' 'human hold'
    $other=New-SettledCandidate 'other' 'fixture/other' 'merge-conflict'
    $review=New-SettledCandidate 'review' 'fixture/project' 'review'
    $settled=@{};foreach($row in @($eligible,$failed,$held,$other,$review)){$settled[$row.Key]=@{Item=$row;Outcome=$(if($row.Key -ceq 'failed'){'failed'}else{'completed'})}}
    $plan=Get-PostMergeRescanPlan 'post-merge-rescan' 'Pipeline' $true 0 'fixture/project' ([datetime]::UtcNow)
    if(!$plan -or $plan.ScanNotBefore -ne [datetime]::MinValue -or $plan.NextScan -gt [datetime]::UtcNow){throw 'Confirmed merge rescan was not immediate'}
    $selected=@(Select-DispatchableCandidates @($eligible,$failed,$held,$other,$review) $settled @{ 'fixture/project'=$true})
    if($selected.Count -ne 1 -or $selected[0].Key -cne 'ok' -or $settled.Count -ne 4){throw 'Post-merge settlement refresh released unrelated or failed work'}
    $ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../implement.ps1",[ref]$null,[ref]$null)
    $definition=$ast.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Register-IssueRefresh'},$true)
    . ([scriptblock]::Create($definition.Extent.Text))
    $requests=@{}
    foreach($i in 1..200){Register-IssueRefresh $requests @([pscustomobject]@{Key='one';Number=$i},[pscustomobject]@{Key='two';Number=2})}
    if($requests.Count -ne 2 -or $requests['one'].Number -ne 200){throw 'Refresh bookkeeping grows with repeated observations or loses latest candidate'}
    'PASS: real dispatcher partial shared slot, direct promotion, watch deferral, quota recovery and bounded refresh bookkeeping'
}finally{

    if((Resolve-Path -LiteralPath $fixtureRoot).Path -eq $fixtureRoot -and $fixtureRoot.StartsWith((Join-Path ([IO.Path]::GetTempPath()) 'issuepilot-priority-dispatcher-'))){Remove-Item -LiteralPath $fixtureRoot -Recurse -Force}
}

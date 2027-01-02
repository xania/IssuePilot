#requires -Version 7.0
[CmdletBinding()]
param(
    [string] $ConfigPath = (Join-Path $PSScriptRoot 'implement.local.json'),
    [switch] $Local,
    [string] $Repo,
    [string] $Repos,
    [ValidateRange(0,2147483647)] [int] $IssueNumber,
    [switch] $Watch,
    [switch] $DryRun,
    [ValidateSet('Codex','Ollama')] [string] $Provider,
    [ValidateSet('Implement','Review','All','Pipeline')] [string] $Mode = 'Implement',
    [switch] $NoCloudFallback
)

. "$PSScriptRoot/review-policy.ps1"
$null = Read-CodingStandards
$ConfigPath = (Resolve-Path -LiteralPath $ConfigPath -ErrorAction Stop).Path
. "$PSScriptRoot/common.ps1"
Initialize-DispatcherLockDirectory
. "$PSScriptRoot/verification.ps1"
. "$PSScriptRoot/review-followups.ps1"
. "$PSScriptRoot/issue-execution.ps1"
. "$PSScriptRoot/issue-execution-dispatch.ps1"
$executionEnabled=!$DryRun -and $cfg.PSObject.Properties['executionStatePilot'] -and $cfg.executionStatePilot -eq $true
if($cfg.PSObject.Properties['executionStatePilot'] -and $cfg.executionStatePilot -isnot [bool]){throw 'executionStatePilot must be a boolean.'}
$executionRoot=Split-Path $locks -Parent
$executionActor=if($executionEnabled){New-IssueExecutionActorId}else{''}
foreach ($flag in 'cloudFallback','hybridReview','autoMerge','errorTriage') {
    if ($cfg.PSObject.Properties[$flag] -and $cfg.$flag -isnot [bool]) { throw "$flag must be a boolean." }
}
if (!$PSBoundParameters.ContainsKey('Mode') -and $cfg.PSObject.Properties['workflowMode']) {
    if ($cfg.workflowMode -notin 'Implement','Review','All','Pipeline') { throw 'Invalid configured workflowMode.' }
    $Mode=$cfg.workflowMode
}
$allowPaidReview = $selectedProvider -eq 'Codex' -or !$NoCloudFallback
$allowHybridReview = !$NoCloudFallback -and $cfg.PSObject.Properties['hybridReview'] -and $cfg.hybridReview
$allowAutoMerge = $allowHybridReview -and $cfg.PSObject.Properties['autoMerge'] -and $cfg.autoMerge
$allowErrorTriage = !$NoCloudFallback -and $cfg.PSObject.Properties['errorTriage'] -and $cfg.errorTriage
$allowCloudFallback = $selectedProvider -eq 'Ollama' -and !$NoCloudFallback -and $cfg.PSObject.Properties['cloudFallback'] -and $cfg.cloudFallback
if($modelRoutingPolicy){
    # A policy cannot turn a legacy pending fallback marker into authority.
    $allowCloudFallback=$false
    if($modelRoutingPolicy.Mode -ceq 'local-only'){
        $allowPaidReview=$allowHybridReview=$allowErrorTriage=$false
        $allowAutoMerge=Test-LocalOnlyMergePermission $cfg $true ([bool]$NoCloudFallback)
    }
}
$maxTriageAgents=if($cfg.PSObject.Properties['maxTriageAgents']){[int]$cfg.maxTriageAgents}else{3}
if($maxTriageAgents -notin 1..5){throw 'maxTriageAgents must be 1 through 5.'}
if((!$allowErrorTriage -or $Mode -eq 'Review') -and (!$allowHybridReview -or $Mode -eq 'Implement')){$maxTriageAgents=0}
$maxSlots=[int]$cfg.maxAgents
Write-Host "Concurrency: up to $maxSlots AI agents across all phases; up to $maxTriageAgents cloud triage/final-review workers per dispatcher."
# Explicit comma-separated scope is compatible with native pwsh -File.
$allowedRepos=@()
if($PSBoundParameters.ContainsKey('Repos')){
    if($Local -or $Repo -or $IssueNumber -or !$Repos.Trim()){throw 'Choose -Repos with a nonempty comma-separated repository list, without -Local, -Repo or -IssueNumber.'}
    $allowedRepos=@($Repos.Split(',')|ForEach-Object {$_.Trim()})
    foreach($name in $allowedRepos){
        Assert-Repository $name
        if($name.Split('/')[0] -notin $cfg.owners){throw 'Explicit repository is outside configured owners.'}
    }
    if(@($allowedRepos|Sort-Object -Unique).Count -ne $allowedRepos.Count){throw 'Duplicate explicit repository.'}
}
if (!$DryRun) {
    if ($Mode -eq 'Review') {
        if ($allowPaidReview) {
            $implementationProvider=$selectedProvider
            try { $selectedProvider='Codex'; Assert-LocalSandboxReady }
            finally { $selectedProvider=$implementationProvider }
        }
    } else {
        Assert-LocalSandboxReady -IncludeCodex:($allowCloudFallback -or $allowHybridReview -or $allowErrorTriage -or ($allowPaidReview -and $Mode -ne 'Implement'))
    }
}
if ($allowCloudFallback -and $Mode -ne 'Review') { Write-Host 'Cloud fallback: enabled (one Codex implementation attempt if local work fails).' }
Write-Host "Workflow mode: $Mode"
if ($allowPaidReview -and $Mode -ne 'Implement') { Write-Host 'Review provider: Codex (cloud)' }
if ($allowErrorTriage -and $Mode -ne 'Review') { Write-Host 'Error triage provider: Codex (cloud)' }
Write-Host "Agent provider: $selectedProvider$(if ($selectedProvider -eq 'Ollama') { " ($localModel; one concurrent agent)" })"
if ($Watch -and $DryRun) { throw 'Choose either -DryRun or -Watch.' }
if ($Local -and $Repo) { throw 'Choose either -Local or -Repo.' }
$checkout = ''
if ($Local -or ($IssueNumber -and !$Repo)) {
    $checkout = git rev-parse --show-toplevel
    if ($LASTEXITCODE) { throw 'Run inside a checkout or specify -Repo owner/name.' }
    $Repo = Get-GitHubRepository (git -C $checkout remote get-url origin)
    if (!$Repo) { throw 'No GitHub origin found.' }
}
if ($Repo) { Assert-Repository $Repo; $allowedRepos=@($Repo) }
$run = Join-Path $state "runs/$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $run -Force
$script:LogFile = Join-Path $run 'dispatcher.log'
$cancel = Join-Path $run 'cancel'
$ownerTypes = @{}
Write-Host "Run logs: $run"

function Find-Issues {
    if ($IssueNumber) {
        Invoke-Checked gh @('api',"repos/$Repo/issues/$IssueNumber") | ConvertFrom-Json
        return
    }
    $scopes = if ($allowedRepos.Count) { @($allowedRepos|ForEach-Object {"repo:$_"}) } else {
        foreach ($owner in $cfg.owners) {
            if ($owner -notmatch '^[a-z0-9-]+$') { throw "Invalid owner: $owner" }
            if (!$ownerTypes.ContainsKey($owner)) {
                $type = Invoke-Checked gh @('api',"users/$owner",'--jq','.type')
                $ownerTypes[$owner] = if ($type -eq 'Organization') { 'org' } else { 'user' }
            }
            "$($ownerTypes[$owner]):$owner"
        }
    }
    $searchLabels = @($labels.review,$labels.implement,$labels.approved,$labels.inProgress,$labels.changes,$labels.human,(Get-TechnicalHoldLabel $labels))
    if ($allowErrorTriage -and $Mode -ne 'Review') { $searchLabels += $labels.error }
    $filter = $searchLabels -join ','
    foreach ($scope in $scopes) {
        $query = "$scope is:open is:issue archived:false label:$filter"
        $after = ''
        do {
            $pages = Invoke-Checked gh @('api','-X','GET','search/issues','-f',"q=$query $after",'-f','sort=created','-f','order=asc','-f','per_page=100','--paginate','--slurp') | ConvertFrom-Json -NoEnumerate
            if ($pages.incomplete_results -contains $true) { throw "Incomplete GitHub search for $scope. Retry the scan." }
            foreach ($page in $pages) { $page.items }
            if ($pages[0].total_count -le 1000) { break }
            $last = ([datetime]$pages[-1].items[-1].created_at).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            if ($after -eq "created:>=$last") { throw "GitHub search limit reached at $last." }
            $after = "created:>=$last"
        } while ($true)
    }
}
# Both maps are owned by this dispatcher invocation, not shared with workers.
# One request per issue bounds deferred refresh storage even during long pauses.
function Register-IssueRefresh([hashtable]$Requests,$Items) {
    foreach($item in @($Items)){
        if($item -and $item.Key){$Requests[$item.Key]=$item}
    }
}
function Find-FollowOnIssues($FinishedItems) {
    foreach ($item in $FinishedItems | Sort-Object Key -Unique) {
        if($allowedRepos.Count -and $item.Repo -notin $allowedRepos){continue}
        if(!$allowedRepos.Count -and $item.Repo.Split('/')[0] -notin $cfg.owners){continue}
        try {
            Invoke-Checked gh @('api',"repos/$($item.Repo)/issues/$($item.Number)") | ConvertFrom-Json
        } catch { throw "Could not refresh $($item.Repo)#$($item.Number) directly: $_" }
    }
}
# A post-merge signal is distinct from a deferred attempt. It schedules a
# complete fresh scan within the configured scope, even under a quota pause.
function Get-PostMergeRescanPlan([string]$Next,[string]$Mode,[bool]$AllowAutoMerge,[int]$Signals,[string]$Repository,[datetime]$Now) {
    if($Next -ceq 'post-merge-rescan' -and $AllowAutoMerge -and $Mode -in 'Pipeline','Review','All' -and !$Signals){
        return [pscustomobject]@{Repository=$Repository;NextScan=$Now;ScanNotBefore=[datetime]::MinValue}
    }
}
function Select-DispatchableCandidates($Candidates,[hashtable]$Settled,[hashtable]$PostMergeRepositories) {
    # Only relax settling for an actually eligible, newly classified stale
    # merge-related PR in the repository whose base advanced. A failed or
    # held issue never qualifies and other repositories remain untouched.
    foreach($candidate in @($Candidates)){
        if(!$candidate.Reason -and $candidate.Kind -ceq 'merge-conflict' -and
            $PostMergeRepositories.ContainsKey($candidate.Repo) -and $Settled.ContainsKey($candidate.Key)){
            $previous=$Settled[$candidate.Key]
            if($previous.Outcome -ceq 'completed' -and $previous.Item.Kind -cin 'ci-gate','merge-conflict'){
                $Settled.Remove($candidate.Key)
            }
        }
    }
    return @(Sort-IssueQueue @($Candidates | Where-Object {
        !$_.Reason -and (!$Settled.ContainsKey($_.Key) -or
            $Settled[$_.Key].Item.Kind -cne $_.Kind -or $Settled[$_.Key].Item.Priority -cne $_.Priority)
    }))
}
function Get-Queue($FinishedItems) {
    if (!$DryRun) {
        if($allowedRepos.Count){foreach($repository in $allowedRepos){Publish-PendingReviewFollowups $repository $locks $labels.implement @($cfg.owners)}}
        else{Publish-PendingReviewFollowups '' $locks $labels.implement @($cfg.owners)}
    }
    $seen = @{}
    # Per-issue reads see phase transitions before the search index catches up.
    foreach ($item in (@(Find-FollowOnIssues $FinishedItems) + @(Find-Issues))) {
        if ($item.PSObject.Properties['pull_request']) { continue }
        $name = $item.repository_url -replace '^https://api.github.com/repos/',''
        Assert-Repository $name
        if ($allowedRepos.Count -and $name -notin $allowedRepos) { continue }
        if (!$allowedRepos.Count -and $name.Split('/')[0] -notin $cfg.owners) { continue }
        $key = Get-Key $name $item.number
        if ($seen[$key]) { continue }
        $seen[$key] = $true
        try {
            $priority = Get-IssuePriority @($item.labels | ForEach-Object name)
            $claimed = $active.ContainsKey($key) -or (Test-IssueClaimed $key $locks)
            if(!$DryRun -and !$claimed -and (Get-Variable -Name executionEnabled -ValueOnly -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath (Get-IssueTechnicalHoldPath $locks $name $item.number))){
                $resumed=Try-ReleaseIssueTechnicalHold $name $item.number $locks $executionRoot $labels @($cfg.owners)
                if($resumed){$item=$resumed;$priority=Get-IssuePriority @($item.labels.name);$settledThisRun.Remove($key)}
            }
            $kind = if ($active.ContainsKey($key)) { $active[$key].Item.Kind }
                elseif (!$claimed) { Get-JobKind $item $name }
                elseif ($DryRun) {
                    # Report the observable phase of a claimed issue, without
                    # making it eligible or bypassing its actual claim.
                    $observed=Get-JobKind $item $name
                    if($observed){$observed}
                    else {
                        $names=@($item.labels|ForEach-Object name)
                        if($names -contains $labels.inProgress){'in-progress'}
                        elseif($names -contains $labels.error){'triage'}
                        elseif($names -contains $labels.review -or $names -contains $labels.changes -or $names -contains $labels.approved){'review'}
                        elseif($names -contains $labels.implement){'implement'}
                        elseif($names -contains $labels.human){'human-review'}
                    }
                }
            $reason = if ($priority -eq 'conflict') { 'conflicting priority-high and priority-low labels' }
                elseif ($claimed) { 'already claimed' }
                elseif(@($item.labels|ForEach-Object name) -contains (Get-TechnicalHoldLabel $labels) -or (Test-Path -LiteralPath (Get-IssueTechnicalHoldPath $locks $name $item.number))){'technical hold'}
                elseif (Test-Path -LiteralPath (Join-Path $locks "$key.model-integration-deferred.json")) { 'retained integration checkpoint: exact continuation required' }
                elseif (!$kind) { 'workflow state, retry or safety checks prevent scheduling' }
                elseif (!(Test-JobMode $kind $Mode)) { "excluded by $Mode mode or configuration" }
                elseif ($kind -ne 'closed' -and (Test-Blocked $item $name)) { 'open dependencies' }
            [pscustomobject]@{Key=$key; Repo=$name; Number=[int]$item.number; Title=$item.title; GoalHash=(Get-DispatcherGoalHash $item); Kind=$kind
                Priority=$priority; Created=[datetime]$item.created_at; Reason=$reason; PendingCloudFallback=(Test-PendingPaidRecovery $kind $selectedProvider $allowCloudFallback $locks $key)}
        } catch { Write-Warning "$name#$($item.number) skipped: $_"; $script:failed++ }
    }
}

$executionRetries=@{}
$pendingExecutionClosures=@{}
$nextClaimReconcile=[datetime]::MinValue
function Register-ExecutionPersistenceRetry($Item) {
    $key=$Item.Key
    $count=if($executionRetries.ContainsKey($key)){[int]$executionRetries[$key]+1}else{1}
    $executionRetries[$key]=$count
    if($count -le 1){
        $settledThisRun.Remove($key)
        Register-IssueRefresh $followOn $Item
        $script:deferred=$true
        $script:scanNotBefore=[datetime]::UtcNow.AddSeconds(2)
    }else{
        # A persistent filesystem failure must not trap the whole dispatcher.
        # A watch-mode poll or a new invocation may retry the retained claim.
        $settledThisRun[$key]=@{Item=$Item;Outcome='persistence-error';RetryAfter=[datetime]::UtcNow.AddSeconds([Math]::Max(5,[int]$cfg.pollSeconds))}
        $executionRetries.Remove($key)
    }
}
$active = @{}
$queue = [Collections.Generic.Queue[object]]::new()
$completed = $failed = $signals = 0
$nextScan = [datetime]::MinValue
$scanNotBefore = [datetime]::MinValue
$refresh = [datetime]::MinValue
$deferred = $false
$followOn = @{}
$pausedCandidates = @{}
$settledThisRun=@{}
$postMergeRepositories=@{}
$lastPause = $null
$interactive = !$DryRun -and ![Console]::IsInputRedirected -and ![Console]::IsOutputRedirected
if ($interactive) {
    $previous = [Console]::TreatControlCAsInput
    [Console]::TreatControlCAsInput = $true
}
try {
    do {
        if ($interactive) {
            while ([Console]::KeyAvailable) {
                $keyInfo = [Console]::ReadKey($true)
                if ($keyInfo.KeyChar -eq [char]3) {
                    $signals++
                    $queue.Clear()
                    $deferred = $false
                    if ($signals -eq 1) { Write-Host 'Draining active agents. Press Ctrl+C again to cancel.' }
                    else { Set-Content $cancel 'stop'; Write-Host 'Cancellation requested.' }
                }
            }
        }
        foreach ($id in @($active.Keys)) {
            $entry = $active[$id]
            if ($entry.Job.State -in 'Running','NotStarted') { Inspect-ActiveIssueHeartbeat $entry $id $locks; continue }
            $attemptOutcome='completed'
            $reconsider=$false
            try {
                Receive-Job $entry.Job -ErrorAction Stop | Out-Host
                if ($entry.Job.State -ne 'Completed') { throw $entry.Job.State }
                if ($entry.Execution -and (Test-Path -LiteralPath (Join-Path $entry.Dir 'technical-interruption'))) {
                    $attemptOutcome='interrupted'
                    $failed++
                    $deferred=$true
                    Register-IssueRefresh $followOn $entry.Item; $reconsider=$true
                }
                elseif (Test-Path -LiteralPath (Join-Path $entry.Dir 'paused')) {
                    $attemptOutcome='deferred'
                    # A route availability/evidence deferral is rechecked on the
                    # regular bounded poll; never immediately spin/claim again.
                    $pausedReason=Get-Content -LiteralPath (Join-Path $entry.Dir 'paused') -TotalCount 1
                    if($pausedReason -cne 'model-routing'){
                        $deferred = $true
                        Register-IssueRefresh $followOn $entry.Item; $reconsider=$true
                    }
                }
                else {
                    $completed++
                    if (Test-Path -LiteralPath (Join-Path $entry.Dir 'pipeline-next')) {
                        $next = Get-Content -LiteralPath (Join-Path $entry.Dir 'pipeline-next') -TotalCount 1
                        if ($next -eq 'rescan') { $attemptOutcome='deferred' }
                        $postMerge=Get-PostMergeRescanPlan $next $Mode $allowAutoMerge $signals $entry.Item.Repo ([datetime]::UtcNow)
                        if($postMerge){
                            $postMergeRepositories[$postMerge.Repository]=$true
                            $deferred=$true
                            $nextScan=$postMerge.NextScan
                            $scanNotBefore=$postMerge.ScanNotBefore
                            Register-IssueRefresh $followOn $entry.Item
                            $reconsider=$true
                        }elseif ($next -ne 'post-merge-rescan' -and ($next -eq 'rescan' -or $Mode -eq 'Pipeline' -or ($Mode -in 'Implement','All' -and $next -in 'error-repair','error-triage') -or ($Mode -in 'Review','All' -and $next -in 'cloud-review','review','ci-gate'))) {
                            $deferred = $true
                            Register-IssueRefresh $followOn $entry.Item; $reconsider=$true
                        }
                    }
                }
            } catch {
                $attemptOutcome='failed'
                $failed++; Write-Warning "$id failed: $_"
                if ($allowErrorTriage -and (Test-Path -LiteralPath (Join-Path $entry.Dir 'pipeline-next')) -and (Get-Content -LiteralPath (Join-Path $entry.Dir 'pipeline-next') -TotalCount 1) -eq 'error-triage') {
                    $deferred = $true
                    Register-IssueRefresh $followOn $entry.Item; $reconsider=$true
                }
            }
            if($entry.Execution -and (Test-Path -LiteralPath (Get-IssueTechnicalHoldPath $locks $entry.Item.Repo $entry.Item.Number))){
                try{
                    $hold=Read-IssueTechnicalHold $locks $entry.Item.Repo $entry.Item.Number
                    if(Test-IssueTechnicalHoldTask $hold $entry.Execution.context){$attemptOutcome='deferred';$reconsider=$false}
                }catch{Write-Warning 'Technical hold could not be reconciled; retained local scope stays blocked.'}
            }
            if(!$reconsider){
                $settledThisRun[$entry.Item.Key]=@{Item=$entry.Item;Outcome=$attemptOutcome;RetryAfter=[datetime]::UtcNow.AddSeconds([Math]::Max(5,[int]$cfg.pollSeconds))}
            }
            if($entry.Execution){
                try {
                    $milestone='unknown'
                    $successor=$null
                    $observed=$null
                    try{
                        $observed=Invoke-Checked gh @('api',"repos/$($entry.Item.Repo)/issues/$($entry.Item.Number)",'--jq','{state,title,body,labels: [.labels[]|{name}]}')|ConvertFrom-Json
                        $milestone=Get-IssueExecutionMilestone $observed $labels
                    }catch{Write-Warning 'Remote milestone could not be observed; local attempt outcome is retained.'}
                    # A vanished worker can leave the same exact remote phase
                    # eligible. Existing candidate/lock gates still run before
                    # any resumed model. An advanced phase is never replayed.
                    if($attemptOutcome -ceq 'failed' -and (($entry.Execution.context.phase -ceq 'implementation' -and $milestone -cin 'implement','inProgress') -or ($entry.Execution.context.phase -ceq 'review' -and $milestone -ceq 'review'))){
                        $attemptOutcome='interrupted'
                        $settledThisRun.Remove($entry.Item.Key)
                        Register-IssueRefresh $followOn $entry.Item
                        $deferred=$true
                    }
                    try{$successor=Get-ValidatedIssueSuccessor $entry.Execution.context $attemptOutcome $milestone $observed -AllowMerge:$allowAutoMerge}
                    catch{Write-Warning 'Exact successor proof unavailable; existing eligible task discovery will revalidate.'}
                    $closed=Close-IssueExecutionAttempt $executionRoot $entry.Execution $attemptOutcome $milestone $entry.Dir $successor
                    try{
                        $finishedTask=Get-IssueExecutionTask $closed $entry.Execution.context.task
                        if($finishedTask.status -ceq 'technical-blocked'){
                            Publish-ExhaustedTechnicalHold $entry.Item.Repo $entry.Item.Number $locks $executionRoot $finishedTask $labels (Split-Path -Leaf $entry.Dir)
                        }
                    }catch{Write-Warning 'Exhausted technical retry is retained; technical label reconciliation failed.'}
                }
                catch {
                    $failed++; Write-Warning "Local execution state could not record $id : $_"
                    $pendingExecutionClosures[$id]=@{Attempt=$entry.Execution;Outcome=$attemptOutcome;Milestone=$milestone;RunDirectory=$entry.Dir;Successor=$successor;RetryAt=[datetime]::MinValue;Retries=0}
                    Register-ExecutionPersistenceRetry $entry.Item
                }
            }
            Remove-Job $entry.Job
            $active.Remove($id)
            # A completed worker frees capacity. Refresh all waiting issue labels
            # directly before selecting again, not just the completed issue.
            if($queue.Count -and !$signals){
                Register-IssueRefresh $followOn $queue.ToArray()
                $deferred=$true
            }
        }
        if($executionEnabled -and !$signals){
            # Closure retries must not depend on whether GitHub still exposes
            # an eligible task. A completed worker may already have closed it.
            foreach($id in @($pendingExecutionClosures.Keys)){
                $pending=$pendingExecutionClosures[$id]
                if($active.ContainsKey($id) -or [datetime]::UtcNow -lt $pending.RetryAt -or (!$Watch -and $pending.Retries -ge 2)){continue}
                $pending.Retries++
                $issueLock=Enter-Lock $id
                if(!$issueLock){$pending.RetryAt=[datetime]::UtcNow.AddSeconds(2);continue}
                try{
                    $null=Close-IssueExecutionAttempt $executionRoot $pending.Attempt $pending.Outcome $pending.Milestone $pending.RunDirectory $pending.Successor
                    $pendingExecutionClosures.Remove($id)
                }catch{
                    $pending.RetryAt=[datetime]::UtcNow.AddSeconds([Math]::Max(5,[int]$cfg.pollSeconds))
                    Write-Warning "Local completion remains pending for $id : $_"
                }finally{$issueLock.Dispose()}
            }
            if([datetime]::UtcNow -ge $nextClaimReconcile){
                $nextClaimReconcile=[datetime]::UtcNow.AddSeconds([Math]::Max(5,[int]$cfg.pollSeconds))
                # Reconcile local claims within the invocation's exact scope,
                # including terminal remote issues. No model or GitHub scan.
                foreach($record in @(Get-IssueExecutionClaimCandidates $executionRoot @($allowedRepos) @($cfg.owners) $IssueNumber)){
                    $id=Get-Key $record.repository $record.issue
                    if($active.ContainsKey($id) -or $pendingExecutionClosures.ContainsKey($id)){continue}
                    if($record.claim.actor -cne $executionActor -and !(Test-AbandonedIssueExecutionClaim $record.claim)){continue}
                    $issueLock=Enter-Lock $id
                    if(!$issueLock){continue}
                    try{
                        $ledger=Read-IssueExecutionState $executionRoot $record.repository $record.issue
                        if($ledger.claim -and $ledger.claim.actor -ceq $executionActor){
                            $null=Repair-IssueExecutionOwnedClaim $executionRoot $ledger $executionActor
                        }elseif($ledger.claim -and (Test-AbandonedIssueExecutionClaim $ledger.claim)){
                            $null=Repair-IssueExecutionAbandonedClaim $executionRoot $ledger $executionActor
                        }
                    }catch{Write-Warning "Local claim reconciliation deferred $id : $_"}
                    finally{$issueLock.Dispose()}
                }
            }
        }
        $pause = if (!$DryRun -and !$signals) { Get-BlockingUsagePause }
        $pauseAllModelWork = $pause -and $selectedProvider -eq 'Codex'
        if ($pause) {
            if (!$lastPause) { $nextScan = [datetime]::UtcNow }
            if ($pauseAllModelWork) { $deferred = $true }
            $notice = if (Test-UsageProbe $pause) { 'Waiting for the single quota recovery probe.' }
                else { Get-UsagePauseNotice $pause }
            if ($notice -ne $lastPause) { Write-Host $notice; $lastPause = $notice }
        } elseif ($lastPause) {
            Write-Host 'Codex quota pause elapsed; resuming pending work.'
            Register-IssueRefresh $followOn (@($queue.ToArray())+@($pausedCandidates.Values))
            $pausedCandidates.Clear()
            $deferred=$true
            $scanNotBefore=[datetime]::MinValue
            $nextScan=[datetime]::UtcNow
            $lastPause = $null
        }
        if (!$signals -and [datetime]::UtcNow -ge $scanNotBefore -and ((!$pauseAllModelWork -and ($deferred -or [datetime]::UtcNow -ge $nextScan)) -or
            ($pauseAllModelWork -and [datetime]::UtcNow -ge $nextScan))) {
            try {
                $candidates = @(Get-Queue @($followOn.Values))
                $followOn.Clear()
                # Retrying an unchanged, unready issue forever starves the next
                # runnable issue. Watch mode retries after a bounded poll delay;
                # changed priority or phase remains eligible immediately.
                if($Watch){foreach($key in @($settledThisRun.Keys)){
                    if([datetime]::UtcNow -ge $settledThisRun[$key].RetryAfter){$settledThisRun.Remove($key)}
                }}
                $items = @(Select-DispatchableCandidates $candidates $settledThisRun $postMergeRepositories)
                $postMergeRepositories.Clear()
                $previewPause = if ($DryRun) { Test-UsagePause (Read-UsagePause) }
                $deferred = $pauseAllModelWork
                $queue.Clear()
                foreach ($candidate in $candidates | Where-Object Reason) {
                    if ($DryRun -or $candidate.Priority -eq 'conflict' -or $candidate.Reason -eq 'open dependencies') {
                        $phase = if ($candidate.Kind) { $candidate.Kind } else { 'unclassified' }
                        Write-Host "Deferred $($candidate.Repo)#$($candidate.Number) priority=$($candidate.Priority) phase=$phase | $($candidate.Reason)"
                    }
                }
                $previewActive=@()
                $previewHighWaiting=$false
                $previewDiagnosisWaiting=''
                $previewGlobalCapacity=@{}
                foreach ($item in $items) {
                    if($executionEnabled -and $pendingExecutionClosures.ContainsKey($item.Key)){continue}
                    if ($pauseAllModelWork -and (Test-JobUsesPaidModel $item.Kind $selectedProvider $item.PendingCloudFallback)) { Register-IssueRefresh $pausedCandidates $item; continue }
                    if($DryRun){
                        $previewReason=Get-StartDeferral $item $previewActive $selectedProvider $cfg.maxAgents $maxTriageAgents ([bool]$previewPause) $previewHighWaiting $allowCloudFallback $previewDiagnosisWaiting
                        if(!$previewReason){
                           $pool=Get-WorkflowPool $item.Kind
                            if($pool){
                                if(!$previewGlobalCapacity.ContainsKey($pool)){$previewGlobalCapacity[$pool]=Get-GlobalWorkflowCapacity $pool $cfg.maxAgents $locks}
                                if($previewGlobalCapacity[$pool] -le 0){$previewReason="machine-wide $pool capacity occupied"}
                                else{$previewGlobalCapacity[$pool]--}
                            }
                        }
                        if($previewReason){
                            if($previewReason -ne 'Codex quota paused' -and $item.Priority -eq 'high' -and $item.Kind -notin 'ci-gate','closed'){$previewHighWaiting=$true}
                            if($previewReason -eq 'same-priority diagnosis active' -and !$previewDiagnosisWaiting){$previewDiagnosisWaiting=$item.Priority}
                            Write-Host "Deferred $($item.Repo)#$($item.Number) priority=$($item.Priority) phase=$($item.Kind) | $previewReason"
                            continue
                        }
                        $previewActive+=@($item)
                    }
                    if($executionEnabled){
                        $phase=Get-IssueExecutionPhase $item.Kind
                        if($phase){
                            $prepareLock=Enter-Lock $item.Key
                            if(!$prepareLock){continue}
                            try {
                                $head=$base='';$pull=$null
                                if($phase -cin 'review','merge'){
                                    $pull=Get-OpenPR $item.Repo $item.Number
                                    if(!$pull -or $pull.headRefOid -cnotmatch '^[a-f0-9]{40}$' -or $pull.baseRefOid -cnotmatch '^[a-f0-9]{40}$'){throw 'Exact candidate unavailable.'}
                                    $head=$pull.headRefOid;$base=$pull.baseRefOid
                                }
                                if(!$pull -and $phase -cin 'implementation','repair'){$pull=Get-OpenPR $item.Repo $item.Number}
                                $existing=Read-IssueExecutionState $executionRoot $item.Repo $item.Number
                                if($existing.claim -and $existing.claim.actor -ceq $executionActor -and !$active.ContainsKey($item.Key)){
                                    $existing=Repair-IssueExecutionOwnedClaim $executionRoot $existing $executionActor
                                }
                                if($existing.claim){
                                    if(!(Test-AbandonedIssueExecutionClaim $existing.claim)){continue}
                                    # Recovery is performed at safe dispatch under the worker lock.
                                }else{
                                    $eligibility=Get-DispatcherIssueEligibility $item $pull $existing $locks
                                    $prepared=Prepare-IssueExecutionTask $executionRoot $item.Repo $item.Number $phase $item.Priority $executionActor $head $base -Eligibility $eligibility
                                    $item|Add-Member NoteProperty PreparedTask $prepared.task -Force
                                }
                            }catch{Write-Warning "Local queue preparation deferred $($item.Key): $_";Register-ExecutionPersistenceRetry $item;continue}
                            finally{$prepareLock.Dispose()}
                        }
                    }
                    $queue.Enqueue($item)
                    Write-Host "$($item.Kind) $($item.Repo)#$($item.Number) priority=$($item.Priority) | $($item.Title)"
                }
                if (!$queue.Count) { Write-Host 'No eligible issues.' }
            } catch {
                if (!$Watch) { throw }
                Write-Warning "Scan failed: $_"
                # A stale queue is not authority to dispatch after a failed
                # refresh. Preserve unique pending requests and retry.
                Register-IssueRefresh $followOn $queue.ToArray()
                $queue.Clear()
                $deferred=$true
                $scanNotBefore=[datetime]::UtcNow.AddSeconds(2)
            }
            $nextScan = if ($Watch -or $pause) { [datetime]::UtcNow.AddSeconds($cfg.pollSeconds) } else { [datetime]::MaxValue }
            if ($DryRun) { break }
        }
        $remaining=$queue.Count
        $highWaiting = $false
        $diagnosisWaitingPriority = ''
        $quotaPaused = [bool]$pause
        $globalCapacity=@{}
        $selectionReady=[datetime]::UtcNow -ge $scanNotBefore
        while ($selectionReady -and !$signals -and $queue.Count -and $remaining -gt 0) {
            $remaining--
            $item = $queue.Dequeue()
            if($executionEnabled -and $pendingExecutionClosures.ContainsKey($item.Key)){continue}
            $item.PendingCloudFallback = Test-PendingPaidRecovery $item.Kind $selectedProvider $allowCloudFallback $locks $item.Key
            $activeItems = @($active.Values | ForEach-Object Item)
            $reason = Get-StartDeferral $item $activeItems $selectedProvider $cfg.maxAgents $maxTriageAgents $quotaPaused $highWaiting $allowCloudFallback $diagnosisWaitingPriority
            if(!$reason){
                $pool=Get-WorkflowPool $item.Kind
                if($pool){
                    if(!$globalCapacity.ContainsKey($pool)){
                        # Admit workers in sorted order. Do not start a later
                        # candidate until the earlier worker owns its slot or returns.
                        $starting=@($active.Values|Where-Object {(Get-WorkflowPool $_.Item.Kind) -eq $pool -and !(Test-Path -LiteralPath (Join-Path $_.Dir 'workflow-slot-acquired'))}).Count
                        $globalCapacity[$pool]=if($starting){0}else{Get-GlobalWorkflowCapacity $pool $cfg.maxAgents $locks}
                    }
                    if($globalCapacity[$pool] -le 0){$reason="machine-wide $pool capacity occupied"}
                    else{$globalCapacity[$pool]=0}
                }
                if($reason){
                    # External capacity can change between scans. Never start a
                    # waiting worker or keep an old ordering until it frees.
                    if($item.Priority -eq 'high'){$highWaiting=$true}
                    Register-IssueRefresh $followOn (@($item)+@($queue.ToArray()))
                    $deferred=$true
                    $scanNotBefore=[datetime]::UtcNow.AddSeconds(2)
                    continue
                }
            }
            if ($reason -eq 'Codex quota paused') {
                Register-IssueRefresh $pausedCandidates $item
                if ($selectedProvider -eq 'Codex') { $deferred = $true; continue }
            }
            if ($reason) {
                if ($reason -ne 'Codex quota paused' -and $item.Priority -eq 'high' -and $item.Kind -notin 'ci-gate','closed') { $highWaiting = $true }
                if ($reason -eq 'same-priority diagnosis active' -and !$diagnosisWaitingPriority) { $diagnosisWaitingPriority = $item.Priority }
                $queue.Enqueue($item)
                continue
            }
            $modelAdmissionJson=''
            $queuedModelRoutingMode=Get-ModelPolicyMode $modelRoutingPolicy
            if($modelRoutingPolicy -and $item.Kind -in 'implement','recover','repair','repair-recover'){
                $route=Get-ModelImplementationAdmission $modelRoutingPolicy $item.Kind $item.Repo $item.Number $locks $selectedProvider {param($name) Assert-LocalModelReady $name}
                if($route.State -cne 'selected'){
                    $retryAt=Save-ModelRouteDeferral $route $item.Repo $item.Number $run $cfg.pollSeconds
                    $settledThisRun[$item.Key]=@{Item=$item;Outcome='model-route-deferred';RetryAfter=$retryAt}
                    if($pool){$globalCapacity.Remove($pool)}
                    Write-Host "$($item.Repo)#$($item.Number) model route deferred: $($route.Reason)"
                    continue
                }
                $modelAdmissionJson=ConvertTo-ModelAdmission $route $item.Repo $item.Number
            }
            $dir = Join-Path $run "$($item.Key)-$([guid]::NewGuid().ToString('N'))"
            $execution=$null
            $taskContext=''
            $claimContext=''
            if($executionEnabled){
                $phase=Get-IssueExecutionPhase $item.Kind
                if($phase){
                    try {
                        $head=$base='';$pull=$null
                        if($phase -cin 'review','merge'){
                            $pull=Get-OpenPR $item.Repo $item.Number
                            if(!$pull -or $pull.headRefOid -cnotmatch '^[a-f0-9]{40}$' -or $pull.baseRefOid -cnotmatch '^[a-f0-9]{40}$'){throw 'Exact candidate unavailable for local task.'}
                            $head=$pull.headRefOid;$base=$pull.baseRefOid
                        }
                        # No abandoned claim may be transferred while a worker
                        # still holds the ordinary issue lock.
                        $workerLock=Enter-Lock $item.Key
                        if(!$workerLock){continue}
                        try {
                            if(!$pull -and $phase -cin 'implementation','repair'){$pull=Get-OpenPR $item.Repo $item.Number}
                            $scopeState=Read-IssueExecutionState $executionRoot $item.Repo $item.Number
                            $eligibility=Get-DispatcherIssueEligibility $item $pull $scopeState $locks
                            $preparedId=if($item.PSObject.Properties['PreparedTask']){[string]$item.PreparedTask}else{''}
                            $execution=Open-IssueExecutionAttempt $executionRoot $item.Repo $item.Number $phase $item.Priority $executionActor $head $base -RecoverAbandoned -PreparedTask $preparedId -Eligibility $eligibility
                            $routeBinding=New-TaskRoutingBinding $queuedModelRoutingMode $modelRoutingPolicy $modelAdmissionJson
                            Register-IssueExecutionLaunch $executionRoot $execution $state $dir $routeBinding
                        }
                        finally {$workerLock.Dispose()}
                        $claimContext=ConvertTo-Json -InputObject @{actor=$execution.actor;fence=$execution.fence} -Compress
                        $taskContext=ConvertTo-Json -InputObject $execution.context -Compress
                    }catch{Write-Warning "Local execution claim deferred $($item.Key): $_";Register-ExecutionPersistenceRetry $item;continue}
                }
            }
            try {
                $job = Start-Job -ScriptBlock { param($scriptFile) & $scriptFile @args } -ArgumentList "$PSScriptRoot/worker.ps1",$ConfigPath,$item.Repo,$item.Number,$checkout,$dir,$cancel,$selectedProvider,$Mode,$allowCloudFallback,$allowHybridReview,$allowAutoMerge,$allowErrorTriage,$maxTriageAgents,$allowPaidReview,$item.Kind,$item.Priority,$taskContext,$claimContext,$modelAdmissionJson,$queuedModelRoutingMode
            }catch{
                if($execution){
                    try{$null=Close-IssueExecutionAttempt $executionRoot $execution 'failed'}
                    catch{Write-Warning "Local execution persistence after launch failure: $_";Register-ExecutionPersistenceRetry $item}
                }
                throw
            }
            $executionRetries.Remove($item.Key)
            $active[$item.Key] = @{Job=$job; Item=$item; Dir=$dir; Start=[datetime]::UtcNow;Execution=$execution}
            Write-Host "Started $($item.Repo)#$($item.Number) | $dir"
        }
        if ([datetime]::UtcNow -ge $refresh) {
            $rows = @(foreach ($entry in ($active.Values|Where-Object {Get-WorkflowPool $_.Item.Kind})) {
                $stageFile = Join-Path $entry.Dir 'stage'
                $phase = if (Test-Path $stageFile) { Get-Content $stageFile -ErrorAction SilentlyContinue } else { 'Starting' }
                "$($entry.Item.Repo)#$($entry.Item.Number) $phase $(([datetime]::UtcNow-$entry.Start).ToString('hh\:mm\:ss'))"
            })
            Write-Progress -Id 0 -Activity "IssuePilot | $($rows.Count)/$maxSlots AI workers" -Status "$($active.Count-$rows.Count) model-free | $($queue.Count) queued | $completed completed | $failed errors"
            for ($i=1; $i -le $maxSlots; $i++) {
                if ($i -le $rows.Count) {
                    Write-Progress -Id $i -ParentId 0 -Activity "Agent $i" -Status $rows[$i-1]
                } else { Write-Progress -Id $i -Activity "Agent $i" -Completed }
            }
            $refresh = [datetime]::UtcNow.AddSeconds(1)
        }
        if ($active.Count -or (!$signals -and ($queue.Count -or $deferred -or $Watch -or ($executionEnabled -and @($pendingExecutionClosures.Values|Where-Object {$_.Retries -lt 2}).Count)))) { Start-Sleep -Milliseconds 200 }
    } while ($active.Count -or (!$signals -and ($queue.Count -or $deferred -or $Watch -or ($executionEnabled -and @($pendingExecutionClosures.Values|Where-Object {$_.Retries -lt 2}).Count))))
} finally {
    if ($interactive) { [Console]::TreatControlCAsInput = $previous }
    Write-Progress -Activity IssuePilot -Completed
}
if (!$DryRun) { Write-Host "$completed completed | $failed errors" }
if ($failed) { exit 1 }

#requires -Version 7.0
[CmdletBinding()]
param(
    [string] $ConfigPath = (Join-Path $PSScriptRoot 'implement.local.json'),
    [switch] $Local,
    [string] $Repo,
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
$maxTriageAgents=if($cfg.PSObject.Properties['maxTriageAgents']){[int]$cfg.maxTriageAgents}else{3}
if($maxTriageAgents -notin 1..5){throw 'maxTriageAgents must be 1 through 5.'}
if((!$allowErrorTriage -or $Mode -eq 'Review') -and (!$allowHybridReview -or $Mode -eq 'Implement')){$maxTriageAgents=0}
$maxSlots=[int]$cfg.maxAgents+$maxTriageAgents
if($maxTriageAgents){Write-Host "Concurrency: one implementation agent, up to $maxTriageAgents independent cloud triage agents."}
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
if ($Repo) { Assert-Repository $Repo }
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
    $scopes = if ($Repo) { "repo:$Repo" } else {
        foreach ($owner in $cfg.owners) {
            if ($owner -notmatch '^[a-z0-9-]+$') { throw "Invalid owner: $owner" }
            if (!$ownerTypes.ContainsKey($owner)) {
                $type = Invoke-Checked gh @('api',"users/$owner",'--jq','.type')
                $ownerTypes[$owner] = if ($type -eq 'Organization') { 'org' } else { 'user' }
            }
            "$($ownerTypes[$owner]):$owner"
        }
    }
    $searchLabels = @($labels.review,$labels.implement,$labels.approved,$labels.inProgress,$labels.changes,$labels.human)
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
function Get-Queue {
    if (!$DryRun) {Publish-PendingReviewFollowups $Repo $locks $labels.implement @($cfg.owners)}
    $seen = @{}
    foreach ($item in (Find-Issues)) {
        if ($item.PSObject.Properties['pull_request']) { continue }
        $name = $item.repository_url -replace '^https://api.github.com/repos/',''
        Assert-Repository $name
        if ($Repo -and $Repo -ne $name) { continue }
        if (!$Repo -and $name.Split('/')[0] -notin $cfg.owners) { continue }
        $key = Get-Key $name $item.number
        if ($seen[$key] -or $active.ContainsKey($key)) { continue }
        $seen[$key] = $true
        try {
            $kind = Get-JobKind $item $name
            if (!$kind -or !(Test-JobMode $kind $Mode)) { continue }
            if ($kind -ne 'closed' -and (Test-Blocked $item $name)) { Write-Host "Blocked: $name#$($item.number)"; continue }
            [pscustomobject]@{Key=$key; Repo=$name; Number=$item.number; Title=$item.title; Kind=$kind
                Priority=(Get-JobPriority $kind @($item.labels.name)); Created=[datetime]$item.created_at
                ExecutionPriority=if('priority-high' -in @($item.labels.name)){'high'}elseif('priority-low' -in @($item.labels.name)){'low'}else{'normal'}}
        } catch { Write-Warning "$name#$($item.number) skipped: $_"; $script:failed++ }
    }
}

$active = @{}
$queue = [Collections.Generic.Queue[object]]::new()
$completed = $failed = $signals = 0
$nextScan = [datetime]::MinValue
$refresh = [datetime]::MinValue
$deferred = $false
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
            if ($entry.Job.State -in 'Running','NotStarted') { continue }
            $attemptOutcome='completed'
            try {
                Receive-Job $entry.Job -ErrorAction Stop | Out-Host
                if ($entry.Job.State -ne 'Completed') { throw $entry.Job.State }
                if (Test-Path -LiteralPath (Join-Path $entry.Dir 'paused')) { $deferred = $true; $attemptOutcome='deferred' }
                else {
                    $completed++
                    if (Test-Path -LiteralPath (Join-Path $entry.Dir 'pipeline-next')) {
                        $next = Get-Content -LiteralPath (Join-Path $entry.Dir 'pipeline-next') -TotalCount 1
                        if ($Mode -eq 'Pipeline' -or ($Mode -in 'Implement','All' -and $next -in 'error-repair','error-triage') -or ($Mode -in 'Review','All' -and $next -in 'cloud-review','review','ci-gate')) { $deferred = $true }
                    }
                }
            } catch {
                $attemptOutcome='failed'
                $failed++; Write-Warning "$id failed: $_"
                if ($allowErrorTriage -and (Test-Path -LiteralPath (Join-Path $entry.Dir 'pipeline-next')) -and (Get-Content -LiteralPath (Join-Path $entry.Dir 'pipeline-next') -TotalCount 1) -eq 'error-triage') { $deferred=$true }
            }
            if($entry.Execution){
                try {$null=Close-IssueExecutionAttempt $executionRoot $entry.Execution $attemptOutcome}
                catch { $failed++; Write-Warning "Local execution state could not record $id : $_" }
            }
            Remove-Job $entry.Job
            $active.Remove($id)
        }
        $pause = if ($selectedProvider -eq 'Codex' -and !$DryRun -and !$signals) { Get-BlockingUsagePause }
        if ($pause) {
            if(!$lastPause -and $allowAutoMerge){$nextScan=[datetime]::UtcNow}
            $deferred = $true
            $notice = if (Test-UsageProbe $pause) { 'Waiting for the single quota recovery probe.' }
                else { "Codex paused until $([DateTimeOffset]::FromUnixTimeSeconds($pause.resumeAt).ToLocalTime().ToString('f'))." }
            if ($notice -ne $lastPause) { Write-Host $notice; $lastPause = $notice }
        } elseif ($lastPause) {
            Write-Host 'Codex quota pause elapsed; resuming pending work.'
            $lastPause = $null
        }
        if (!$signals -and ((!$pause -and ($deferred -or [datetime]::UtcNow -ge $nextScan)) -or
            ($pause -and $allowAutoMerge -and [datetime]::UtcNow -ge $nextScan))) {
            try {
                $items = @(Get-Queue | Sort-Object Priority,Created,Key)
                $deferred = [bool]$pause
                $queue.Clear()
                foreach ($item in $items) {
                    if($pause -and $item.Kind -notin 'ci-gate','closed'){continue}
                    if($executionEnabled){
                        $phase=Get-IssueExecutionPhase $item.Kind
                        if($phase){
                            $prepareLock=Enter-Lock $item.Key
                            if(!$prepareLock){continue}
                            try {
                                $head=$base=''
                                if($phase -cin 'review','merge'){
                                    $pull=Get-OpenPR $item.Repo $item.Number
                                    if(!$pull -or $pull.headRefOid -cnotmatch '^[a-f0-9]{40}$' -or $pull.baseRefOid -cnotmatch '^[a-f0-9]{40}$'){throw 'Exact candidate unavailable.'}
                                    $head=$pull.headRefOid;$base=$pull.baseRefOid
                                }
                                $existing=Read-IssueExecutionState $executionRoot $item.Repo $item.Number
                                if($existing.claim){
                                    if(!(Test-AbandonedIssueExecutionClaim $existing.claim)){continue}
                                    # Recovery is performed at safe dispatch under the worker lock.
                                }else{
                                    $prepared=Prepare-IssueExecutionTask $executionRoot $item.Repo $item.Number $phase $item.ExecutionPriority $executionActor $head $base
                                    $item|Add-Member NoteProperty PreparedTask $prepared.task -Force
                                }
                            }catch{Write-Warning "Local queue preparation deferred $($item.Key): $_";continue}
                            finally{$prepareLock.Dispose()}
                        }
                    }
                    $queue.Enqueue($item)
                    Write-Host "$($item.Kind) $($item.Repo)#$($item.Number) $($item.Title)"
                }
                if (!$queue.Count) { Write-Host 'No eligible issues.' }
            } catch { if (!$Watch) { throw }; Write-Warning "Scan failed: $_" }
            $nextScan = if ($Watch -or $pause) { [datetime]::UtcNow.AddSeconds($cfg.pollSeconds) } else { [datetime]::MaxValue }
            if ($DryRun) { break }
        }
        $remaining=$queue.Count
        while (!$signals -and $queue.Count -and $remaining -gt 0) {
            $remaining--
            $item = $queue.Dequeue()
            if ($selectedProvider -eq 'Codex' -and (Get-BlockingUsagePause) -and $item.Kind -notin 'ci-gate','closed') { $deferred = $true; continue }
            $activeKinds=@($active.Values|ForEach-Object {$_.Item.Kind})
            if (!(Test-JobCapacity $item.Kind $activeKinds $selectedProvider $cfg.maxAgents $maxTriageAgents)) { $queue.Enqueue($item); continue }
            # Ready repair work outranks ordinary implementation. Let short-lived triage
            # finish first, but do not starve local work during a hosted quota pause.
            if ($item.Kind -in 'implement','recover','merge-conflict' -and $allowErrorTriage -and ($activeKinds -contains 'triage' -or @($queue|Where-Object Kind -eq 'triage').Count) -and !(Get-BlockingUsagePause)) { $queue.Enqueue($item); continue }
            $dir = Join-Path $run "$($item.Key)-$([guid]::NewGuid().ToString('N'))"
            $execution=$null
            $taskContext=''
            $claimContext=''
            if($executionEnabled){
                $phase=Get-IssueExecutionPhase $item.Kind
                if($phase){
                    try {
                        $head=$base=''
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
                            $preparedId=if($item.PSObject.Properties['PreparedTask']){[string]$item.PreparedTask}else{''}
                            $execution=Open-IssueExecutionAttempt $executionRoot $item.Repo $item.Number $phase $item.ExecutionPriority $executionActor $head $base -RecoverAbandoned -PreparedTask $preparedId
                        }
                        finally {$workerLock.Dispose()}
                        $claimContext=ConvertTo-Json -InputObject @{actor=$execution.actor;fence=$execution.fence} -Compress
                        $taskContext=ConvertTo-Json -InputObject $execution.context -Compress
                    }catch{Write-Warning "Local execution claim deferred $($item.Key): $_";continue}
                }
            }
            try {
                $job = Start-Job -ScriptBlock { param($scriptFile) & $scriptFile @args } -ArgumentList "$PSScriptRoot/worker.ps1",$ConfigPath,$item.Repo,$item.Number,$checkout,$dir,$cancel,$selectedProvider,$Mode,$allowCloudFallback,$allowHybridReview,$allowAutoMerge,$allowErrorTriage,$maxTriageAgents,$allowPaidReview,$taskContext,$claimContext
            }catch{
                if($execution){$null=Close-IssueExecutionAttempt $executionRoot $execution 'failed'}
                throw
            }
            $active[$item.Key] = @{Job=$job; Item=$item; Dir=$dir; Start=[datetime]::UtcNow;Execution=$execution}
            Write-Host "Started $($item.Repo)#$($item.Number) | $dir"
        }
        if ([datetime]::UtcNow -ge $refresh) {
            $rows = @(foreach ($entry in $active.Values) {
                $stageFile = Join-Path $entry.Dir 'stage'
                $phase = if (Test-Path $stageFile) { Get-Content $stageFile -ErrorAction SilentlyContinue } else { 'Starting' }
                "$($entry.Item.Repo)#$($entry.Item.Number) $phase $(([datetime]::UtcNow-$entry.Start).ToString('hh\:mm\:ss'))"
            })
            Write-Progress -Id 0 -Activity "IssuePilot | $($active.Count)/$maxSlots active" -Status "$($queue.Count) queued | $completed completed | $failed errors"
            for ($i=1; $i -le $maxSlots; $i++) {
                if ($i -le $rows.Count) {
                    Write-Progress -Id $i -ParentId 0 -Activity "Agent $i" -Status $rows[$i-1]
                } else { Write-Progress -Id $i -Activity "Agent $i" -Completed }
            }
            $refresh = [datetime]::UtcNow.AddSeconds(1)
        }
        if ($active.Count -or (!$signals -and ($deferred -or $Watch))) { Start-Sleep -Milliseconds 200 }
    } while ($active.Count -or (!$signals -and ($queue.Count -or $deferred -or $Watch)))
} finally {
    if ($interactive) { [Console]::TreatControlCAsInput = $previous }
    Write-Progress -Activity IssuePilot -Completed
}
if (!$DryRun) { Write-Host "$completed completed | $failed errors" }
if ($failed) { exit 1 }

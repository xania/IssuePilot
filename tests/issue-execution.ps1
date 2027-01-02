$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../issue-execution.ps1"
. "$PSScriptRoot/../issue-execution-dispatch.ps1"
$script:failAt=0
function Move-StateFileWithRetry($Source,$Destination){
    if($script:failAt -gt 0){$script:failAt--;if($script:failAt -eq 0){throw 'injected atomic persistence failure'}}
    [IO.File]::Move($Source,$Destination,$true)
}
function Assert-Throws([scriptblock]$Action){$caught=$false;try{& $Action|Out-Null}catch{$caught=$true};if(!$caught){throw 'Expected rejection.'}}
$root=Join-Path ([IO.Path]::GetTempPath()) ('issue-execution-test-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory $root
try{
    $state=Read-IssueExecutionState $root 'fixture/alpha' 4
    $actor=New-IssueExecutionActorId; $other=New-IssueExecutionActorId
    $competing=Claim-IssueExecutionState $state $other
    $state=Claim-IssueExecutionState $state $actor
    Write-IssueExecutionState $root $state 0 $actor
    Assert-Throws {Write-IssueExecutionState $root $competing 0 $other}
    Assert-Throws {Claim-IssueExecutionState $state $other}
    $fence=$state.fence
    $one=New-IssueTaskEvent 'e1' 't1' implementation queued normal -Summary 'First implementation'
    $two=New-IssueTaskEvent 'e2' 't2' review queued high ('a'*40) ('b'*40) 'Review candidate'
    $added=Add-IssueExecutionEvent $state $one $actor $fence
    Write-IssueExecutionState $root $added 1 $actor
    # Restart between event persistence and cursor advancement.
    $restored=Read-IssueExecutionState $root 'fixture/alpha' 4
    if($restored.cursor -ne 0 -or @(Get-IssueExecutionPendingEvents $restored).Count -ne 1){throw 'Pending event lost after restart.'}
    $advanced=Advance-IssueExecutionCursor $restored $actor $fence
    if($advanced.cursor -ne 1 -or $advanced.tasks.Count -ne 1 -or @(Get-IssueExecutionPendingEvents $advanced).Count){throw 'Cursor advancement failed.'}
    Write-IssueExecutionState $root $advanced 2 $actor
    $duplicate=Add-IssueExecutionEvent $advanced $one $actor $fence
    if($duplicate.revision -ne $advanced.revision -or $duplicate.events.Count -ne 1){throw 'Duplicate event replayed.'}
    Assert-Throws {Add-IssueExecutionEvent $advanced (New-IssueTaskEvent 'e1' 'other' implementation queued) $actor $fence}
    $added=Add-IssueExecutionEvent $advanced $two $actor $fence
    Write-IssueExecutionState $root $added 3 $actor
    Assert-Throws {Write-IssueExecutionState $root $added 3 $actor}
    $advanced=Advance-IssueExecutionCursor (Read-IssueExecutionState $root 'fixture/alpha' 4) $actor $fence
    Write-IssueExecutionState $root $advanced 4 $actor
    $claimed=Add-IssueExecutionEvent $advanced (New-IssueTaskEvent 'e3' 't2' review claimed high ('a'*40) ('b'*40) 'Review in progress') $actor $fence
    Write-IssueExecutionState $root $claimed 5 $actor
    $advanced=Advance-IssueExecutionCursor (Read-IssueExecutionState $root 'fixture/alpha' 4) $actor $fence
    Write-IssueExecutionState $root $advanced 6 $actor
    if($advanced.cursor -ne 3 -or $advanced.tasks.Count -ne 2 -or ($advanced.tasks|Where-Object id -ceq 't1').status -ne 'queued'){throw 'Cursor skipped unrelated pending task.'}
    $context=Get-IssueExecutionTask $advanced 't2'
    if($context.repository -cne 'fixture/alpha' -or $context.issue -ne 4 -or $context.task -cne 't2' -or $context.status -ne 'claimed' -or ($context|ConvertTo-Json -Compress) -match 't1|First implementation|events'){throw 'Context escaped task scope.'}
    $wrong=Add-IssueExecutionEvent $advanced (New-IssueTaskEvent 'e4' 't2' review completed high ('c'*40) ('b'*40)) $actor $fence
    Assert-Throws {Advance-IssueExecutionCursor $wrong $actor $fence}
    if((Read-IssueExecutionState $root 'fixture/alpha' 4).cursor -ne 3){throw 'Invalid event advanced durable cursor.'}
    $unrelated=Read-IssueExecutionState $root 'fixture/beta' 4
    if($unrelated.events.Count -or $unrelated.tasks.Count){throw 'Repository issue identities not isolated.'}
    Assert-Throws {Get-IssueExecutionPath $root 'fixture/..' 4}
    Assert-Throws {Add-IssueExecutionEvent $advanced $one $other $fence}
    $released=Release-IssueExecutionState $advanced $actor $fence
    Write-IssueExecutionState $root $released $advanced.revision $actor
    $newOwner=Claim-IssueExecutionState $released $other
    Write-IssueExecutionState $root $newOwner $released.revision $other
    Assert-Throws {Add-IssueExecutionEvent $newOwner $one $actor $fence}
    Assert-Throws {Write-IssueExecutionState $root $released $advanced.revision $actor}
    if($newOwner.fence -ne $fence+1){throw 'Claim fencing did not advance.'}
    # Real cross-process race: both contenders read revision zero before
    # either claim is persisted. Exactly one compare-and-replace succeeds.
    $module=(Resolve-Path -LiteralPath "$PSScriptRoot/../issue-execution.ps1").Path
    $go=Join-Path $root 'go'
    $contenders=@(New-IssueExecutionActorId;New-IssueExecutionActorId)
    $jobs=@(foreach($id in $contenders){
        Start-Job -ArgumentList $module,$root,$id,$go -ScriptBlock {
            param($ModulePath,$Root,$Id,$Go)
            $ErrorActionPreference='Stop'
            Set-StrictMode -Version Latest
            . $ModulePath
            $script:failAt=0
function Move-StateFileWithRetry($Source,$Destination){
    if($script:failAt -gt 0){$script:failAt--;if($script:failAt -eq 0){throw 'injected atomic persistence failure'}}
    [IO.File]::Move($Source,$Destination,$true)
}
            $initial=Read-IssueExecutionState $Root 'fixture/race' 77
            $candidate=Claim-IssueExecutionState $initial $Id
            [IO.File]::WriteAllText((Join-Path $Root "$Id.ready"),'ready')
            $deadline=[datetime]::UtcNow.AddSeconds(30)
            while(!(Test-Path -LiteralPath $Go)){
                if([datetime]::UtcNow -gt $deadline){throw 'Race barrier timed out.'}
                Start-Sleep -Milliseconds 25
            }
            try { Write-IssueExecutionState $Root $candidate 0 $Id; "WON:$Id" }
            catch { "LOST:$Id" }
        }
    })
    try{
        $deadline=[datetime]::UtcNow.AddSeconds(30)
        while(@($contenders|Where-Object {Test-Path -LiteralPath (Join-Path $root "$_.ready")}).Count -ne 2){
            if([datetime]::UtcNow -gt $deadline -or @($jobs|Where-Object State -in 'Failed','Stopped').Count){throw 'Race contenders did not reach barrier.'}
            Start-Sleep -Milliseconds 25
        }
        [IO.File]::WriteAllText($go,'go')
        $null=$jobs|Wait-Job -Timeout 30
        if(@($jobs|Where-Object State -ne 'Completed').Count){throw 'Race test job incomplete.'}
        $results=@($jobs|Receive-Job)
        $winner=@($results|Where-Object {$_ -like 'WON:*'})
        if($winner.Count -ne 1 -or @($results|Where-Object {$_ -like 'LOST:*'}).Count -ne 1){throw 'Cross-process claim did not have exactly one winner.'}
        $claimed=Read-IssueExecutionState $root 'fixture/race' 77
        if($claimed.claim.actor -cne $winner[0].Substring(4) -or $claimed.fence -ne 1 -or $claimed.revision -ne 1){throw 'Durable claim does not match race winner.'}
    }finally{
        foreach($job in $jobs){if($job.State -in 'Running','NotStarted'){Stop-Job $job};Remove-Job $job}
    }
    $dispatch=Open-IssueExecutionAttempt $root 'fixture/dispatch' 12 implementation high $actor
    Assert-Throws {Open-IssueExecutionAttempt $root 'fixture/dispatch' 12 implementation high $other}
    $finished=Close-IssueExecutionAttempt $root $dispatch completed
    if($finished.claim -or $finished.cursor -ne 3 -or $finished.tasks[0].status -cne 'completed'){throw 'Dispatch completion did not persist/release the claim.'}
    $review=Open-IssueExecutionAttempt $root 'fixture/dispatch' 12 review high $other ('a'*40) ('b'*40)
    if($review.context.task -eq $dispatch.context.task -or $review.fence -le $dispatch.fence){throw 'Next same-issue task reused the prior identity.'}
    Assert-Throws {Close-IssueExecutionAttempt $root $dispatch completed}
    $done=Close-IssueExecutionAttempt $root $review deferred
    if($done.claim -or $done.cursor -ne 6 -or $done.tasks.Count -ne 2 -or $done.tasks[1].status -cne 'deferred'){throw 'Deferred review attempt not preserved.'}
    # Real abandoned dispatcher process, not a fabricated timestamp or PID.
    # Both race children have exited, so the just-released job's claim may
    # actually be abandoned. Use an independent live owner to test refusal.
    $live=Open-IssueExecutionAttempt $root 'fixture/live' 13 implementation normal $actor
    Assert-Throws {Open-IssueExecutionAttempt $root 'fixture/live' 13 implementation normal $other -RecoverAbandoned}
    $null=Close-IssueExecutionAttempt $root $live completed
    $dispatcherModule=(Resolve-Path -LiteralPath "$PSScriptRoot/../issue-execution-dispatch.ps1").Path
    $crashed=Start-Job -ArgumentList $module,$dispatcherModule,$root -ScriptBlock {
        param($ModulePath,$DispatcherPath,$Root)
        $ErrorActionPreference='Stop'
        . $ModulePath
        . $DispatcherPath
        $script:failAt=0
function Move-StateFileWithRetry($Source,$Destination){
    if($script:failAt -gt 0){$script:failAt--;if($script:failAt -eq 0){throw 'injected atomic persistence failure'}}
    [IO.File]::Move($Source,$Destination,$true)
}
        $id=New-IssueExecutionActorId
        Open-IssueExecutionAttempt $Root 'fixture/dead' 17 implementation high $id
    }
    try{
        $null=$crashed|Wait-Job -Timeout 30
        if($crashed.State -ne 'Completed'){throw 'Crash fixture did not create claim.'}
        $prior=$crashed|Receive-Job -ErrorAction Stop
    }finally{if($crashed.State -in 'Running','NotStarted'){Stop-Job $crashed};Remove-Job $crashed}
    $dead=Read-IssueExecutionState $root 'fixture/dead' 17
    if(!(Test-AbandonedIssueExecutionClaim $dead.claim)){throw 'Actual exited dispatcher was not proven abandoned.'}
    # The production caller holds its ordinary worker lock; this synthetic
    # issue has no worker. Transfer rejects any still-live actor.
    $resumed=Open-IssueExecutionAttempt $root 'fixture/dead' 17 implementation high $other -RecoverAbandoned
    $recovered=Read-IssueExecutionState $root 'fixture/dead' 17
    if($recovered.tasks.Count -ne 1 -or $recovered.tasks[0].status -cne 'claimed' -or $resumed.context.task -cne $prior.context.task -or $resumed.fence -le $prior.fence -or @($recovered.events|Where-Object kind -ceq 'technical-deferred').Count -ne 1){throw 'Abandoned task identity was not preserved.'}
    Assert-Throws {Close-IssueExecutionAttempt $root $prior completed}
    $null=Close-IssueExecutionAttempt $root $resumed completed
    # Discovery persists a queue entry before job start, not just an attempt.
    $q1=Prepare-IssueExecutionTask $root 'fixture/queued' 66 implementation normal $actor
    $snapshot=Read-IssueExecutionState $root 'fixture/queued' 66
    $q2=Prepare-IssueExecutionTask $root 'fixture/queued' 66 implementation normal $other
    $unchanged=Read-IssueExecutionState $root 'fixture/queued' 66
    if($q1.task -cne $q2.task -or $snapshot.revision -ne $unchanged.revision -or $unchanged.cursor -ne 1 -or $unchanged.claim){throw 'Discovery replay produced duplicate queue events.'}
    $q3=Prepare-IssueExecutionTask $root 'fixture/queued' 66 implementation high $other
    $current=Read-IssueExecutionState $root 'fixture/queued' 66
    if($q3.task -eq $q1.task -or $current.tasks[0].status -ne 'cancelled' -or $current.tasks[1].status -ne 'queued'){throw 'Changed eligibility not reflected in local queue.'}
    $opened=Open-IssueExecutionAttempt $root 'fixture/queued' 66 implementation high $actor -PreparedTask $q3.task
    if($opened.context.task -cne $q3.task){throw 'Dispatcher created a second task instead of using pending queue entry.'}
    $null=Close-IssueExecutionAttempt $root $opened completed
    $selection=[pscustomobject]@{phase='review';priority='high';head=('a'*40);base=('b'*40)}
    $pull=[pscustomobject]@{headRefOid=('a'*40);baseRefOid=('b'*40)}
    if(!(Test-IssueExecutionSelection $selection 'cloud-review' @('priority-high') $pull)){throw 'Current scoped review rejected.'}
    if(Test-IssueExecutionSelection $selection 'implement' @('priority-high') $pull){throw 'Stale phase may execute.'}
    if(Test-IssueExecutionSelection $selection 'review' @() $pull){throw 'Stale priority may execute.'}
    $pull.baseRefOid=('c'*40)
    if(Test-IssueExecutionSelection $selection 'review' @('priority-high') $pull){throw 'Stale base may execute.'}
    $index=Read-IssueExecutionState $root 'fixture/queued' 66
    if(@(Get-IssueExecutionOpenTasks $index).Count -ne 0 -or $index.tasks.Count -ne 2){throw 'Completed tasks leaked into compact queue.'}
    $open=Read-IssueExecutionState $root 'fixture/dispatch' 12
    if(@(Get-IssueExecutionOpenTasks $open).Count -ne 1 -or $open.openTasks[0].status -cne 'deferred'){throw 'Pending projection lost deferred task.'}
    $legacy=Copy-IssueExecutionState $open
    $legacy.PSObject.Properties.Remove('openTasks')
    if(@(Get-IssueExecutionOpenTasks $legacy).Count -ne 1){throw 'Legacy migration lost pending task.'}
    $labels=@{review='agent-review';approved='agent-approved';implement='implement'}
    $observed=[pscustomobject]@{state='open';labels=@([pscustomobject]@{name='agent-review'})}
    if((Get-IssueExecutionMilestone $observed $labels) -cne 'review'){throw 'Observed milestone not recorded.'}
    $observed.labels+=@([pscustomobject]@{name='agent-approved'})
    if((Get-IssueExecutionMilestone $observed $labels) -cne 'ambiguous'){throw 'Conflicting milestone not distinguished.'}
    $observed.state='closed'
    if((Get-IssueExecutionMilestone $observed $labels) -cne 'closed'){throw 'Closed issue not recognized.'}
    $script:failAt=2
    Assert-Throws {Prepare-IssueExecutionTask $root 'fixture/fault' 70 implementation normal $actor}
    $stranded=Read-IssueExecutionState $root 'fixture/fault' 70
    if(!$stranded.claim -or $stranded.claim.actor -cne $actor){throw 'Fault did not strand own claim.'}
    Assert-Throws {Repair-IssueExecutionOwnedClaim $root $stranded $other}
    $repaired=Repair-IssueExecutionOwnedClaim $root $stranded $actor
    if($repaired.claim){throw 'Own claim not safely released.'}
    $attempt=Open-IssueExecutionAttempt $root 'fixture/fault' 70 implementation normal $actor
    $script:failAt=2
    Assert-Throws {Close-IssueExecutionAttempt $root $attempt completed}
    $stranded=Read-IssueExecutionState $root 'fixture/fault' 70
    if($stranded.cursor -ge $stranded.events.Count){throw 'Fault did not leave unapplied outcome.'}
    $repaired=Repair-IssueExecutionOwnedClaim $root $stranded $actor
    if($repaired.claim -or $repaired.cursor -ne $repaired.events.Count -or $repaired.tasks[-1].status -cne 'completed'){throw 'Completed outcome lost during own recovery.'}
    $null=Close-IssueExecutionAttempt $root $attempt completed
    $bad=Copy-IssueExecutionState $open
    $bad.openTasks=@()
    Assert-Throws {Get-IssueExecutionOpenTasks $bad}
    $bad=Copy-IssueExecutionState $open
    $bad.openTasks[0].priority='low'
    Assert-Throws {Get-IssueExecutionOpenTasks $bad}
    $bad=Copy-IssueExecutionState $open
    $bad.openTasks+=@($bad.openTasks[0])
    Assert-Throws {Get-IssueExecutionOpenTasks $bad}
    $attempt=Open-IssueExecutionAttempt $root 'fixture/terminal' 71 implementation normal $actor
    $script:failAt=2
    Assert-Throws {Close-IssueExecutionAttempt $root $attempt completed closed}
    $finished=Close-IssueExecutionAttempt $root $attempt completed closed
    if($finished.claim -or $finished.tasks[-1].status -cne 'completed' -or $finished.cursor -ne $finished.events.Count){throw 'Terminal completion retry did not replay and release.'}
    $same=Close-IssueExecutionAttempt $root $attempt completed closed
    if($same.revision -ne $finished.revision){throw 'Completion retry not idempotent.'}
    $terminal=Open-IssueExecutionAttempt $root 'fixture/terminal' 72 implementation normal $actor
    $otherScope=Open-IssueExecutionAttempt $root 'other/repo' 72 implementation normal $other
    $claims=@(Get-IssueExecutionClaimCandidates $root @('fixture/terminal') @('fixture','other') 72)
    if($claims.Count -ne 1 -or $claims[0].repository -cne 'fixture/terminal'){throw 'Terminal claim scan escaped scope.'}
    $null=Repair-IssueExecutionOwnedClaim $root (Read-IssueExecutionState $root 'fixture/terminal' 72) $actor
    $null=Close-IssueExecutionAttempt $root $otherScope completed
    $terminalChild=Start-Job -ArgumentList $module,$dispatcherModule,$root -ScriptBlock {
        param($ModulePath,$DispatcherPath,$Root)
        $ErrorActionPreference='Stop'
        . $ModulePath
        . $DispatcherPath
        function Move-StateFileWithRetry($Source,$Destination){[IO.File]::Move($Source,$Destination,$true)}
        Open-IssueExecutionAttempt $Root 'fixture/terminal' 73 implementation normal (New-IssueExecutionActorId)
    }
    try{
        $null=$terminalChild|Wait-Job -Timeout 30
        if($terminalChild.State -ne 'Completed'){throw 'Terminal crash fixture did not create claim.'}
        $prior=$terminalChild|Receive-Job -ErrorAction Stop
    }finally{if($terminalChild.State -in 'Running','NotStarted'){Stop-Job $terminalChild};Remove-Job $terminalChild}
    $claims=@(Get-IssueExecutionClaimCandidates $root @('fixture/terminal') @('fixture') 73)
    if($claims.Count -ne 1 -or !(Test-AbandonedIssueExecutionClaim $claims[0].claim)){throw 'Abandoned terminal claim missing.'}
    $terminalState=Repair-IssueExecutionAbandonedClaim $root (Read-IssueExecutionState $root 'fixture/terminal' 73) $actor
    if($terminalState.claim -or $terminalState.tasks[-1].status -cne 'deferred' -or $terminalState.fence -le $prior.fence){throw 'Terminal claim did not reconcile safely.'}
    $retry=Open-IssueExecutionAttempt $root 'fixture/terminal' 74 implementation normal $actor
    foreach($failure in 1..2){
        $script:failAt=1
        Assert-Throws {Close-IssueExecutionAttempt $root $retry completed review}
        $pending=Read-IssueExecutionState $root 'fixture/terminal' 74
        if(!$pending.claim -or $pending.tasks[-1].status -cne 'claimed'){throw 'Unpersisted known completion was cancelled.'}
    }
    $finished=Close-IssueExecutionAttempt $root $retry completed review
    if($finished.claim -or $finished.tasks[-1].status -cne 'completed'){throw 'Known completion lost after two persistence failures.'}
    # Stale PID reuse is proven by a distinct start identity, never merely age.
    $pidClaim=New-IssueExecutionClaimRecord $actor 1
    if(Test-AbandonedIssueExecutionClaim $pidClaim){throw 'Live process was considered abandoned'}
    $pidClaim.processStartTicks--
    if(!(Test-AbandonedIssueExecutionClaim $pidClaim)){throw 'Reused PID not detected'}
    $first=Open-IssueExecutionAttempt $root 'fixture/interrupt' 75 review normal $actor ('a'*40) ('b'*40)
    $saved=Close-IssueExecutionAttempt $root $first interrupted review
    if($saved.claim -or $saved.tasks[0].status -cne 'deferred' -or $saved.events[-1].kind -cne 'technical-deferred'){throw 'Technical review interruption classified incorrectly'}
    $pending=Prepare-IssueExecutionTask $root 'fixture/interrupt' 75 review normal $other ('a'*40) ('b'*40)
    $second=Open-IssueExecutionAttempt $root 'fixture/interrupt' 75 review normal $other ('a'*40) ('b'*40) -PreparedTask $pending.task
    if($second.context.task -cne $first.context.task -or $second.fence -le $first.fence){throw 'Review retry did not preserve task and fence'}
    $blocked=Close-IssueExecutionAttempt $root $second interrupted review
    if($blocked.claim -or $blocked.tasks.Count -ne 1 -or $blocked.tasks[0].status -cne 'technical-blocked'){throw 'Retry exhaustion did not block technically'}
    Assert-Throws {Prepare-IssueExecutionTask $root 'fixture/interrupt' 75 review high $other ('a'*40) ('b'*40)}
    Assert-Throws {Open-IssueExecutionAttempt $root 'fixture/interrupt' 75 review normal $other ('a'*40) ('b'*40)}
    $newScope=Prepare-IssueExecutionTask $root 'fixture/interrupt' 75 review normal $other ('c'*40) ('b'*40)
    if($newScope.task -ceq $first.context.task){throw 'Changed head reused stale task'}
    $afterQuota=Open-IssueExecutionAttempt $root 'fixture/quota' 76 implementation normal $actor
    $null=Close-IssueExecutionAttempt $root $afterQuota deferred implement
    $nextQuota=Open-IssueExecutionAttempt $root 'fixture/quota' 76 implementation normal $other
    if($nextQuota.context.task -cne $afterQuota.context.task){throw 'Quota deferral lost task identity'}
    $quotaState=Close-IssueExecutionAttempt $root $nextQuota interrupted inProgress
    if($quotaState.events[-1].kind -cne 'technical-deferred'){throw 'Quota deferral consumed technical retry budget'}
    # Exercise the actual marker writer and process inspector without loading
    # dispatcher config or contacting GitHub. Age is advisory, never takeover.
    foreach($pair in @(@('worker.ps1','Write-IssueAgentHeartbeat'),@('common.ps1','Test-RecordedProcessIdentity'),@('common.ps1','Get-RecordedHeartbeatTime'),@('common.ps1','Test-RecordedProcess'),@('common.ps1','Test-IssueClaimed'))){
        $tokens=$errors=$null
        $ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "../$($pair[0])"),[ref]$tokens,[ref]$errors)
        if($errors.Count){throw 'Actual process helper could not be parsed'}
        $function=$ast.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $pair[1]},$true)
        if(!$function){throw 'Actual process helper unavailable'}
        . ([scriptblock]::Create($function.Extent.Text))
    }
    $marker=Join-Path $root 'test.agent'
    $record=[ordered]@{pid=$PID;started=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks;machine=[Environment]::MachineName;task=$first.context.task;agentId=$actor;actor=$actor;fence=$first.fence;phase='review';lastHeartbeatAt=''}
    Write-IssueAgentHeartbeat $marker $record
    $savedMarker=Get-Content -LiteralPath $marker -Raw|ConvertFrom-Json
    $freshResult=@(Test-RecordedProcess $marker 3>&1)
    if($freshResult.Count -ne 1 -or $freshResult[0] -ne $true){throw 'Fresh heartbeat incorrectly reported stale'}
    if($savedMarker.task -cne $first.context.task -or $savedMarker.agentId -cne $actor -or $savedMarker.fence -ne $first.fence){throw 'Heartbeat lost agent/task identity'}
    $record.lastHeartbeatAt=[datetime]::UtcNow.AddMinutes(-4).ToString('o')
    $record|ConvertTo-Json -Compress|Set-Content -LiteralPath $marker
    if(!(Test-RecordedProcess $marker)){throw 'Stale heartbeat incorrectly authorized live process takeover'}
    $record.started--
    $record|ConvertTo-Json -Compress|Set-Content -LiteralPath $marker
    if(Test-RecordedProcess $marker){throw 'Stale PID identity considered alive'}
    $record.machine='another-machine'
    $record|ConvertTo-Json -Compress|Set-Content -LiteralPath $marker
    Assert-Throws {Test-RecordedProcess $marker}
    # Actual live child holds issue lock and publishes a marker atomically.
    # A future observation treats it as stale, warns once, never modifies it.
    $activeKey='active-test'
    $activeMarker=Join-Path $root "$activeKey.agent"
    $go=Join-Path $root 'agent-release'
    $heartbeatWriter=(Get-Command Write-IssueAgentHeartbeat).ScriptBlock.ToString()
    $activeChild=Start-Job -ArgumentList $root,$activeKey,$go,$heartbeatWriter -ScriptBlock {
        param($Root,$Key,$Go,$Writer)
        function Move-StateFileWithRetry($Source,$Destination){[IO.File]::Move($Source,$Destination,$true)}
        $lock=[IO.File]::Open((Join-Path $Root "$Key.lock"),'OpenOrCreate','ReadWrite','None')
        try{
            # The real marker writer publishes atomically; Set-Content made a
            # zero-length/incomplete file visible before the parent read it.
            $identity=[ordered]@{pid=$PID;started=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks;machine=[Environment]::MachineName;agentId=[guid]::NewGuid().ToString('N');lastHeartbeatAt=''}
            & ([scriptblock]::Create($Writer)) (Join-Path $Root "$Key.agent") $identity
            $deadline=[datetime]::UtcNow.AddSeconds(30)
            while(!(Test-Path -LiteralPath $Go)){
                if([datetime]::UtcNow -ge $deadline){throw 'Active child fixture timed out'}
                Start-Sleep -Milliseconds 50
            }
        }finally{$lock.Dispose()}
    }
    try{
        $deadline=[datetime]::UtcNow.AddSeconds(20)
        while(!(Test-Path -LiteralPath $activeMarker)){
            if([datetime]::UtcNow -ge $deadline){throw 'Active child did not publish marker'}
            Start-Sleep -Milliseconds 50
        }
        $activeEntry=@{Job=$activeChild}
        # Advance observation time rather than publishing a non-atomic stale
        # marker: this still exercises the actual live stale warning threshold.
        $now=[datetimeoffset]::UtcNow.AddMinutes(4)
        $firstWarning=@(Inspect-ActiveIssueHeartbeat $activeEntry $activeKey $root $now 3>&1)
        $repeatWarning=@(Inspect-ActiveIssueHeartbeat $activeEntry $activeKey $root ($now.AddSeconds(31)) 3>&1)
        if($firstWarning.Count -ne 1 -or [string]$firstWarning[0] -notmatch 'live=True.*held=True.*no takeover'){
            throw "Live stale heartbeat first warning mismatch: count=$($firstWarning.Count); text=$($firstWarning -join '|')"
        }
        if($repeatWarning.Count){throw "Live stale heartbeat warned again: $($repeatWarning -join '|')"}
        if($activeChild.State -ne 'Running'){throw "Live stale heartbeat observer interrupted fixture: state=$($activeChild.State)"}
        if(!(Test-IssueClaimed $activeKey $root)){throw 'Live stale heartbeat observer released issue lock'}
        $original=Get-Content -LiteralPath $activeMarker -Raw
        [IO.File]::WriteAllText($go,'release')
        $null=$activeChild|Wait-Job -Timeout 15
        if($activeChild.State -ne 'Completed'){throw 'Active child was interrupted by observation'}
        $null=Receive-Job $activeChild -ErrorAction Stop
        # Remoting completion alone is not exact process-death evidence.
        Remove-Job $activeChild -Force;$activeChild=$null
        $owner=$original|ConvertFrom-Json -ErrorAction Stop
        $deadline=[datetime]::UtcNow.AddSeconds(10)
        while(Test-RecordedProcessIdentity $owner){
            if([datetime]::UtcNow -ge $deadline){throw 'Exact fixture child did not exit after release'}
            Start-Sleep -Milliseconds 50
        }
        $deadEntry=@{}
        $deadWarning=@(Inspect-ActiveIssueHeartbeat $deadEntry $activeKey $root ($now.AddSeconds(62)) 3>&1)
        if($deadWarning.Count -ne 1 -or [string]$deadWarning[0] -notmatch 'live=False.*held=False.*no takeover' -or
           (Get-Content -LiteralPath $activeMarker -Raw) -cne $original){throw 'Dead marker changed during read-only observation'}
    }finally{
        if($activeChild){
            if($activeChild.State -in 'Running','NotStarted'){[IO.File]::WriteAllText($go,'release');$null=$activeChild|Wait-Job -Timeout 10}
            Remove-Job $activeChild -Force
        }
    }
    'PASS: per-issue durable events, cursor, idempotent replay, exact task identity, scope isolation and atomic revisions.'
}finally{
    $resolved=(Resolve-Path -LiteralPath $root).Path
    if($resolved -eq $root -and $resolved.StartsWith((Join-Path ([IO.Path]::GetTempPath()) 'issue-execution-test-'))){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

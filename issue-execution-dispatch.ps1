. "$PSScriptRoot/technical-hold.ps1"
# Dispatcher orchestration: execution persistence is separate from GitHub
# discovery/verification and model invocation. This pilot records actual
# dispatch attempts without replacing the existing mandatory worker gates.
function Inspect-ActiveIssueHeartbeat($Entry,[string]$Key,[string]$LockDirectory,[datetimeoffset]$Now=[datetimeoffset]::UtcNow) {
    # Observation only: the worker issue lock and normal job completion /
    # abandoned claim gates remain the only route to recovery.
    if($Entry.ContainsKey('HeartbeatCheckAfter') -and $Now -lt $Entry.HeartbeatCheckAfter){return}
    $Entry.HeartbeatCheckAfter=$Now.AddSeconds(30)
    $path=Join-Path $LockDirectory "$Key.agent"
    $markerId='unavailable'
    try{
        $owner=$null
        $present=Test-Path -LiteralPath $path
        if($present){
            $file=Get-Item -LiteralPath $path -ErrorAction Stop
            if($file.Attributes -band [IO.FileAttributes]::ReparsePoint -or $file.Length -gt 4096){throw 'Agent marker unavailable.'}
            $owner=Get-Content -LiteralPath $path -Raw|ConvertFrom-Json -ErrorAction Stop
            $Entry.HeartbeatObserved=$owner
        }elseif($Entry.ContainsKey('HeartbeatObserved')){
            $owner=$Entry.HeartbeatObserved
        }
        # Preparation/verification without an agent has no heartbeat to miss.
        if(!$owner -or !$owner.PSObject.Properties['lastHeartbeatAt']){return}
        $markerId=if($owner.PSObject.Properties['agentId']){[string]$owner.agentId}else{"$($owner.pid):$($owner.started)"}
        if(($Now-(Get-RecordedHeartbeatTime $owner)).TotalSeconds -lt 180){return}
        if($Entry.ContainsKey('HeartbeatWarned') -and $Entry.HeartbeatWarned -ceq $markerId){return}
        $live=Test-RecordedProcessIdentity $owner
        $held=Test-IssueClaimed $Key $LockDirectory
        # A removed marker with a stopped agent can be normal post-model
        # verification; do not raise a false crash warning.
        if(!$present -and !$live){return}
        $Entry.HeartbeatWarned=$markerId
        Write-Warning "$Key heartbeat stale; exact agent process live=$live, worker lock held=$held. Await normal completion/reconciliation; no takeover."
    }catch{
        if(!$Entry.ContainsKey('HeartbeatWarned') -or $Entry.HeartbeatWarned -cne $markerId){
            $Entry.HeartbeatWarned=$markerId
            Write-Warning "$Key agent heartbeat or process/lock identity cannot be verified. Work remains held; no takeover."
        }
    }
}
function Publish-IssueExecutionEvent([string]$Root,$State,$Event,[string]$Actor) {
    $next=Add-IssueExecutionEvent $State $Event $Actor $State.fence
    if($next.revision -ne $State.revision){Write-IssueExecutionState $Root $next $State.revision $Actor}
    $updated=Advance-IssueExecutionCursor $next $Actor $next.fence
    if($updated.revision -ne $next.revision){Write-IssueExecutionState $Root $updated $next.revision $Actor}
    $updated
}
# Atomically commit a terminal handover and its executable successor. Cursor
# projection also completes in this same compare-and-replace, so a crash cannot
# leave a committed completion without the follow-up registration.
function Publish-IssueExecutionSuccessor([string]$Root,$State,$Terminal,[string]$Actor) {
    $next=Add-IssueExecutionEvent $State $Terminal $Actor $State.fence
    $successor=$Terminal.handover.next
    if($successor -and $successor.taskId){
        $existing=@($State.tasks|Where-Object id -ceq $successor.taskId)
        if($existing.Count -gt 1){throw 'Duplicate existing successor task ID.'}
        if($existing.Count){
            if($existing[0].phase -cne $successor.phase -or $existing[0].head -cne $successor.head -or $existing[0].base -cne $successor.base){throw 'Successor identity collision.'}
        }else{
            $role=if($successor.phase -ceq 'review'){'independent-review'}else{'merge-gate'}
            $scope=New-IssueEligibilityScope $role $successor.goalHash $successor.head $successor.base
            $event=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $successor.taskId $successor.phase queued $Terminal.priority $successor.head $successor.base 'Exact dispatcher-validated successor task queued.' -Eligibility $scope
            $next=Add-IssueExecutionEvent $next $event $Actor $State.fence
        }
    }
    $projected=Advance-IssueExecutionCursor $next $Actor $State.fence
    # Each intermediate was a pure in-memory transformation; only the single
    # compare-and-replace below is a storage revision.
    $projected.revision=[long]$State.revision+1
    Write-IssueExecutionState $Root $projected $State.revision $Actor
    $projected
}
function Publish-InterruptedIssueTask([string]$Root,$State,$Task,[string]$Actor,$Handover=$null) {
    # Count only proven technical interruptions, not quota/CI deferrals.
    # A single automatic retry keeps the original task identity and scope.
    $interrupted=@($State.events|Where-Object {$_.task -ceq $Task.id -and $_.kind -ceq 'technical-deferred'}).Count
    $kind=if($interrupted -ge 1){'technical-blocked'}else{'technical-deferred'}
    $summary=if($kind -ceq 'technical-blocked'){'Technical interruption retry exhausted; retained state requires technical diagnosis.'}
             else{'Technical interruption; resume same task after current workflow and candidate revalidation.'}
    $event=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $Task.id $Task.phase $kind $Task.priority $Task.head $Task.base $summary $Handover
    Publish-IssueExecutionEvent $Root $State $event $Actor
}
function Test-CurrentIssueTaskScope($Task,$Eligibility) {
    # An unscoped legacy task cannot be retroactively given a new identity.
    # Preserve its existing pending/recovery semantics.
    if(!$Task.PSObject.Properties['eligibility']){return $true}
    if(!$Eligibility){return $false}
    Test-IssueEligibilityScope $Task.eligibility $Eligibility
}
function Assert-ScopedIssueTaskRepeat($State,$Eligibility,[string]$Phase,[string]$Head,[string]$Base) {
    if(!$Eligibility){
        if(@($State.tasks|Where-Object {$_.PSObject.Properties['eligibility'] -and $_.phase -ceq $Phase -and $_.head -ceq $Head -and $_.base -ceq $Base}).Count){throw 'Current evidence for previously scoped task is unavailable; deterministic reconciliation required.'}
        return
    }
    if($Eligibility.role -ceq 'merge-gate'){return}
    Assert-IssueEligibilityScope $Eligibility
    if($Eligibility.role -cin 'implementation','repair' -and $Eligibility.blocker -ceq 'none'){
        foreach($task in @($State.tasks|Where-Object {$_.PSObject.Properties['eligibility'] -and $_.status -cne 'cancelled'})){
            $old=$task.eligibility
            if($old.role -cin 'implementation','repair' -and $old.goalHash -ceq $Eligibility.goalHash -and
                $old.head -ceq $Eligibility.head -and $old.blocker -cne 'none'){
                throw 'Previously verified correction or repair evidence disappeared on the unchanged candidate; reconcile retained task before model use.'
            }
        }
    }
    foreach($task in @($State.tasks|Where-Object status -in 'completed','failed','technical-blocked')){
        if(!$task.PSObject.Properties['eligibility']){continue}
        $old=$task.eligibility
        if(Test-IssueEligibilityScope $old $Eligibility){throw 'Unchanged scoped task already ended; no repeated model invocation without new verified evidence.'}
        # A base-only update is not proof of recovery from the same failure.
        # A completed approved review can still require existing independent
        # review logic when the base changes and approval cannot be retained.
        if($task.status -cin 'failed','technical-blocked' -and $old.role -ceq $Eligibility.role -and
            $old.goalHash -ceq $Eligibility.goalHash -and $old.head -ceq $Eligibility.head -and $old.blocker -ceq $Eligibility.blocker){
            throw 'Base-only change did not establish recovery from the same scoped failure.'
        }
    }
}
function Assert-IssueTaskRecoveryBudget($State,[string]$Phase,[string]$Head,[string]$Base,[string]$Priority,$Eligibility=$null) {
    if(@($State.tasks|Where-Object {$_.status -ceq 'technical-blocked' -and $_.phase -ceq $Phase -and $_.head -ceq $Head -and $_.base -ceq $Base -and (Test-CurrentIssueTaskScope $_ $Eligibility)}).Count){
        throw 'Technical interruption retry exhausted for this exact task scope; no new paid attempt.'
    }
    foreach($pending in @(Get-IssueExecutionOpenTasks $State|Where-Object {$_.status -ceq 'deferred' -and $_.phase -ceq $Phase -and $_.head -ceq $Head -and $_.base -ceq $Base -and $_.priority -cne $Priority})){
        if(@($State.events|Where-Object {$_.task -ceq $pending.id -and $_.kind -ceq 'technical-deferred'}).Count){
            throw 'Interrupted task priority changed; retained task must be reconciled rather than replaced.'
        }
    }
}
# Persist an exact launch directory before starting a worker. A recovered
# dispatcher claim carries this reference and original fence, never scans
# arbitrary directories or reads model-proposed paths.
function Assert-TaskLaunchPath($Launch,$Task) {
    $keys=@('root','run','worker','task','fence')
    if($Launch.PSObject.Properties['routing']){$keys+=@('routing');Assert-TaskRoutingBinding $Launch.routing}
    if($Launch -isnot [pscustomobject] -or @($Launch.PSObject.Properties).Count -ne $keys.Count -or
        @($keys|Where-Object {$_ -cnotin $Launch.PSObject.Properties.Name}).Count -or $Launch.task -isnot [string] -or
        ($Launch.fence -isnot [long] -and $Launch.fence -isnot [int])){throw 'Invalid launch identity.'}
    if(!$Launch -or $Launch.task -cne $Task.task -or $Launch.fence -le 0 -or
        $Launch.root -isnot [string] -or ![IO.Path]::IsPathFullyQualified($Launch.root) -or
        $Launch.run -isnot [string] -or $Launch.run -cnotmatch '\A[a-f0-9]{32}\z' -or
        $Launch.worker -isnot [string] -or $Launch.worker -cnotmatch ('\A'+[regex]::Escape((Get-Key $Task.repository $Task.issue))+'-[a-f0-9]{32}\z')){
        throw 'Invalid scoped launch reference.'
    }
    $root=[IO.Path]::GetFullPath($Launch.root)
    $path=Join-Path $root "runs/$($Launch.run)/$($Launch.worker)"
    foreach($part in @($root,(Join-Path $root 'runs'),(Join-Path $root "runs/$($Launch.run)"),$path)){
        if(Test-Path -LiteralPath $part){$item=Get-Item -LiteralPath $part -Force;if(!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Untrusted launch directory.'}}
    }
    $path
}
function Register-IssueExecutionLaunch([string]$Root,$Attempt,[string]$StateDirectory,[string]$RunDirectory,$Routing=$null) {
    $task=$Attempt.context
    $state=Read-IssueExecutionState $Root $task.repository $task.issue
    Assert-IssueExecutionClaim $state $Attempt.actor $Attempt.fence
    if($state.claim.PSObject.Properties['launch']){throw 'Worker launch was already registered.'}
    $launch=[pscustomobject]@{root=[IO.Path]::GetFullPath($StateDirectory);run=(Split-Path (Split-Path $RunDirectory -Parent) -Leaf);worker=(Split-Path $RunDirectory -Leaf);task=$task.task;fence=$Attempt.fence}
    if($Routing){Assert-TaskRoutingBinding $Routing;$launch|Add-Member NoteProperty routing $Routing}
    $expected=Assert-TaskLaunchPath $launch $task
    if([IO.Path]::GetFullPath($RunDirectory) -ine [IO.Path]::GetFullPath($expected)){throw 'Worker launch path mismatch.'}
    $next=Copy-IssueExecutionState $state
    $next.claim|Add-Member NoteProperty launch $launch
    $next.revision=[long]$state.revision+1
    Write-IssueExecutionState $Root $next $state.revision $Attempt.actor
}
function Get-RecoveredTaskHandover([string]$Root,$State,$Task,[string]$Outcome) {
    if(!$State.claim.PSObject.Properties['launch']){return}
    $launch=$State.claim.launch
    $path=Assert-TaskLaunchPath $launch $Task
    $receipts=if(Test-Path -LiteralPath $path){@(Read-TaskAgentHandovers $path $Task $launch.fence)}else{@()}
    if($launch.PSObject.Properties['routing']){Assert-TaskReceiptRouting $receipts $launch.routing}
    $marker=Join-Path (Join-Path $Root 'locks') ((Get-Key $Task.repository $Task.issue)+'.agent')
    $dead=$false
    if(Test-Path -LiteralPath $marker){
        $file=Get-Item -LiteralPath $marker -Force
        if($file.Attributes -band [IO.FileAttributes]::ReparsePoint -or $file.Length -gt 4096){throw 'Agent termination evidence unavailable.'}
        $owner=ConvertFrom-UniquePhaseJson (Get-Content -LiteralPath $marker -Raw)
        if($owner.task -isnot [string] -or ($owner.fence -isnot [long] -and $owner.fence -isnot [int]) -or
            ($owner.pid -isnot [int] -and $owner.pid -isnot [long]) -or ($owner.started -isnot [long] -and $owner.started -isnot [int]) -or
            $owner.machine -isnot [string] -or $owner.machine -ine [Environment]::MachineName -or
            $owner.task -cne $Task.task -or $owner.fence -ne $launch.fence -or (Test-RecordedProcessIdentity $owner)){throw 'Agent termination not proven; retain claim.'}
        $dead=$true
    }
    foreach($receipt in @($receipts|Where-Object state -ceq 'incomplete')){
        if(!$dead -or !$owner.PSObject.Properties['receiptId'] -or !$owner.PSObject.Properties['leaseNonce'] -or
            $owner.receiptId -isnot [string] -or $owner.leaseNonce -isnot [string] -or
            $owner.receiptId -cne $receipt.id -or !$receipt.leaseNonce -or $owner.leaseNonce -cne $receipt.leaseNonce -or
            !$receipt.wrapperPid -or $owner.pid -ne $receipt.wrapperPid -or $owner.started -ne $receipt.wrapperStarted -or
            $owner.machine -cne $receipt.machine){throw 'Incomplete invocation lacks its own exact wrapper/lease termination proof; retain claim.'}
    }
    New-TaskHandoverBatch $Task $State.fence @($receipts) $Outcome 'unknown' -ReceiptFence $launch.fence
}
function Repair-IssueExecutionOwnedClaim([string]$Root,$State,[string]$Actor) {
    # Caller holds the ordinary worker issue lock and has no active job for
    # this issue. Releasing invalidates any orphan that has not yet started;
    # its worker checks the persisted claim/fence under that same lock.
    Assert-IssueExecutionClaim $State $Actor $State.fence
    if($State.claim.machine -ine [Environment]::MachineName -or $State.claim.processId -ne $PID -or
       $State.claim.processStartTicks -ne (Get-Process -Id $PID -ErrorAction Stop).StartTime.ToUniversalTime().Ticks){throw 'Claim is not owned by this dispatcher process.'}
    $replayed=Advance-IssueExecutionCursor $State $Actor $State.fence
    if($replayed.revision -ne $State.revision){Write-IssueExecutionState $Root $replayed $State.revision $Actor}
    $state=$replayed
    foreach($old in @(Get-IssueExecutionOpenTasks $state|Where-Object status -ceq 'claimed')){
        $held=Read-IssueTechnicalHold (Join-Path $Root 'locks') $state.repository $state.issue
        $context=Get-IssueExecutionTask $state $old.id
        if(Test-IssueTechnicalHoldTask $held $context){
            $recovered=Get-RecoveredTaskHandover $Root $state $context 'deferred'
            $event=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $old.id $old.phase deferred $old.priority $old.head $old.base 'Durable technical hold retained after interrupted dispatcher.' $recovered
            $state=Publish-IssueExecutionEvent $Root $state $event $Actor
        }else{$state=Publish-InterruptedIssueTask $Root $state $old $Actor (Get-RecoveredTaskHandover $Root $state $context 'interrupted')}
    }
    $released=Release-IssueExecutionState $state $Actor $state.fence
    Write-IssueExecutionState $Root $released $state.revision $Actor
    $released
}
function Get-IssueExecutionClaimCandidates([string]$Root,[string[]]$Repositories,[string[]]$Owners,[int]$IssueNumber=0) {
    $dir=Join-Path $Root 'issue-execution-v1'
    if(!(Test-Path -LiteralPath $dir)){return}
    if((Get-Item -LiteralPath $dir).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Untrusted issue ledger directory.'}
    foreach($file in (Get-ChildItem -LiteralPath $dir -File -Filter '*.json')){
        if($file.Name -cnotmatch '\A([a-z0-9-]+)!([a-z0-9_.-]+)!([1-9][0-9]*)\.json\z'){continue}
        $repository="$($Matches[1])/$($Matches[2])"
        $number=0
        if(![int]::TryParse($Matches[3],[ref]$number) -or ($IssueNumber -and $IssueNumber -ne $number)){continue}
        if($Repositories.Count -and $repository -notin $Repositories){continue}
        if(!$Repositories.Count -and $repository.Split('/')[0] -notin $Owners){continue}
        try{
            $ledger=Read-IssueExecutionState $Root $repository $number
            if($ledger.claim){[pscustomobject]@{repository=$repository;issue=$number;claim=$ledger.claim}}
        }catch{Write-Warning "Cannot inspect local claim $repository#$number : $_"}
    }
}
function Repair-IssueExecutionAbandonedClaim([string]$Root,$State,[string]$Actor) {
    # Caller holds the worker issue lock. Transfer increments the fence before
    # replay, even if the issue is already closed or otherwise ineligible.
    $new=Transfer-AbandonedIssueExecutionClaim $State $Actor
    Write-IssueExecutionState $Root $new $State.revision $Actor -RecoverAbandoned
    Repair-IssueExecutionOwnedClaim $Root $new $Actor
}
function Prepare-IssueExecutionTask([string]$Root,[string]$Repository,[int]$Issue,[string]$Phase,[string]$Priority,[string]$Actor,[string]$Head='', [string]$Base='',$Eligibility=$null) {
    # Discovery imports the currently eligible task into durable local state
    # before selection. An unchanged discovery replay does not add events.
    $initial=Read-IssueExecutionState $Root $Repository $Issue
    if($initial.claim){throw 'Issue already owned by a dispatcher.'}
    Assert-IssueTaskRecoveryBudget $initial $Phase $Head $Base $Priority $Eligibility
    Assert-ScopedIssueTaskRepeat $initial $Eligibility $Phase $Head $Base
    $pending=@((Get-IssueExecutionOpenTasks $initial)|Where-Object {$_.status -in 'queued','deferred' -and $_.phase -ceq $Phase -and $_.head -ceq $Head -and $_.base -ceq $Base -and $_.priority -ceq $Priority -and (Test-CurrentIssueTaskScope $_ $Eligibility)})
    if($pending.Count -gt 1){throw 'Ambiguous pending issue task.'}
    if($pending.Count -eq 1){return Get-IssueExecutionTask $initial $pending[0].id}
    $state=Claim-IssueExecutionState $initial $Actor
    Write-IssueExecutionState $Root $state $initial.revision $Actor
    # An issue has one currently eligible workflow edge. Preserve superseded
    # queued attempts as cancelled history; never silently launch them.
    foreach($old in @((Get-IssueExecutionOpenTasks $state)|Where-Object status -in 'queued','deferred')){
        $event=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $old.id $old.phase cancelled $old.priority $old.head $old.base 'Superseded by current eligible workflow task.'
        $state=Publish-IssueExecutionEvent $Root $state $event $Actor
    }
    $id=[guid]::NewGuid().ToString('N')
    $event=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $id $Phase queued $Priority $Head $Base 'Eligible workflow task queued.' -Eligibility $Eligibility
    $state=Publish-IssueExecutionEvent $Root $state $event $Actor
    $released=Release-IssueExecutionState $state $Actor $state.fence
    Write-IssueExecutionState $Root $released $state.revision $Actor
    Get-IssueExecutionTask $released $id
}
function Open-IssueExecutionAttempt([string]$Root,[string]$Repository,[int]$Issue,[string]$Phase,[string]$Priority,[string]$Actor,[string]$Head='', [string]$Base='', [switch]$RecoverAbandoned,[string]$PreparedTask='',$Eligibility=$null) {
    $initial=Read-IssueExecutionState $Root $Repository $Issue
    if($initial.claim){
        if(!$RecoverAbandoned){throw 'Existing issue execution claim; resolve or resume it first.'}
        # Caller holds the existing worker issue lock; stale workers must
        # validate their claim under that same lock before doing any work.
        $state=Transfer-AbandonedIssueExecutionClaim $initial $Actor
        Write-IssueExecutionState $Root $state $initial.revision $Actor -RecoverAbandoned
        $replayed=Advance-IssueExecutionCursor $state $Actor $state.fence
        if($replayed.revision -ne $state.revision){Write-IssueExecutionState $Root $replayed $state.revision $Actor}
        $state=$replayed
        foreach($old in @(Get-IssueExecutionOpenTasks $state|Where-Object status -ceq 'claimed')){
            $held=Read-IssueTechnicalHold (Join-Path $Root 'locks') $state.repository $state.issue
        $context=Get-IssueExecutionTask $state $old.id
        if(Test-IssueTechnicalHoldTask $held $context){
            $recovered=Get-RecoveredTaskHandover $Root $state $context 'deferred'
            $event=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $old.id $old.phase deferred $old.priority $old.head $old.base 'Durable technical hold retained after interrupted dispatcher.' $recovered
            $state=Publish-IssueExecutionEvent $Root $state $event $Actor
        }else{$state=Publish-InterruptedIssueTask $Root $state $old $Actor (Get-RecoveredTaskHandover $Root $state $context 'interrupted')}
        }
        if($state.claim.PSObject.Properties['launch']){
            $recoveredState=Copy-IssueExecutionState $state
            $recoveredState.claim.PSObject.Properties.Remove('launch')
            $recoveredState.revision=[long]$state.revision+1
            Write-IssueExecutionState $Root $recoveredState $state.revision $Actor
            $state=$recoveredState
        }
    }else{
        $state=Claim-IssueExecutionState $initial $Actor
        Write-IssueExecutionState $Root $state $initial.revision $Actor
    }
    try{Assert-IssueTaskRecoveryBudget $state $Phase $Head $Base $Priority $Eligibility;Assert-ScopedIssueTaskRepeat $state $Eligibility $Phase $Head $Base}catch{
        $released=Release-IssueExecutionState $state $Actor $state.fence
        Write-IssueExecutionState $Root $released $state.revision $Actor
        throw
    }
    if(!$PreparedTask){
        $matching=@(Get-IssueExecutionOpenTasks $state|Where-Object {$_.status -cin 'queued','deferred' -and $_.phase -ceq $Phase -and $_.head -ceq $Head -and $_.base -ceq $Base -and $_.priority -ceq $Priority -and (Test-CurrentIssueTaskScope $_ $Eligibility)})
        if($matching.Count -eq 1){$PreparedTask=$matching[0].id}
        elseif($matching.Count -gt 1){
            $released=Release-IssueExecutionState $state $Actor $state.fence
            Write-IssueExecutionState $Root $released $state.revision $Actor
            throw 'Ambiguous pending task.'
        }
    }
    if($PreparedTask){
        $candidate=Get-IssueExecutionTask $state $PreparedTask
        if($candidate.status -cnotin 'queued','deferred' -or $candidate.phase -cne $Phase -or $candidate.priority -cne $Priority -or $candidate.head -cne $Head -or $candidate.base -cne $Base -or !(Test-CurrentIssueTaskScope $candidate $Eligibility)){
            $released=Release-IssueExecutionState $state $Actor $state.fence
            Write-IssueExecutionState $Root $released $state.revision $Actor
            throw 'Prepared task changed before dispatch.'
        }
        $task=$candidate.task
    }else{
        # A different current workflow edge supersedes the retained attempt;
        # the old exact phase/head/base may never be silently executed.
        foreach($old in @(Get-IssueExecutionOpenTasks $state|Where-Object status -in 'queued','deferred')){
            $event=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $old.id $old.phase cancelled $old.priority $old.head $old.base 'Superseded by current eligible workflow task.'
            $state=Publish-IssueExecutionEvent $Root $state $event $Actor
        }
        $task=[guid]::NewGuid().ToString('N')
        $queued=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $task $Phase queued $Priority $Head $Base 'Dispatch attempt queued.' -Eligibility $Eligibility
        $state=Publish-IssueExecutionEvent $Root $state $queued $Actor
    }
    $claimed=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $task $Phase claimed $Priority $Head $Base 'Dispatch attempt claimed.'
    $state=Publish-IssueExecutionEvent $Root $state $claimed $Actor
    [pscustomobject]@{actor=$Actor;fence=$state.fence;context=(Get-IssueExecutionTask $state $task)}
}
function Get-IssueExecutionMilestone($Issue,$WorkflowLabels) {
    # Observe only workflow milestones, not issue/comment bodies, and never
    # treat the observed state as merge approval or authorization.
    if($Issue.state -ieq 'closed'){return 'closed'}
    if($Issue.state -ine 'open'){return 'unknown'}
    $actual=@($Issue.labels|ForEach-Object name)
    $names=@('implement','inProgress','review','approved','changes','error','human','technical')
    $matched=@(foreach($name in $names){
        $value=if($WorkflowLabels -is [Collections.IDictionary]){$WorkflowLabels[$name]}
            elseif($WorkflowLabels.PSObject.Properties[$name]){$WorkflowLabels.$name}
        if($value -and $value -in $actual){$name}
    })
    if($matched.Count -eq 1){return $matched[0]}
    if($matched.Count -eq 0){return 'unlabelled'}
    return 'ambiguous'
}
function Close-IssueExecutionAttempt([string]$Root,$Attempt,[string]$Outcome,[string]$Milestone='unknown',[string]$RunDirectory='',$Successor=$null) {
    if($Outcome -cnotin 'completed','failed','deferred','cancelled','interrupted'){throw 'Invalid attempt outcome.'}
    if($Milestone -cnotin 'closed','implement','inProgress','review','approved','changes','error','human','technical','unlabelled','ambiguous','unknown'){throw 'Invalid observed milestone.'}
    $scope=$Attempt.context
    $state=Read-IssueExecutionState $Root $scope.repository $scope.issue
    if(!$state.claim){
        if($state.fence -ne $Attempt.fence){throw 'Stale attempt completion fence.'}
        $finished=Get-IssueExecutionTask $state $scope.task
        if(($finished.status -ceq $Outcome -or ($Outcome -ceq 'interrupted' -and $state.events[-1].task -ceq $scope.task -and $state.events[-1].kind -cin 'technical-deferred','technical-blocked')) -and $finished.phase -ceq $scope.phase -and $finished.head -ceq $scope.head -and $finished.base -ceq $scope.base){return $state}
        throw 'Attempt claim released without the expected outcome.'
    }
    Assert-IssueExecutionClaim $state $Attempt.actor $Attempt.fence
    $replayed=Advance-IssueExecutionCursor $state $Attempt.actor $Attempt.fence
    if($replayed.revision -ne $state.revision){Write-IssueExecutionState $Root $replayed $state.revision $Attempt.actor}
    $state=$replayed
    $task=Get-IssueExecutionTask $state $scope.task
    if($task.phase -cne $scope.phase -or $task.head -cne $scope.head -or $task.base -cne $scope.base){throw 'Attempt identity changed.'}
    # Completion describes the dispatcher job, not an approved PR or merge.
    # Remote verification remains an independent mandatory gate.
    if($task.status -ceq 'claimed'){
        $handover=$null
        if($RunDirectory){
            $attemptReceipts=@(Read-TaskAgentHandovers $RunDirectory $scope $Attempt.fence)
            if($state.claim.PSObject.Properties['launch'] -and $state.claim.launch.PSObject.Properties['routing']){Assert-TaskReceiptRouting $attemptReceipts $state.claim.launch.routing}
            $handover=New-TaskHandoverBatch $scope $Attempt.fence $attemptReceipts $Outcome $Milestone $Successor
        }
        if($Outcome -ceq 'interrupted'){
            $record=@($state.tasks|Where-Object id -ceq $task.task)[0]
            $state=Publish-InterruptedIssueTask $Root $state $record $Attempt.actor $handover
        }else{
            $event=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $task.task $task.phase $Outcome $task.priority $task.head $task.base "Dispatch attempt $Outcome. Observed remote milestone: $Milestone." $handover
            if($handover -and $handover.next -and $Successor){
                $state=Publish-IssueExecutionSuccessor $Root $state $event $Attempt.actor
            }else{$state=Publish-IssueExecutionEvent $Root $state $event $Attempt.actor}
        }
    }elseif($task.status -cne $Outcome -and !($Outcome -ceq 'interrupted' -and $state.events[-1].task -ceq $scope.task -and $state.events[-1].kind -cin 'technical-deferred','technical-blocked')){throw 'Attempt outcome changed.'}
    $released=Release-IssueExecutionState $state $Attempt.actor $Attempt.fence
    Write-IssueExecutionState $Root $released $state.revision $Attempt.actor
    $released
}

function Get-ValidatedIssueSuccessor($Task,[string]$Outcome,[string]$Milestone,$Observed,[switch]$AllowMerge) {
    if($Outcome -cne 'completed'){return}
    $phase=if($Milestone -ceq 'review' -and $Task.phase -cin 'implementation','repair'){'review'}
        elseif($AllowMerge -and $Milestone -ceq 'approved' -and $Task.phase -ceq 'review'){'merge'}
    if(!$phase -or !$Observed -or $Observed.title -isnot [string] -or $Observed.body -isnot [string]){return}
    $pull=Get-OpenPR $Task.repository $Task.issue
    if(!$pull -or !(Test-IntegrationPR $pull $pull $Task.repository $Task.issue) -or $pull.baseRefOid -cnotmatch '\A[a-f0-9]{40}\z'){return}
    if($phase -ceq 'merge' -and ($pull.headRefOid -cne $Task.head -or $pull.baseRefOid -cne $Task.base)){return}
    if($phase -ceq 'merge' -and !(Test-CiReviewApproval (Read-CiReviewApproval (Get-Key $Task.repository $Task.issue)) $pull)){return}
    $goalHash=Get-DispatcherGoalHash $Observed
    [pscustomobject]@{phase=$phase;head=$pull.headRefOid;base=$pull.baseRefOid;goalHash=$goalHash}
}
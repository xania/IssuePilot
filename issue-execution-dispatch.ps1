# Dispatcher orchestration: execution persistence is separate from GitHub
# discovery/verification and model invocation. This pilot records actual
# dispatch attempts without replacing the existing mandatory worker gates.
function Publish-IssueExecutionEvent([string]$Root,$State,$Event,[string]$Actor) {
    $next=Add-IssueExecutionEvent $State $Event $Actor $State.fence
    if($next.revision -ne $State.revision){Write-IssueExecutionState $Root $next $State.revision $Actor}
    $updated=Advance-IssueExecutionCursor $next $Actor $next.fence
    if($updated.revision -ne $next.revision){Write-IssueExecutionState $Root $updated $next.revision $Actor}
    $updated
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
        $event=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $old.id $old.phase cancelled $old.priority $old.head $old.base 'Interrupted dispatcher persistence recovered; remote state rechecked before scheduling.'
        $state=Publish-IssueExecutionEvent $Root $state $event $Actor
    }
    $released=Release-IssueExecutionState $state $Actor $state.fence
    Write-IssueExecutionState $Root $released $state.revision $Actor
    $released
}
function Prepare-IssueExecutionTask([string]$Root,[string]$Repository,[int]$Issue,[string]$Phase,[string]$Priority,[string]$Actor,[string]$Head='', [string]$Base='') {
    # Discovery imports the currently eligible task into durable local state
    # before selection. An unchanged discovery replay does not add events.
    $initial=Read-IssueExecutionState $Root $Repository $Issue
    if($initial.claim){throw 'Issue already owned by a dispatcher.'}
    $pending=@((Get-IssueExecutionOpenTasks $initial)|Where-Object {$_.status -in 'queued','deferred' -and $_.phase -ceq $Phase -and $_.head -ceq $Head -and $_.base -ceq $Base -and $_.priority -ceq $Priority})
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
    $event=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $id $Phase queued $Priority $Head $Base 'Eligible workflow task queued.'
    $state=Publish-IssueExecutionEvent $Root $state $event $Actor
    $released=Release-IssueExecutionState $state $Actor $state.fence
    Write-IssueExecutionState $Root $released $state.revision $Actor
    Get-IssueExecutionTask $released $id
}
function Open-IssueExecutionAttempt([string]$Root,[string]$Repository,[int]$Issue,[string]$Phase,[string]$Priority,[string]$Actor,[string]$Head='', [string]$Base='', [switch]$RecoverAbandoned,[string]$PreparedTask='') {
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
        foreach($old in @((Get-IssueExecutionOpenTasks $state)|Where-Object status -in 'queued','claimed')){
            $event=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $old.id $old.phase cancelled $old.priority $old.head $old.base 'Recovered abandoned attempt. Remote state rechecked before scheduling.'
            $state=Publish-IssueExecutionEvent $Root $state $event $Actor
        }
    }else{
        $state=Claim-IssueExecutionState $initial $Actor
        Write-IssueExecutionState $Root $state $initial.revision $Actor
    }
    if($PreparedTask){
        $candidate=Get-IssueExecutionTask $state $PreparedTask
        if($candidate.status -cnotin 'queued','deferred' -or $candidate.phase -cne $Phase -or $candidate.priority -cne $Priority -or $candidate.head -cne $Head -or $candidate.base -cne $Base){
            $released=Release-IssueExecutionState $state $Actor $state.fence
            Write-IssueExecutionState $Root $released $state.revision $Actor
            throw 'Prepared task changed before dispatch.'
        }
        $task=$candidate.task
    }else{
        $task=[guid]::NewGuid().ToString('N')
        $queued=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $task $Phase queued $Priority $Head $Base 'Dispatch attempt queued.'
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
    $names=@('implement','inProgress','review','approved','changes','error','human')
    $matched=@(foreach($name in $names){
        $value=if($WorkflowLabels -is [Collections.IDictionary]){$WorkflowLabels[$name]}
            elseif($WorkflowLabels.PSObject.Properties[$name]){$WorkflowLabels.$name}
        if($value -and $value -in $actual){$name}
    })
    if($matched.Count -eq 1){return $matched[0]}
    if($matched.Count -eq 0){return 'unlabelled'}
    return 'ambiguous'
}
function Close-IssueExecutionAttempt([string]$Root,$Attempt,[string]$Outcome,[string]$Milestone='unknown') {
    if($Outcome -cnotin 'completed','failed','deferred','cancelled'){throw 'Invalid attempt outcome.'}
    if($Milestone -cnotin 'closed','implement','inProgress','review','approved','changes','error','human','unlabelled','ambiguous','unknown'){throw 'Invalid observed milestone.'}
    $scope=$Attempt.context
    $state=Read-IssueExecutionState $Root $scope.repository $scope.issue
    Assert-IssueExecutionClaim $state $Attempt.actor $Attempt.fence
    $task=Get-IssueExecutionTask $state $scope.task
    if($task.phase -cne $scope.phase -or $task.head -cne $scope.head -or $task.base -cne $scope.base){throw 'Attempt identity changed.'}
    # Completion describes the dispatcher job, not an approved PR or merge.
    # Remote verification remains an independent mandatory gate.
    if($task.status -ceq 'claimed'){
        $event=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $task.task $task.phase $Outcome $task.priority $task.head $task.base "Dispatch attempt $Outcome. Observed remote milestone: $Milestone."
        $state=Publish-IssueExecutionEvent $Root $state $event $Attempt.actor
    }elseif($task.status -cne $Outcome){throw 'Attempt outcome changed.'}
    $released=Release-IssueExecutionState $state $Attempt.actor $Attempt.fence
    Write-IssueExecutionState $Root $released $state.revision $Attempt.actor
    $released
}

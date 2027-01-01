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
function Get-IssueExecutionPhase([string]$Kind) {
    switch($Kind){
        {$_ -in 'implement','recover'} {'implementation';break}
        {$_ -in 'review','cloud-review'} {'review';break}
        {$_ -in 'repair','repair-recover','triage','merge-conflict'} {'repair';break}
        'ci-gate' {'merge';break}
        default {return}
    }
}
function Open-IssueExecutionAttempt([string]$Root,[string]$Repository,[int]$Issue,[string]$Phase,[string]$Priority,[string]$Actor,[string]$Head='', [string]$Base='') {
    $initial=Read-IssueExecutionState $Root $Repository $Issue
    # The dispatcher never quietly steals a claim. An explicit recovery
    # operation must first prove that no prior actor or worker is active.
    if($initial.claim){throw 'Existing issue execution claim; resolve or resume it first.'}
    $state=Claim-IssueExecutionState $initial $Actor
    Write-IssueExecutionState $Root $state $initial.revision $Actor
    $task=[guid]::NewGuid().ToString('N')
    $queued=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $task $Phase queued $Priority $Head $Base 'Dispatch attempt queued.'
    $state=Publish-IssueExecutionEvent $Root $state $queued $Actor
    $claimed=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $task $Phase claimed $Priority $Head $Base 'Dispatch attempt claimed.'
    $state=Publish-IssueExecutionEvent $Root $state $claimed $Actor
    [pscustomobject]@{actor=$Actor;fence=$state.fence;context=(Get-IssueExecutionTask $state $task)}
}
function Close-IssueExecutionAttempt([string]$Root,$Attempt,[string]$Outcome) {
    if($Outcome -cnotin 'completed','failed','deferred','cancelled'){throw 'Invalid attempt outcome.'}
    $scope=$Attempt.context
    $state=Read-IssueExecutionState $Root $scope.repository $scope.issue
    Assert-IssueExecutionClaim $state $Attempt.actor $Attempt.fence
    $task=Get-IssueExecutionTask $state $scope.task
    if($task.phase -cne $scope.phase -or $task.head -cne $scope.head -or $task.base -cne $scope.base){throw 'Attempt identity changed.'}
    # Completion describes the dispatcher job, not an approved PR or merge.
    # Remote verification remains an independent mandatory gate.
    if($task.status -ceq 'claimed'){
        $event=New-IssueTaskEvent ([guid]::NewGuid().ToString('N')) $task.task $task.phase $Outcome $task.priority $task.head $task.base "Dispatch attempt $Outcome."
        $state=Publish-IssueExecutionEvent $Root $state $event $Attempt.actor
    }elseif($task.status -cne $Outcome){throw 'Attempt outcome changed.'}
    $released=Release-IssueExecutionState $state $Attempt.actor $Attempt.fence
    Write-IssueExecutionState $Root $released $state.revision $Attempt.actor
    $released
}

# Trusted dispatcher-owned persistence. Workers produce bounded event values;
# they do not read/write this ledger or acquire new locks. The dispatcher uses
# an exclusive issue-ledger file lock for the atomic compare-and-replace.
function Get-IssueExecutionPath([string]$Root,[string]$Repository,[int]$Issue) {
    if($Repository -cnotmatch '\A[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+\z' -or $Issue -le 0 -or ($Repository.Split('/')[1] -in '.','..' -or $Repository.EndsWith('.'))){throw 'Invalid issue scope.'}
    $name=$Repository.ToLowerInvariant().Replace('/','!')+"!$Issue.json"
    Join-Path (Join-Path $Root 'issue-execution-v1') $name
}
function New-IssueExecutionState([string]$Repository,[int]$Issue) {
    $null=Get-IssueExecutionPath '.' $Repository $Issue
    [pscustomobject]@{version=1;repository=$Repository.ToLowerInvariant();issue=$Issue;revision=0L;cursor=0L;claim=$null;fence=0L;events=@();tasks=@();openTasks=@()}
}
function Copy-IssueExecutionState($State) {
    $State|ConvertTo-Json -Depth 16 -Compress|ConvertFrom-Json -ErrorAction Stop
}
function Test-IssueExecutionIdentity($State,[string]$Repository,[int]$Issue) {
    if(!$State -or $State.version -ne 1 -or $State.repository -cne $Repository.ToLowerInvariant() -or $State.issue -ne $Issue -or
        $State.revision -isnot [ValueType] -or $State.cursor -isnot [ValueType] -or $State.revision -lt 0 -or
        $State.cursor -lt 0 -or $State.cursor -gt $State.events.Count -or $State.events -isnot [array] -or $State.tasks -isnot [array]){
        throw 'Invalid issue execution state.'
    }
    if($State.fence -isnot [ValueType] -or $State.fence -lt 0 -or
       ($State.claim -and ($State.claim.actor -cnotmatch '\A[a-f0-9]{32}\z' -or $State.claim.fence -ne $State.fence -or $State.claim.processId -le 0 -or $State.claim.processStartTicks -le 0 -or !$State.claim.machine))){throw 'Invalid issue claim.'}
    if($State.events.Count -and $State.events[-1].sequence -ne $State.events.Count){throw 'Invalid issue event sequence.'}
}
function New-IssueExecutionActorId { [guid]::NewGuid().ToString('N') }
function Assert-IssueExecutionClaim($State,[string]$Actor,[long]$Fence) {
    if($Actor -cnotmatch '\A[a-f0-9]{32}\z' -or !$State.claim -or $State.claim.actor -cne $Actor -or
       $State.fence -ne $Fence -or $State.claim.fence -ne $Fence){throw 'Issue claim is absent or owned by a different actor.'}
}
function New-IssueExecutionClaimRecord([string]$Actor,[long]$Fence) {
    [pscustomobject]@{actor=$Actor;fence=$Fence;machine=[Environment]::MachineName;processId=$PID;processStartTicks=(Get-Process -Id $PID -ErrorAction Stop).StartTime.ToUniversalTime().Ticks}
}
function Test-AbandonedIssueExecutionClaim($Claim) {
    # Never infer death merely from elapsed wall-clock time. The machine and
    # original process start identity must be known; PID reuse is safe.
    if(!$Claim -or $Claim.machine -ine [Environment]::MachineName -or $Claim.processId -le 0 -or $Claim.processStartTicks -le 0){return $false}
    try {
        $process=@(Get-Process -Id $Claim.processId -ErrorAction Stop)
        return ($process.Count -eq 1 -and $process[0].StartTime.ToUniversalTime().Ticks -ne [long]$Claim.processStartTicks)
    }catch {
        # Get-Process reports a specific no-process condition; access-denied
        # and any other inspection error must not authorize takeover.
        return ($_.FullyQualifiedErrorId -like 'NoProcessFoundForGivenId,*')
    }
}
function Transfer-AbandonedIssueExecutionClaim($State,[string]$Actor) {
    Test-IssueExecutionIdentity $State $State.repository $State.issue
    if($Actor -cnotmatch '\A[a-f0-9]{32}\z' -or !(Test-AbandonedIssueExecutionClaim $State.claim)){throw 'Prior claim is not proven abandoned.'}
    $next=Copy-IssueExecutionState $State
    $next.fence=[long]$State.fence+1
    $next.claim=New-IssueExecutionClaimRecord $Actor $next.fence
    $next.revision=[long]$State.revision+1
    $next
}
function Claim-IssueExecutionState($State,[string]$Actor) {
    Test-IssueExecutionIdentity $State $State.repository $State.issue
    if($Actor -cnotmatch '\A[a-f0-9]{32}\z'){throw 'Invalid actor identity.'}
    if($State.claim){Assert-IssueExecutionClaim $State $Actor $State.fence;return $State}
    $next=Copy-IssueExecutionState $State
    $next.fence=[long]$next.fence+1
    $next.claim=New-IssueExecutionClaimRecord $Actor $next.fence
    $next.revision=[long]$next.revision+1
    $next
}
function Release-IssueExecutionState($State,[string]$Actor,[long]$Fence) {
    Assert-IssueExecutionClaim $State $Actor $Fence
    $next=Copy-IssueExecutionState $State
    $next.claim=$null
    $next.revision=[long]$next.revision+1
    $next
}
function New-IssueTaskEvent([string]$Id,[string]$Task,[string]$Phase,[string]$Kind,[string]$Priority='normal',[string]$Head='', [string]$Base='', [string]$Summary='') {
    if($Id -cnotmatch '\A[a-zA-Z0-9_-]{1,80}\z' -or $Task -cnotmatch '\A[a-zA-Z0-9_-]{1,80}\z' -or
        $Phase -cnotin 'planning','implementation','verification','review','repair','merge' -or
        $Kind -cnotin 'queued','claimed','completed','failed','deferred','cancelled','technical-deferred','technical-blocked' -or $Priority -cnotin 'high','normal','low'){
        throw 'Invalid task event.'
    }
    if(($Head -or $Base) -and ($Head -cnotmatch '\A[a-f0-9]{40}\z' -or $Base -cnotmatch '\A[a-f0-9]{40}\z')){throw 'Invalid exact commit pair.'}
    if($Phase -cin 'review','merge','verification' -and (!$Head -or !$Base)){throw 'Exact candidate identity required.'}
    if($Summary.Length -gt 240 -or $Summary -match '[\x00-\x1f\x7f]'){throw 'Summary must be bounded single-line data.'}
    # Advisory data only. A later prompt layer must apply the existing
    # compact-handover validation; no text here authorizes actions or commands.
    [pscustomobject]@{id=$Id;task=$Task;phase=$Phase;kind=$Kind;priority=$Priority;head=$Head;base=$Base;summary=$Summary}
}
function Add-IssueExecutionEvent($State,$Event,[string]$Actor,[long]$Fence) {
    Assert-IssueExecutionClaim $State $Actor $Fence
    Test-IssueExecutionIdentity $State $State.repository $State.issue
    $value=New-IssueTaskEvent $Event.id $Event.task $Event.phase $Event.kind $Event.priority $Event.head $Event.base $Event.summary
    $existing=@($State.events|Where-Object id -ceq $value.id)
    if($existing.Count){
        if($existing.Count -ne 1){throw 'Duplicate stored event identity.'}
        $previous=$existing[0]
        foreach($name in 'task','phase','kind','priority','head','base','summary'){if($previous.$name -cne $value.$name){throw 'Conflicting event identity.'}}
        return $State
    }
    $next=Copy-IssueExecutionState $State
    $value|Add-Member NoteProperty sequence ([long]($next.events.Count+1))
    $next.events=@($next.events)+@($value)
    $next.revision=[long]$next.revision+1
    $next
}
function Get-IssueExecutionPendingEvents($State) {
    Test-IssueExecutionIdentity $State $State.repository $State.issue
    # The cursor is per issue, and denotes processed events, not the next
    # task to execute. Prioritization is independent of event arrival order.
    for($i=[int]$State.cursor;$i -lt $State.events.Count;$i++){
        $event=$State.events[$i]
        if($event.sequence -ne $i+1){throw 'Invalid pending event sequence.'}
        $event
    }
}
function Apply-IssueTaskEvent($Tasks,$Event) {
    $next=@($Tasks)
    $task=@($next|Where-Object id -ceq $Event.task)
    if($task.Count -gt 1){throw 'Duplicate task identity.'}
    if($Event.kind -ceq 'queued'){
        if($task.Count){throw 'Task already exists.'}
        return @($next)+@([pscustomobject]@{id=$Event.task;phase=$Event.phase;priority=$Event.priority;head=$Event.head;base=$Event.base;status='queued';summary=$Event.summary;lastEvent=$Event.sequence})
    }
    if($task.Count -ne 1){throw 'Unknown task.'}
    $previous=$task[0]
    if($previous.phase -cne $Event.phase -or $previous.head -cne $Event.head -or $previous.base -cne $Event.base){throw 'Task identity changed.'}
    $allowed= switch ($previous.status) {
        'queued' { 'claimed','cancelled' }
        'deferred' { 'claimed','cancelled' }
        'claimed' { 'completed','failed','deferred','cancelled','technical-deferred','technical-blocked' }
        default { @() }
    }
    if($Event.kind -cnotin @($allowed)){throw 'Invalid task transition.'}
    $updated=[pscustomobject]@{id=$previous.id;phase=$previous.phase;priority=$Event.priority;head=$previous.head;base=$previous.base;status=$(if($Event.kind -ceq 'technical-deferred'){'deferred'}else{$Event.kind});summary=$Event.summary;lastEvent=$Event.sequence}
    @($next|ForEach-Object {if($_.id -ceq $previous.id){$updated}else{$_}})
}
function Get-IssueExecutionOpenTasks($State) {
    # Older pilot files have no compact projection. Reconstruct once from
    # their existing materialized tasks, never replay the event history.
    if(!$State.PSObject.Properties['openTasks']){
        return @($State.tasks|Where-Object status -in 'queued','deferred','claimed')
    }
    if($State.openTasks -isnot [array]){throw 'Invalid open-task projection.'}
    $expected=@($State.tasks|Where-Object status -in 'queued','deferred','claimed')
    if($expected.Count -ne $State.openTasks.Count){throw 'Open-task projection incomplete.'}
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($task in $State.openTasks){
        if(!$task.id -or !$seen.Add([string]$task.id) -or $task.status -cnotin 'queued','deferred','claimed' -or $task.lastEvent -gt $State.cursor){throw 'Invalid open-task projection.'}
        $canonical=@($expected|Where-Object id -ceq $task.id)
        if($canonical.Count -ne 1){throw 'Open-task projection identity mismatch.'}
        foreach($field in 'id','phase','priority','head','base','status','summary','lastEvent'){
            if($task.$field -cne $canonical[0].$field){throw 'Open-task projection differs from materialized task.'}
        }
        $task
    }
}
function Advance-IssueExecutionCursor($State,[string]$Actor,[long]$Fence) {
    Assert-IssueExecutionClaim $State $Actor $Fence
    $pending=@(Get-IssueExecutionPendingEvents $State)
    if(!$pending.Count){return $State}
    $projection=@($State.tasks)
    $open=@(Get-IssueExecutionOpenTasks $State)
    foreach($event in $pending){
        $projection=@(Apply-IssueTaskEvent $projection $event)
        $open=@($open|Where-Object id -cne $event.task)
        if($event.kind -cin 'queued','claimed','deferred','technical-deferred'){
            $open+=@($projection|Where-Object id -ceq $event.task)
        }
    }
    $next=Copy-IssueExecutionState $State
    $next.tasks=$projection
    $next|Add-Member NoteProperty openTasks @($open) -Force
    $next.cursor=[long]$pending[-1].sequence
    $next.revision=[long]$next.revision+1
    $next
}
function Get-IssueExecutionTask($State,[string]$TaskId) {
    Test-IssueExecutionIdentity $State $State.repository $State.issue
    $match=@($State.tasks|Where-Object id -ceq $TaskId)
    if($match.Count -ne 1){throw 'Task unavailable.'}
    $task=$match[0]
    # A task envelope is not the ledger. Never pass unrelated event history
    # or another issue's state to a model.
    [pscustomobject]@{repository=$State.repository;issue=$State.issue;task=$task.id;phase=$task.phase;priority=$task.priority;head=$task.head;base=$task.base;status=$task.status;summary=$task.summary}
}
function Read-IssueExecutionState([string]$Root,[string]$Repository,[int]$Issue) {
    $path=Get-IssueExecutionPath $Root $Repository $Issue
    if(!(Test-Path -LiteralPath $path)){return New-IssueExecutionState $Repository $Issue}
    $file=Get-Item -LiteralPath $path
    if($file.Attributes -band [IO.FileAttributes]::ReparsePoint -or $file.Length -gt 16777216){throw 'Issue ledger exceeds safe storage scope.'}
    $value=Get-Content -LiteralPath $path -Raw|ConvertFrom-Json -ErrorAction Stop
    Test-IssueExecutionIdentity $value $Repository $Issue
    if(!$value.PSObject.Properties['openTasks']){$value|Add-Member NoteProperty openTasks @(Get-IssueExecutionOpenTasks $value)}
    $null=@(Get-IssueExecutionOpenTasks $value)
    $value
}
function Write-IssueExecutionState([string]$Root,$State,[long]$ExpectedRevision,[string]$Actor,[switch]$RecoverAbandoned) {
    Test-IssueExecutionIdentity $State $State.repository $State.issue
    if($Actor -cnotmatch '\A[a-f0-9]{32}\z'){throw 'Invalid actor identity.'}
    $path=Get-IssueExecutionPath $Root $State.repository $State.issue
    $parent=Split-Path -Parent $path
    $null=New-Item -ItemType Directory -Path $parent -Force
    if((Get-Item -LiteralPath $parent).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Untrusted ledger directory.'}
    # The OS lock is held only around compare-and-replace, not during agent
    # work. The persisted actor and fencing revision prohibit stale writers.
    # Do not remove the lock file: another process may already have opened it.
    $lockPath="$path.lock"
    if((Test-Path -LiteralPath $lockPath) -and ((Get-Item -LiteralPath $lockPath).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Untrusted ledger lock.'}
    $lock=[IO.File]::Open($lockPath,'OpenOrCreate','ReadWrite','None')
    try {
        $current=Read-IssueExecutionState $Root $State.repository $State.issue
        if($current.revision -ne $ExpectedRevision -or $State.revision -ne $ExpectedRevision+1){throw 'Stale issue execution revision.'}
        if($RecoverAbandoned){
            # The trusted caller holds the existing worker issue lock.
            # Recheck process death inside the atomic ledger lock as well.
            if(!(Test-AbandonedIssueExecutionClaim $current.claim) -or !$State.claim -or $State.claim.actor -cne $Actor -or $State.fence -ne $current.fence+1){throw 'Abandoned claim transfer not authorized.'}
        }elseif($current.claim){
            Assert-IssueExecutionClaim $current $Actor $State.fence
            if($State.claim -and ($State.claim.actor -cne $Actor -or $State.claim.fence -ne $current.fence)){throw 'Illegal claim transfer.'}
        } elseif(!$State.claim -or $State.claim.actor -cne $Actor -or $State.fence -ne $current.fence+1){
            throw 'A new claim must use the next fencing revision.'
        }
        # A claim or release is only an ownership transition, never a
        # backdoor for changing events or cursor while changing ownership.
        if($RecoverAbandoned -or !$current.claim -or !$State.claim){
            foreach($field in 'cursor','events','tasks','openTasks'){
                if((ConvertTo-Json -InputObject $State.$field -Depth 16 -Compress) -cne (ConvertTo-Json -InputObject $current.$field -Depth 16 -Compress)){throw 'Claim transition changed execution data.'}
            }
        }
        $json=$State|ConvertTo-Json -Depth 16 -Compress
        if([Text.Encoding]::UTF8.GetByteCount($json) -gt 16777216){throw 'Issue ledger exceeds safe storage budget.'}
        $temp="$path.$([guid]::NewGuid().ToString('N')).tmp"
        try {
            [IO.File]::WriteAllText($temp,$json,[Text.UTF8Encoding]::new($false))
            Move-StateFileWithRetry $temp $path
        } finally {
            if(Test-Path -LiteralPath $temp){Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue}
        }
    }finally{$lock.Dispose()}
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
function Test-IssueExecutionSelection($Task,[string]$Kind,[string[]]$Labels,$Pull) {
    $phase=Get-IssueExecutionPhase $Kind
    if(!$phase -or $Task.phase -cne $phase){return $false}
    $priority=if('priority-high' -in $Labels){'high'}elseif('priority-low' -in $Labels){'low'}else{'normal'}
    if($Task.priority -cne $priority){return $false}
    if($phase -cin 'review','merge'){
        return ($Pull -and $Pull.headRefOid -ceq $Task.head -and $Pull.baseRefOid -ceq $Task.base)
    }
    return $true
}

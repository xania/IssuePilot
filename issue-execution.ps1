. "$PSScriptRoot/phase-report.ps1"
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
    if($State.claim.PSObject.Properties['launch']){$next.claim|Add-Member NoteProperty launch $State.claim.launch}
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
# Generic invocation receipt: worker-owned, bounded metadata only. The model
# neither supplies these fields nor acquires task/ledger authority.
# Exact local evidence is captured only from a verified, clean guarded
# checkout and its verified nested pins, never from a default tip alone.
function New-GuardedLocalTaskCheckpoint([string]$Tree,$Config,$Authorization,[string]$Base,[string]$GoalHash,[string]$Role,[string]$Blocker='none') {
    if(!$Authorization -or $Authorization.MergeHead -or $Base -cnotmatch '\A[a-f0-9]{40}\z' -or $GoalHash -cnotmatch '\A[a-f0-9]{64}\z' -or
        $Role -cnotin 'implementation','repair','triage' -or $Blocker -cnotmatch '\A(?:none|[a-f0-9]{64})\z'){return}
    Assert-AgentWorktreeSubmodules $Tree $Config $Authorization
    $head=Invoke-GuardedCheckoutGit $Tree @('rev-parse','HEAD')
    if($head -cne $Authorization.Head -or $head -cnotmatch '\A[a-f0-9]{40}\z'){throw 'Guarded local head changed.'}
    if(Invoke-GuardedCheckoutGit $Tree @('status','--porcelain','--untracked-files=all','--ignore-submodules=none')){return}
    foreach($child in @($Authorization.Children)){
        if(Invoke-GuardedCheckoutGit $child.Tree @('status','--porcelain','--untracked-files=all','--ignore-submodules=none')){return}
    }
    $pins=Get-CheckoutSubmoduleFingerprint $Tree
    $pinHash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes([string]$pins))).ToLowerInvariant()
    Assert-AgentWorktreeSubmodules $Tree $Config $Authorization
    if((Invoke-GuardedCheckoutGit $Tree @('rev-parse','HEAD')) -cne $head -or
        (Get-CheckoutSubmoduleFingerprint $Tree) -cne $pins -or
        (Invoke-GuardedCheckoutGit $Tree @('status','--porcelain','--untracked-files=all','--ignore-submodules=none'))){throw 'Local checkpoint changed during verification.'}
    [pscustomobject][ordered]@{version=1;source='guarded-clean-worktree';head=$head;base=$Base;goalHash=$GoalHash;role=$Role;blocker=$Blocker;pinsHash=$pinHash}
}
function Assert-LocalTaskCheckpoint($Value) {
    $keys=@('version','source','head','base','goalHash','role','blocker','pinsHash')
    if($Value -isnot [pscustomobject] -or @($Value.PSObject.Properties).Count -ne 8 -or @($keys|Where-Object {$_ -cnotin $Value.PSObject.Properties.Name}).Count -or
        ($Value.version -isnot [int] -and $Value.version -isnot [long]) -or $Value.version -ne 1){throw 'Invalid guarded local checkpoint.'}
    foreach($name in 'source','head','base','goalHash','role','blocker','pinsHash'){if($Value.$name -isnot [string]){throw 'Local checkpoint fields must be scalar.'}}
    if($Value.source -cne 'guarded-clean-worktree' -or $Value.head -cnotmatch '\A[a-f0-9]{40}\z' -or $Value.base -cnotmatch '\A[a-f0-9]{40}\z' -or
        $Value.goalHash -cnotmatch '\A[a-f0-9]{64}\z' -or $Value.role -cnotin 'implementation','repair','triage' -or
        $Value.blocker -cnotmatch '\A(?:none|[a-f0-9]{64})\z' -or $Value.pinsHash -cnotmatch '\A[a-f0-9]{64}\z'){throw 'Invalid exact local checkpoint identity.'}
}
function Get-LocalCheckpointHoldReason($State,$Task,$Checkpoint,[string]$Role) {
    if($Checkpoint){Assert-LocalTaskCheckpoint $Checkpoint}
    foreach($prior in @($State.tasks|Where-Object {$_.id -cne $Task.task -and $_.status -cin 'completed','failed','technical-blocked'})){
        if(($Role -ceq 'implementation' -and $prior.phase -cne 'implementation') -or ($Role -cin 'repair','triage' -and $prior.phase -cne 'repair')){continue}
        $history=@($State.events|Where-Object {$_.task -ceq $prior.id -and $_.PSObject.Properties['handover']} | ForEach-Object {$_.handover.attempts})
        $matched=@($history|Where-Object {$_.PSObject.Properties['localCheckpoint'] -and $_.localCheckpoint.role -ceq $Role})
        if(!$matched.Count){
            $otherRole=if($prior.PSObject.Properties['eligibility']){$prior.eligibility.role}
            if($otherRole -and $otherRole -cne $Role){continue}
            if($history.Count -and !@($history|Where-Object {$_.role -ceq $Role -or ($Role -ceq 'repair' -and $_.role -ceq 'implementation')}).Count){continue}
            # Do not assert an old goal or candidate from legacy records.
            # A new task after a terminal same-phase legacy attempt needs
            # deterministic reconciliation rather than an assumed retry.
            return 'A prior same-phase attempt has no verified local source checkpoint. Reconcile retained work or an independently verified new goal before model use.'
        }
        if(!$Checkpoint){return 'Prior exact source receipt exists but the present local candidate cannot be independently identified. Reconcile retained work before model use.'}
        foreach($receipt in $matched){
            $old=$receipt.localCheckpoint
            Assert-LocalTaskCheckpoint $old
            if($old.head -ceq $Checkpoint.head -and $old.goalHash -ceq $Checkpoint.goalHash -and
                $old.pinsHash -ceq $Checkpoint.pinsHash -and $old.blocker -ceq $Checkpoint.blocker){
                if($old.base -ceq $Checkpoint.base -or $prior.status -cin 'failed','technical-blocked'){
                    return 'Unchanged exact local source, goal and blocker already reached a terminal attempt. New verified source or blocker evidence is required before another model run.'
                }
            }
        }
    }
    return ''
}
# Bind each admitted worker attempt to the owner-selected policy and exact
# implementation/correction admission. This is local metadata, not a prompt.
function Get-TaskRoutingHash([string]$Text) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
}
function New-TaskRoutingBinding([string]$Mode,$Policy,[string]$Admission) {
    $binding=[pscustomobject][ordered]@{mode=$Mode;policyHash=(Get-TaskRoutingHash (ConvertTo-Json -InputObject $Policy -Depth 12 -Compress));admissionHash=(Get-TaskRoutingHash $Admission)}
    Assert-TaskRoutingBinding $binding
    $binding
}
function Assert-TaskRoutingBinding($Binding) {
    $keys=@('mode','policyHash','admissionHash')
    if($Binding -isnot [pscustomobject] -or @($Binding.PSObject.Properties).Count -ne 3 -or
        @($keys|Where-Object {$_ -cnotin $Binding.PSObject.Properties.Name}).Count){throw 'Invalid task route binding shape.'}
    foreach($key in $keys){if($Binding.$key -isnot [string]){throw 'Invalid task route binding scalar.'}}
    if($Binding.mode -cnotin 'legacy','cloud','local-only','hybrid' -or $Binding.policyHash -cnotmatch '\A[a-f0-9]{64}\z' -or $Binding.admissionHash -cnotmatch '\A[a-f0-9]{64}\z'){throw 'Invalid task route binding.'}
}
function Get-TaskRoutingBindingHash($Binding) {
    Assert-TaskRoutingBinding $Binding
    Get-TaskRoutingHash "$($Binding.mode)|$($Binding.policyHash)|$($Binding.admissionHash)"
}
function New-TaskRouteReceipt($Binding,$Route,[string]$Role) {
    if(!$Binding){return}
    $receipt=[pscustomobject][ordered]@{binding=(Get-TaskRoutingBindingHash $Binding); mode=$Binding.mode;role=$Role;tier='';profile='';model='';effort=''}
    if($Route){
        $receipt.role=[string]$Route.Role;$receipt.tier=[string]$Route.Tier;$receipt.profile=[string]$Route.Profile;$receipt.model=[string]$Route.Model;$receipt.effort=[string]$Route.Settings.reasoningEffort
    }elseif($Binding.mode -cne 'legacy'){throw 'Routed invocation lacks selected profile.'}
    Assert-TaskRouteReceipt $receipt
    $receipt
}
function Assert-TaskRouteReceipt($Receipt) {
    $keys=@('binding','mode','role','tier','profile','model','effort')
    if($Receipt -isnot [pscustomobject] -or @($Receipt.PSObject.Properties).Count -ne 7 -or
        @($keys|Where-Object {$_ -cnotin $Receipt.PSObject.Properties.Name}).Count){throw 'Invalid invocation route receipt shape.'}
    foreach($key in $keys){if($Receipt.$key -isnot [string]){throw 'Invalid invocation route receipt scalar.'}}
    if($Receipt.binding -cnotmatch '\A[a-f0-9]{64}\z' -or $Receipt.mode -cnotin 'legacy','cloud','local-only','hybrid' -or
        $Receipt.role -cnotin 'implementation','repair','conflict','integration-verification','preliminary-review','review','triage','fallback',''){
        throw 'Invalid invocation routing metadata.'
    }
    if($Receipt.mode -cne 'legacy'){
        if(!$Receipt.role -or $Receipt.tier -cnotin 'standard','elevated' -or $Receipt.profile -cnotmatch '\A[a-z][a-z0-9-]{0,31}\z' -or
            $Receipt.model -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_.:/-]{0,127}\z' -or $Receipt.effort -cnotin '','low','medium','high'){throw 'Invalid selected invocation profile.'}
    }elseif($Receipt.tier -or $Receipt.profile -or $Receipt.model -or $Receipt.effort){throw 'Legacy route may not fabricate selected profile.'}
}
function Assert-TaskReceiptRouting($Receipts,$Binding) {
    if(!$Binding){return}
    $hash=Get-TaskRoutingBindingHash $Binding
    foreach($receipt in @($Receipts)){
        if(!$receipt.PSObject.Properties['route'] -or $receipt.route.binding -cne $hash -or $receipt.route.mode -cne $Binding.mode){throw 'Invocation route is not bound to this dispatched claim.'}
    }
}
function New-TaskAgentHandover($Task,$Claim,[string]$Stage,[string]$Provider,[string]$Sandbox,[string]$Report,$LocalCheckpoint=$null,$RouteReceipt=$null) {
    $role=switch -Regex ($Stage){
        '^implementation( cloud fallback)?$'{'implementation';break}
        'review'{'review';break}
        '^error triage$'{'triage';break}
        '^merge conflict repair$'{'conflict-repair';break}
        default{if($Sandbox -ceq 'read-only'){'analysis'}else{'code-change'}}
    }
    $id=[guid]::NewGuid().ToString('N')
    $value=[pscustomobject][ordered]@{version=1;id=$id;repository=$Task.repository;issue=$Task.issue;task=$Task.task;fence=$Claim.fence;
        phase=$Task.phase;head=$Task.head;base=$Task.base;role=$role;provider=$Provider;state='started';report=$Report;leaseNonce='';wrapperPid=0;wrapperStarted=0L;machine=''}
    if($LocalCheckpoint){Assert-LocalTaskCheckpoint $LocalCheckpoint;$value|Add-Member NoteProperty localCheckpoint $LocalCheckpoint}
    if($RouteReceipt){Assert-TaskRouteReceipt $RouteReceipt;$value|Add-Member NoteProperty route $RouteReceipt}
    $value
}
function Assert-TaskAgentHandover($Value,$Task,[long]$Fence) {
    if($Value -isnot [pscustomobject]){throw 'Invalid handover shape.'}
    $required=@('version','id','repository','issue','task','fence','phase','head','base','role','provider','state','report','leaseNonce','wrapperPid','wrapperStarted','machine')
    if($Value.PSObject.Properties['localCheckpoint']){$required+=@('localCheckpoint');Assert-LocalTaskCheckpoint $Value.localCheckpoint}
    if($Value.PSObject.Properties['route']){
        $required+=@('route');Assert-TaskRouteReceipt $Value.route
        if($Value.route.mode -cne 'legacy'){
            $expectedProvider=if($Value.route.mode -ceq 'cloud' -or $Value.route.role -cin 'review','triage'){'Codex'}else{'Ollama'}
            if($Value.provider -cne $expectedProvider -or $Value.route.role -ceq 'fallback' -or
                ($Value.route.mode -ceq 'local-only' -and $Value.provider -ceq 'Codex')){throw 'Invocation receipt contradicts routed provider policy.'}
        }
    }
    $actual=@($Value.PSObject.Properties.Name)
    if($actual.Count -ne $required.Count -or @($required|Where-Object {$_ -cnotin $actual}).Count){throw 'Unexpected handover keys.'}
    foreach($key in 'id','repository','task','phase','head','base','role','provider','state','report','leaseNonce','machine'){
        if($Value.$key -isnot [string]){throw 'Handover field must be scalar text.'}
    }
    if(!$Value -or $Value -isnot [pscustomobject] -or @($Value.PSObject.Properties).Count -notin 17,18,19 -or
        ($Value.version -isnot [int] -and $Value.version -isnot [long]) -or $Value.version -ne 1 -or
        ($Value.issue -isnot [int] -and $Value.issue -isnot [long]) -or ($Value.fence -isnot [int] -and $Value.fence -isnot [long]) -or
        $Value.id -isnot [string] -or $Value.id -cnotmatch '\A[a-f0-9]{32}\z' -or
        $Value.repository -cne $Task.repository -or $Value.issue -ne $Task.issue -or $Value.task -cne $Task.task -or
        $Value.fence -ne $Fence -or $Value.phase -cne $Task.phase -or $Value.head -cne $Task.head -or $Value.base -cne $Task.base -or
        $Value.role -cnotin 'implementation','review','triage','conflict-repair','analysis','code-change' -or
        ($Value.wrapperPid -isnot [int] -and $Value.wrapperPid -isnot [long]) -or
        ($Value.wrapperStarted -isnot [int] -and $Value.wrapperStarted -isnot [long]) -or
        $Value.wrapperPid -lt 0 -or $Value.wrapperStarted -lt 0 -or
        ($Value.leaseNonce -and $Value.leaseNonce -cnotmatch '\A[a-f0-9]{32}\z') -or
        (($Value.wrapperPid -or $Value.wrapperStarted -or $Value.machine) -and
            (!$Value.leaseNonce -or $Value.wrapperPid -le 0 -or $Value.wrapperStarted -le 0 -or $Value.machine -ine [Environment]::MachineName)) -or
        $Value.provider -cnotin 'Codex','Ollama' -or $Value.state -cnotin 'started','returned','failed','paused','cancelled','incomplete' -or
        $Value.report -isnot [string] -or $Value.report -cnotmatch '\A[A-Za-z0-9_.-]{1,120}\z' -or $Value.report -in '.','..'){
        throw 'Invalid scoped agent handover.'
    }
}
function Write-TaskAgentHandover([string]$RunDirectory,$Value,$Task,[long]$Fence) {
    Assert-TaskAgentHandover $Value $Task $Fence
    $dir=Get-Item -LiteralPath $RunDirectory -Force -ErrorAction Stop
    if(!$dir.PSIsContainer -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Invalid agent handover directory.'}
    $path=Join-Path $RunDirectory "agent-handover-$($Value.id).json"
    if(Test-Path -LiteralPath $path){
        $existingFile=Get-Item -LiteralPath $path -Force
        if($existingFile.Attributes -band [IO.FileAttributes]::ReparsePoint -or $existingFile.Length -gt 4096){throw 'Invalid existing agent handover.'}
        $existing=ConvertFrom-UniquePhaseJson (Get-Content -LiteralPath $path -Raw)
        Assert-TaskAgentHandover $existing $Task $Fence
        foreach($name in 'id','role','provider','report'){if($existing.$name -cne $Value.$name){throw 'Agent handover identity changed.'}}
        $oldCheckpoint=if($existing.PSObject.Properties['localCheckpoint']){$existing.localCheckpoint}
        $newCheckpoint=if($Value.PSObject.Properties['localCheckpoint']){$Value.localCheckpoint}
        if((ConvertTo-Json -InputObject $oldCheckpoint -Compress) -cne (ConvertTo-Json -InputObject $newCheckpoint -Compress)){throw 'Local candidate checkpoint changed.'}
        $oldRoute=if($existing.PSObject.Properties['route']){$existing.route}
        $newRoute=if($Value.PSObject.Properties['route']){$Value.route}
        if((ConvertTo-Json -InputObject $oldRoute -Compress) -cne (ConvertTo-Json -InputObject $newRoute -Compress)){throw 'Invocation route receipt changed.'}
        if($existing.state -cne 'started' -and $existing.state -cne $Value.state){throw 'Terminal agent handover is immutable.'}
        foreach($name in 'leaseNonce','wrapperPid','wrapperStarted','machine'){
            if($existing.$name -and $existing.$name -cne $Value.$name){throw 'Agent launch identity changed.'}
        }
        if($existing.state -ceq $Value.state -and $existing.leaseNonce -ceq $Value.leaseNonce -and
            $existing.wrapperPid -eq $Value.wrapperPid -and $existing.wrapperStarted -eq $Value.wrapperStarted -and $existing.machine -ceq $Value.machine){return}
        if($existing.state -cne 'started'){throw 'Terminal agent launch identity is immutable.'}
    }else{
        if($Value.state -cne 'started'){throw 'Missing initial agent handover.'}
        # Enforce the reader's storage bound before any new model invocation.
        if(@(Get-ChildItem -LiteralPath $RunDirectory -File -Filter 'agent-handover-*.json').Count -ge 32){throw 'Agent handover capacity exhausted before dispatch.'}
    }
    $temp="$path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temp,($Value|ConvertTo-Json -Compress),[Text.UTF8Encoding]::new($false))
        Move-StateFileWithRetry $temp $path
    }finally{if(Test-Path -LiteralPath $temp){Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue}}
}
function Read-TaskAgentHandovers([string]$RunDirectory,$Task,[long]$Fence) {
    if(!$RunDirectory){return}
    $dir=Get-Item -LiteralPath $RunDirectory -Force -ErrorAction Stop
    if(!$dir.PSIsContainer -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Invalid handover run directory.'}
    $files=@(Get-ChildItem -LiteralPath $RunDirectory -File -Filter 'agent-handover-*.json' | Sort-Object Name)
    if($files.Count -gt 32){throw 'Agent handover count exceeds safe bound.'}
    foreach($file in $files){
        if($file.Attributes -band [IO.FileAttributes]::ReparsePoint -or $file.Length -gt 4096){throw 'Invalid agent handover storage.'}
        $value=ConvertFrom-UniquePhaseJson (Get-Content -LiteralPath $file.FullName -Raw)
        Assert-TaskAgentHandover $value $Task $Fence
        if($file.Name -cne "agent-handover-$($value.id).json"){throw 'Agent handover filename identity mismatch.'}
        # A stopped worker can leave the durable start record. The dispatcher
        # records it as incomplete, never as a successful model response.
        if($value.state -ceq 'started'){$value.state='incomplete'}
        $value
    }
}
# A follow-up intent is derived only from the dispatcher-observed milestone.
# It records a goal, not permission to claim/merge or select arbitrary models.
function New-TaskHandoverBatch($Task,[long]$Fence,$Receipts,[string]$Outcome,[string]$Milestone,$Successor=$null,[long]$ReceiptFence=0) {
    $next=if($Outcome -ceq 'completed' -and $Milestone -ceq 'review' -and $Task.phase -cin 'implementation','repair'){
        [ordered]@{role='independent-review';goal='Review the current verified pull request';risk='independent-review-required'}
    }elseif($Outcome -ceq 'completed' -and $Milestone -ceq 'approved' -and $Task.phase -ceq 'review'){
        [ordered]@{role='verification';goal='Revalidate all mandatory verification and merge gates';risk='mandatory-gates'}
    }else{$null}
    if($next){
        $identity="$($Task.repository)|$($Task.issue)|$($Task.task)|$($next.role)|$Milestone"
        $next['intentId']=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($identity))).ToLowerInvariant()
        $next['evidenceRefs']=@($Receipts|ForEach-Object id)
        if($Successor){
            $expectedPhase=if($next.role -ceq 'independent-review'){'review'}else{'merge'}
            if($Successor -isnot [pscustomobject] -or $Successor.phase -isnot [string] -or $Successor.phase -cne $expectedPhase -or
                $Successor.head -isnot [string] -or $Successor.head -cnotmatch '\A[a-f0-9]{40}\z' -or
                $Successor.base -isnot [string] -or $Successor.base -cnotmatch '\A[a-f0-9]{40}\z' -or
                $Successor.goalHash -isnot [string] -or $Successor.goalHash -cnotmatch '\A[a-f0-9]{64}\z' -or
                ($expectedPhase -ceq 'merge' -and ($Successor.head -cne $Task.head -or $Successor.base -cne $Task.base))){
                throw 'Invalid exact dispatcher successor scope.'
            }
            $key="$($Task.repository)|$($Task.issue)|$expectedPhase|$($Successor.goalHash)|$($Successor.head)|$($Successor.base)"
            $next['taskId']=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($key))).ToLowerInvariant().Substring(0,32)
            $next['phase']=$expectedPhase
            $next['head']=$Successor.head
            $next['base']=$Successor.base
            $next['goalHash']=$Successor.goalHash
        }
    }
    $batch=[pscustomobject][ordered]@{version=1;outcome=$Outcome;milestone=$Milestone;attempts=@($Receipts);next=$next}
    if($ReceiptFence){$batch|Add-Member NoteProperty receiptFence $ReceiptFence}
    $batch
}
function Assert-TaskHandoverBatch($Batch,$Task,[long]$Fence) {
    if($Batch -isnot [pscustomobject]){throw 'Invalid handover batch shape.'}
    $actual=@($Batch.PSObject.Properties.Name)
    $required=@('version','outcome','milestone','attempts','next')
    if($Batch.PSObject.Properties['receiptFence']){$required+=@('receiptFence')}
    if($actual.Count -ne $required.Count -or @($required|Where-Object {$_ -cnotin $actual}).Count -or
        ($Batch.version -isnot [int] -and $Batch.version -isnot [long]) -or
        $Batch.outcome -isnot [string] -or $Batch.milestone -isnot [string]){throw 'Invalid handover batch keys or scalar fields.'}
    if($Batch -isnot [pscustomobject] -or @($Batch.PSObject.Properties).Count -notin 5,6 -or $Batch.version -ne 1 -or
        $Batch.outcome -cnotin 'completed','failed','deferred','cancelled','interrupted' -or
        $Batch.milestone -cnotin 'closed','implement','inProgress','review','approved','changes','error','human','technical','unlabelled','ambiguous','unknown' -or
        $Batch.attempts -isnot [array] -or $Batch.attempts.Count -gt 32){throw 'Invalid scoped task handover batch.'}
    $ids=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($receipt in $Batch.attempts){
        Assert-TaskAgentHandover $receipt $Task $Fence
        if($receipt.state -ceq 'started' -or !$ids.Add($receipt.id)){throw 'Duplicate or nonterminal handover record.'}
    }
    $successor=if($Batch.next -and ($Batch.next -is [Collections.IDictionary] -and $Batch.next.Contains('taskId') -or $Batch.next.PSObject.Properties['taskId'])){
        [pscustomobject]@{phase=$Batch.next.phase;head=$Batch.next.head;base=$Batch.next.base;goalHash=$Batch.next.goalHash}
    }
    $expected=New-TaskHandoverBatch $Task $Fence $Batch.attempts $Batch.outcome $Batch.milestone $successor
    if((ConvertTo-Json -InputObject $expected.next -Compress) -cne (ConvertTo-Json -InputObject $Batch.next -Compress)){throw 'Untrusted next-task intent.'}
}
function Get-DispatcherGoalHash($Issue) {
    if(!$Issue -or $Issue.title -isnot [string] -or $Issue.body -isnot [string]){return}
    # Length-framed UTF-8 tuple, not a delimiter-ambiguous concatenation.
    $titleBytes=[Text.Encoding]::UTF8.GetBytes($Issue.title)
    $bodyBytes=[Text.Encoding]::UTF8.GetBytes($Issue.body)
    $framed="$($titleBytes.Length):$($Issue.title)$($bodyBytes.Length):$($Issue.body)"
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($framed))).ToLowerInvariant()
}
function New-IssueEligibilityScope([string]$Role,[string]$GoalHash,[string]$Head,[string]$Base,[string]$Blocker='none') {
    if($Role -cnotin 'implementation','independent-review','merge-gate','triage','repair','conflict-repair' -or
        $GoalHash -cnotmatch '\A[a-f0-9]{64}\z' -or $Head -cnotmatch '\A[a-f0-9]{40}\z' -or $Base -cnotmatch '\A[a-f0-9]{40}\z' -or
        $Blocker -cnotmatch '\A(?:none|[a-f0-9]{64})\z'){throw 'Invalid exact eligibility scope.'}
    [pscustomobject][ordered]@{role=$Role;goalHash=$GoalHash;head=$Head;base=$Base;blocker=$Blocker}
}
function Assert-IssueEligibilityScope($Scope) {
    $keys=@('role','goalHash','head','base','blocker')
    if($Scope -isnot [pscustomobject] -or @($Scope.PSObject.Properties).Count -ne 5 -or
        @($keys|Where-Object {$_ -cnotin $Scope.PSObject.Properties.Name}).Count){throw 'Invalid eligibility scope shape.'}
    foreach($name in $keys){if($Scope.$name -isnot [string]){throw 'Eligibility scope fields must be scalar.'}}
    $null=New-IssueEligibilityScope $Scope.role $Scope.goalHash $Scope.head $Scope.base $Scope.blocker
}
function Test-IssueEligibilityScope($Left,$Right) {
    if(!$Left -or !$Right){return $false}
    Assert-IssueEligibilityScope $Left;Assert-IssueEligibilityScope $Right
    foreach($name in 'role','goalHash','head','base','blocker'){if($Left.$name -cne $Right.$name){return $false}}
    return $true
}
function Get-DispatcherIssueEligibility($Item,$Pull,$State,[string]$LockDirectory) {
    if(!$Pull){return} # A verified absent PR is handled by guarded local checkout.
    if(!$Item.PSObject.Properties['GoalHash'] -or !$Item.GoalHash -or
        $Pull.headRefOid -isnot [string] -or $Pull.baseRefOid -isnot [string] -or
        $Pull.headRefOid -cnotmatch '\A[a-f0-9]{40}\z' -or $Pull.baseRefOid -cnotmatch '\A[a-f0-9]{40}\z'){
        throw 'Known PR has unavailable exact goal/candidate evidence; no unscoped agent task.'
    }
    $role=switch($Item.Kind){
        {$_ -in 'implement','recover'}{'implementation';break}
        {$_ -in 'review','cloud-review'}{'independent-review';break}
        'ci-gate'{'merge-gate';break}
        'triage'{'triage';break}
        {$_ -in 'repair','repair-recover'}{'repair';break}
        'merge-conflict'{'conflict-repair';break}
        default{return}
    }
    $blocker='none'
    if($role -cin 'implementation','repair'){
        $suffix=if($role -ceq 'repair'){'error-repair'}else{'correction'}
        $kind=if($role -ceq 'repair'){'error-repair'}else{'review-correction'}
        $path=Join-Path $LockDirectory "$($Item.Key).$suffix.json"
        if(Test-Path -LiteralPath $path){
            $file=Get-Item -LiteralPath $path -Force
            if($file.Length -gt 65536 -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Untrusted handoff evidence for known PR.'}
            $record=ConvertFrom-UniquePhaseJson (Get-Content -LiteralPath $path -Raw)
            $disposition=Get-AgentHandoffRecordDisposition $record $kind $Item.Repo $Item.Number $Pull -Resume
            if($disposition -ceq 'current'){
                $identity=if($record.PSObject.Properties['id']){[string]$record.id}else{"$($record.commentId)|$($record.sha)|$($record.pr)|$($record.round)"}
                $blocker=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($identity))).ToLowerInvariant()
            }elseif($disposition -cnotin 'done','blocked'){throw 'Known PR handoff is stale or invalid; deterministic reconciliation required.'}
        }elseif($role -ceq 'repair'){throw 'Known PR repair has no verified handoff; deterministic reconciliation required.'}
    }elseif($role -ceq 'triage'){
        $prior=@($State.tasks|Where-Object {$_.status -cin 'failed','technical-blocked' -and $_.PSObject.Properties['eligibility'] -and $_.eligibility.role -cne 'triage'}|Sort-Object lastEvent -Descending|Select-Object -First 1)
        if(!$prior.Count){throw 'Known PR triage has no scoped failure evidence; reconcile before model use.'}
        $blocker=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("$($prior[0].id)|$($prior[0].lastEvent)"))).ToLowerInvariant()
    }
    New-IssueEligibilityScope $role $Item.GoalHash $Pull.headRefOid $Pull.baseRefOid $blocker
}
function New-IssueTaskEvent([string]$Id,[string]$Task,[string]$Phase,[string]$Kind,[string]$Priority='normal',[string]$Head='', [string]$Base='', [string]$Summary='',$Handover=$null,$Eligibility=$null) {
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
    $value=[pscustomobject]@{id=$Id;task=$Task;phase=$Phase;kind=$Kind;priority=$Priority;head=$Head;base=$Base;summary=$Summary}
    if($Eligibility){
        if($Kind -cne 'queued'){throw 'Eligibility scope is immutable queued task metadata.'}
        Assert-IssueEligibilityScope $Eligibility
        $value|Add-Member NoteProperty eligibility $Eligibility
    }
    if($Handover){
        if($Kind -cnotin 'completed','failed','deferred','cancelled','technical-deferred','technical-blocked'){throw 'Handover requires terminal attempt event.'}
        $value|Add-Member NoteProperty handover $Handover
    }
    $value
}
function Add-IssueExecutionEvent($State,$Event,[string]$Actor,[long]$Fence) {
    Assert-IssueExecutionClaim $State $Actor $Fence
    Test-IssueExecutionIdentity $State $State.repository $State.issue
    $batch=if($Event.PSObject.Properties['handover']){$Event.handover}
    if($batch){
        $task=[pscustomobject]@{repository=$State.repository;issue=$State.issue;task=$Event.task;phase=$Event.phase;head=$Event.head;base=$Event.base}
        $receiptFence=$Fence
        if($batch.PSObject.Properties['receiptFence']){
            if($batch.receiptFence -isnot [long] -and $batch.receiptFence -isnot [int]){throw 'Invalid original receipt fence.'}
            if(!$State.claim.PSObject.Properties['launch'] -or $State.claim.launch.task -cne $Event.task -or
                $State.claim.launch.fence -ne $batch.receiptFence -or $batch.receiptFence -gt $Fence -or $batch.outcome -cnotin 'interrupted','deferred'){
                throw 'Unbound recovered receipt fence.'
            }
            $receiptFence=[long]$batch.receiptFence
        }
        Assert-TaskHandoverBatch $batch $task $receiptFence
        $expectedOutcome=if($Event.kind -cin 'technical-deferred','technical-blocked'){'interrupted'}else{$Event.kind}
        if($batch.outcome -cne $expectedOutcome){throw 'Handover outcome differs from terminal event.'}
    }
    $eligibility=if($Event.PSObject.Properties['eligibility']){$Event.eligibility}
    $value=New-IssueTaskEvent $Event.id $Event.task $Event.phase $Event.kind $Event.priority $Event.head $Event.base $Event.summary $batch $eligibility
    $existing=@($State.events|Where-Object id -ceq $value.id)
    if($existing.Count){
        if($existing.Count -ne 1){throw 'Duplicate stored event identity.'}
        $previous=$existing[0]
        foreach($name in 'task','phase','kind','priority','head','base','summary'){if($previous.$name -cne $value.$name){throw 'Conflicting event identity.'}}
        $oldEligibility=if($previous.PSObject.Properties['eligibility']){$previous.eligibility}
        if(($oldEligibility -or $eligibility) -and !(Test-IssueEligibilityScope $oldEligibility $eligibility)){throw 'Conflicting eligibility identity.'}
        $oldBatch=if($previous.PSObject.Properties['handover']){$previous.handover}
        if((ConvertTo-Json -InputObject $oldBatch -Compress -Depth 8) -cne (ConvertTo-Json -InputObject $batch -Compress -Depth 8)){throw 'Conflicting event handover.'}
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
        $queued=[pscustomobject]@{id=$Event.task;phase=$Event.phase;priority=$Event.priority;head=$Event.head;base=$Event.base;status='queued';summary=$Event.summary;lastEvent=$Event.sequence}
        if($Event.PSObject.Properties['eligibility']){$queued|Add-Member NoteProperty eligibility $Event.eligibility}
        return @($next)+@($queued)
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
    if($previous.PSObject.Properties['eligibility']){$updated|Add-Member NoteProperty eligibility $previous.eligibility}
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
        $left=if($task.PSObject.Properties['eligibility']){$task.eligibility};$right=if($canonical[0].PSObject.Properties['eligibility']){$canonical[0].eligibility}
        if(($left -or $right) -and !(Test-IssueEligibilityScope $left $right)){throw 'Open task eligibility differs from canonical projection.'}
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
    $context=[pscustomobject]@{repository=$State.repository;issue=$State.issue;task=$task.id;phase=$task.phase;priority=$task.priority;head=$task.head;base=$task.base;status=$task.status;summary=$task.summary}
    if($task.PSObject.Properties['eligibility']){$context|Add-Member NoteProperty eligibility $task.eligibility}
    $context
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

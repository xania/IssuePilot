. "$PSScriptRoot/phase-report.ps1"
# Dispatcher-owned per-issue technical hold metadata, beside the existing
# issue locks. Workers write under their existing issue lock; the dispatcher
# retains the selected ledger task as deferred, never transfers its claim.
function Get-TechnicalHoldLabel($Labels) {
    $value=if($Labels -is [Collections.IDictionary]){$Labels['technical']}elseif($Labels.PSObject.Properties['technical']){$Labels.technical}
    if($value){return [string]$value}
    'technical-hold'
}
function Get-IssueTechnicalHoldPath([string]$LockDirectory,[string]$Repository,[int]$Issue) {
    if($Repository -cnotmatch '\A[A-Za-z0-9-]+/[A-Za-z0-9_.-]+\z' -or $Repository.Split('/')[1] -in '.','..' -or $Issue -le 0){throw 'Invalid technical hold scope.'}
    Join-Path $LockDirectory ($Repository.ToLowerInvariant().Replace('/','!')+"!$Issue.technical-hold.json")
}
function New-IssueTechnicalHold([string]$Repository,[int]$Issue,$Task,[string]$Code,[string]$Diagnostic,[string]$Stage,[string]$Run,$Dependency=$null) {
    $null=Get-IssueTechnicalHoldPath '.' $Repository $Issue
    if($Code -cnotmatch '\A[a-z][a-z0-9-]{0,63}\z' -or !$Diagnostic -or $Diagnostic.Length -gt 300 -or $Diagnostic -match '[\x00-\x1f\x7f]' -or
        $Stage -cnotmatch '\A[a-zA-Z0-9 _-]{1,80}\z' -or $Run -cnotmatch '\A[a-zA-Z0-9_!-]{1,160}\z'){throw 'Invalid bounded technical hold diagnosis.'}
    $taskId='';$phase='';$head='';$base='';$priority=''
    if($Task){
        if($Task.repository -cne $Repository.ToLowerInvariant() -or $Task.issue -ne $Issue -or $Task.task -cnotmatch '\A[a-f0-9]{32}\z' -or
            $Task.phase -cnotin 'planning','implementation','verification','review','repair','merge' -or $Task.priority -cnotin 'high','normal','low' -or
            (($Task.head -or $Task.base) -and ($Task.head -cnotmatch '\A[a-f0-9]{40}\z' -or $Task.base -cnotmatch '\A[a-f0-9]{40}\z'))){throw 'Invalid technical hold task.'}
        $taskId=[string]$Task.task;$phase=[string]$Task.phase;$head=[string]$Task.head;$base=[string]$Task.base;$priority=[string]$Task.priority
    }
    $trigger='technical-diagnosis';$dependencyRecord=$null
    if($Dependency){
        $dependencyNames=if($Dependency -is [Collections.IDictionary]){@($Dependency.Keys)}else{@($Dependency.PSObject.Properties.Name)}
        if($dependencyNames.Count -ne 3 -or @($dependencyNames|Where-Object {$_ -cnotin 'repository','pull','head'}).Count){throw 'Invalid trusted dependency fields.'}
        if($phase -cne 'review' -or !$head -or !$base -or $Dependency.repository -isnot [string] -or
            $Dependency.repository -cnotmatch '\A[A-Za-z0-9-]+/[A-Za-z0-9_.-]+\z' -or $Dependency.repository.Split('/')[1] -in '.','..' -or
            ($Dependency.pull -isnot [int] -and $Dependency.pull -isnot [long]) -or $Dependency.pull -le 0 -or
            $Dependency.head -isnot [string] -or $Dependency.head -cnotmatch '\A[a-f0-9]{40}\z'){throw 'Invalid trusted dependency trigger.'}
        $trigger='exact-dependency-pr-merged'
        $dependencyRecord=[ordered]@{repository=$Dependency.repository.ToLowerInvariant();pull=$Dependency.pull;head=$Dependency.head}
    }
    [pscustomobject][ordered]@{version=1;repository=$Repository.ToLowerInvariant();issue=$Issue;task=$taskId;phase=$phase;head=$head;base=$base;priority=$priority;code=$Code;diagnostic=$Diagnostic;stage=$Stage;run=$Run;trigger=$trigger;dependency=$dependencyRecord}
}
function Read-IssueTechnicalHold([string]$LockDirectory,[string]$Repository,[int]$Issue) {
    $path=Get-IssueTechnicalHoldPath $LockDirectory $Repository $Issue
    if(!(Test-Path -LiteralPath $path)){return}
    $file=Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if($file.PSIsContainer -or $file.LinkType -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $file.Length -gt 4096){throw 'Untrusted technical hold record.'}
    $r=ConvertFrom-UniquePhaseJson (Get-Content -LiteralPath $path -Raw)
    if($r -isnot [pscustomobject] -or @($r.PSObject.Properties).Count -ne 14 -or ($r.version -isnot [int] -and $r.version -isnot [long]) -or $r.version -ne 1 -or
        $r.repository -isnot [string] -or $r.repository -cne $Repository.ToLowerInvariant() -or
        ($r.issue -isnot [int] -and $r.issue -isnot [long]) -or $r.issue -ne $Issue){throw 'Invalid technical hold identity.'}
    foreach($name in 'task','phase','head','base','priority','code','diagnostic','stage','run','trigger'){if($r.$name -isnot [string]){throw 'Invalid technical hold field.'}}
    $task=if($r.task){[pscustomobject]@{repository=$r.repository;issue=$r.issue;task=$r.task;phase=$r.phase;head=$r.head;base=$r.base;priority=$r.priority}}
    $check=New-IssueTechnicalHold $Repository $Issue $task $r.code $r.diagnostic $r.stage $r.run $r.dependency
    foreach($name in 'task','phase','head','base','priority','trigger'){if($check.$name -cne $r.$name){throw 'Technical hold scope mismatch.'}}
    $check
}
function Write-IssueTechnicalHold([string]$LockDirectory,$Record) {
    $path=Get-IssueTechnicalHoldPath $LockDirectory $Record.repository $Record.issue
    # Caller holds the ordinary issue lock. Never overwrite a prior unresolved
    # diagnosis or create a new automatic release condition over an old hold.
    $existing=Read-IssueTechnicalHold $LockDirectory $Record.repository $Record.issue
    if($existing){return $existing}
    $dir=Get-Item -LiteralPath $LockDirectory -Force -ErrorAction Stop
    if(!$dir.PSIsContainer -or $dir.LinkType -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Untrusted technical hold directory.'}
    $temp="$path.$PID.$([guid]::NewGuid().ToString('N')).tmp"
    try{
        [IO.File]::WriteAllText($temp,(ConvertTo-Json -InputObject $Record -Depth 5 -Compress),[Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temp,$path)
    }finally{Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue}
    Read-IssueTechnicalHold $LockDirectory $Record.repository $Record.issue
}
function Test-IssueTechnicalHoldTask($Hold,$Task) {
    return ($Hold -and $Task -and $Hold.repository -ceq $Task.repository -and $Hold.issue -eq $Task.issue -and
        $Hold.task -ceq $Task.task -and $Hold.phase -ceq $Task.phase -and $Hold.head -ceq $Task.head -and $Hold.base -ceq $Task.base -and $Hold.priority -ceq $Task.priority)
}
function Test-TechnicalHoldReviewCandidate($Hold,$Issue,[string]$Repository,[int]$Number) {
    $pr=Get-OpenPR $Repository $Number
    return ($pr -and (Test-IntegrationPR $pr $pr $Repository $Number) -and $pr.headRefOid -ceq $Hold.head -and $pr.baseRefOid -ceq $Hold.base -and
        (Get-LiveBranchCommit $Repository $pr.baseRefName) -ceq $Hold.base -and (Get-LiveBranchCommit $Repository $pr.headRefName) -ceq $Hold.head -and !(Test-Blocked $Issue $Repository))
}
function Register-IssueTechnicalDependency([string]$Repository,[int]$Issue,[string]$TaskId,$Dependency,[string]$LockDirectory,[string]$ExecutionRoot,$Labels,[string[]]$Owners) {
    # Trusted dispatcher/operator entry only. No candidate/model input or
    # arbitrary recovery predicates. Never replace security/terminal holds.
    if($Repository.Split('/')[0] -notin $Owners -or $TaskId -cnotmatch '\A[a-f0-9]{32}\z'){throw 'Invalid enrollment scope.'}
    $key=Get-Key $Repository $Issue
    $lock=Enter-Lock $key
    if(!$lock){throw 'Issue is currently locked; enrollment deferred.'}
    try{
        foreach($suffix in 'isolation-hold','handoff-hold','integration-hold','agent','running'){
            if(Test-Path -LiteralPath (Join-Path $LockDirectory "$key.$suffix")){throw 'Retained safety or process marker prevents enrollment.'}
        }
        $hold=Read-IssueTechnicalHold $LockDirectory $Repository $Issue
        if(!$hold -or $hold.task -cne $TaskId -or $hold.trigger -cne 'technical-diagnosis' -or $hold.code -cne 'review-inconclusive'){throw 'Only an existing inconclusive review hold can be enrolled.'}
        $ledger=Read-IssueExecutionState $ExecutionRoot $Repository $Issue
        if($ledger.claim){throw 'Active claim prevents enrollment.'}
        $task=Get-IssueExecutionTask $ledger $TaskId
        if($task.status -cne 'deferred' -or !(Test-IssueTechnicalHoldTask $hold $task)){throw 'Exact deferred review task unavailable.'}
        $record=New-IssueTechnicalHold $Repository $Issue $task 'dependency-pr-pending' $hold.diagnostic $hold.stage $hold.run $Dependency
        if($record.dependency.repository.Split('/')[0] -notin $Owners){throw 'Dependency outside trusted repository owners.'}
        $current=Invoke-Checked gh @('api',"repos/$Repository/issues/$Issue")|ConvertFrom-Json
        if($current.state -cne 'open' -or $current.number -ne $Issue -or (Get-IssueExecutionMilestone $current $Labels) -cne 'technical' -or
            (Get-IssuePriority @($current.labels.name)) -cne $hold.priority -or !(Test-TechnicalHoldReviewCandidate $hold $current $Repository $Issue)){throw 'Current held candidate scope cannot be verified.'}
        $pr=Get-OpenPR $Repository $Issue
        if($record.dependency.repository -ieq $Repository -and $record.dependency.pull -eq $pr.number){throw 'A review cannot depend on merging its own PR.'}
        $dependencyPr=Invoke-Checked gh @('pr','view',"$($record.dependency.pull)",'-R',$record.dependency.repository,'--json','number,url,state,headRefOid')|ConvertFrom-Json
        if(($dependencyPr.number -isnot [int] -and $dependencyPr.number -isnot [long]) -or $dependencyPr.number -ne $record.dependency.pull -or
            $dependencyPr.url -isnot [string] -or $dependencyPr.url -ine "https://github.com/$($record.dependency.repository)/pull/$($record.dependency.pull)" -or
            $dependencyPr.state -isnot [string] -or $dependencyPr.state -cnotin 'OPEN','MERGED' -or $dependencyPr.headRefOid -isnot [string] -or $dependencyPr.headRefOid -cne $record.dependency.head){throw 'Exact dependency pull request cannot be verified.'}
        # Enrollment replaces only this existing diagnosis under its lock; the
        # existing hold remains until a future exact-condition discovery pass.
        $path=Get-IssueTechnicalHoldPath $LockDirectory $Repository $Issue
        $dir=Get-Item -LiteralPath $LockDirectory -Force -ErrorAction Stop
        if(!$dir.PSIsContainer -or $dir.LinkType -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Untrusted technical hold directory.'}
        $temp="$path.$PID.$([guid]::NewGuid().ToString('N')).tmp"
        try{
            [IO.File]::WriteAllText($temp,(ConvertTo-Json -InputObject $record -Depth 5 -Compress),[Text.UTF8Encoding]::new($false))
            [IO.File]::Move($temp,$path,$true)
        }finally{Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue}
        Read-IssueTechnicalHold $LockDirectory $Repository $Issue
    }finally{$lock.Dispose()}
}
function Try-ReleaseIssueTechnicalHold([string]$Repository,[int]$Issue,[string]$LockDirectory,[string]$ExecutionRoot,$Labels,[string[]]$Owners) {
    # Only one deliberately narrow automatic condition: a trusted registered
    # dependency PR merged at the recorded exact head, and unchanged review
    # candidate/task. No model text creates triggers; no safety hold is cleared.
    $hold=Read-IssueTechnicalHold $LockDirectory $Repository $Issue
    if(!$hold -or $hold.trigger -cne 'exact-dependency-pr-merged'){return}
    $key=Get-Key $Repository $Issue
    $lock=Enter-Lock $key
    if(!$lock){return}
    try{
        $hold=Read-IssueTechnicalHold $LockDirectory $Repository $Issue
        if(!$hold -or $hold.trigger -cne 'exact-dependency-pr-merged' -or $hold.dependency.repository.Split('/')[0] -notin $Owners){return}
        foreach($suffix in 'isolation-hold','handoff-hold','integration-hold','agent','running'){
            if(Test-Path -LiteralPath (Join-Path $LockDirectory "$key.$suffix")){return}
        }
        $ledger=Read-IssueExecutionState $ExecutionRoot $Repository $Issue
        if($ledger.claim){return}
        $task=Get-IssueExecutionTask $ledger $hold.task
        if($task.status -cne 'deferred' -or !(Test-IssueTechnicalHoldTask $hold $task)){return}
        $current=Invoke-Checked gh @('api',"repos/$Repository/issues/$Issue")|ConvertFrom-Json
        if($current.state -cne 'open' -or $current.number -ne $Issue -or (Get-IssuePriority @($current.labels.name)) -cne $hold.priority){return}
        $milestone=Get-IssueExecutionMilestone $current $Labels
        if($milestone -cnotin 'technical','review'){return}
        $dependency=Invoke-Checked gh @('pr','view',"$($hold.dependency.pull)",'-R',$hold.dependency.repository,'--json','number,url,state,headRefOid')|ConvertFrom-Json
        if(($dependency.number -isnot [int] -and $dependency.number -isnot [long]) -or $dependency.number -ne $hold.dependency.pull -or $dependency.url -isnot [string] -or $dependency.url -ine "https://github.com/$($hold.dependency.repository)/pull/$($hold.dependency.pull)" -or
            $dependency.state -isnot [string] -or $dependency.state -cne 'MERGED' -or $dependency.headRefOid -isnot [string] -or $dependency.headRefOid -cne $hold.dependency.head){return}
        if(!(Test-TechnicalHoldReviewCandidate $hold $current $Repository $Issue)){return}
        if($milestone -ceq 'technical'){
            $null=Invoke-Checked gh @('issue','edit',"$Issue",'-R',$Repository,'--remove-label',(Get-TechnicalHoldLabel $Labels),'--add-label',$Labels.review)
        }
        $confirmed=Invoke-Checked gh @('api',"repos/$Repository/issues/$Issue")|ConvertFrom-Json
        if((Get-IssueExecutionMilestone $confirmed $Labels) -cne 'review' -or $confirmed.number -ne $Issue -or (Get-IssuePriority @($confirmed.labels.name)) -cne $hold.priority -or !(Test-TechnicalHoldReviewCandidate $hold $confirmed $Repository $Issue)){return}
        # Same deferred task remains; normal discovery reclaims it and applies
        # all existing review/verification/CI/provenance gates.
        Remove-Item -LiteralPath (Get-IssueTechnicalHoldPath $LockDirectory $Repository $Issue) -Force -ErrorAction Stop
        $confirmed
    }finally{$lock.Dispose()}
}

function Publish-ExhaustedTechnicalHold([string]$Repository,[int]$Issue,[string]$LockDirectory,[string]$ExecutionRoot,$Task,$Labels,[string]$Run) {
    if($Task.status -cne 'technical-blocked'){return}
    $key=Get-Key $Repository $Issue
    $lock=Enter-Lock $key
    if(!$lock){return}
    try{
        $ledger=Read-IssueExecutionState $ExecutionRoot $Repository $Issue
        if($ledger.claim){return}
        $currentTask=Get-IssueExecutionTask $ledger $Task.task
        if($currentTask.status -cne 'technical-blocked' -or $currentTask.phase -cne $Task.phase -or $currentTask.head -cne $Task.head -or $currentTask.base -cne $Task.base -or $currentTask.priority -cne $Task.priority){return}
        $current=Invoke-Checked gh @('api',"repos/$Repository/issues/$Issue")|ConvertFrom-Json
        if($current.state -cne 'open' -or $current.number -ne $Issue){return}
        $milestone=Get-IssueExecutionMilestone $current $Labels
        if(($Task.phase -ceq 'review' -and $milestone -cne 'review') -or
            ($Task.phase -ceq 'implementation' -and $milestone -cnotin 'implement','inProgress') -or $Task.phase -cnotin 'review','implementation'){return}
        $hold=New-IssueTechnicalHold $Repository $Issue $currentTask 'technical-retry-exhausted' 'Automatic recovery retry exhausted for this exact task. Retained work requires technical diagnosis.' 'dispatcher' $Run
        $null=Write-IssueTechnicalHold $LockDirectory $hold
        $label=Get-TechnicalHoldLabel $Labels
        $known=Invoke-Checked gh @('api',"repos/$Repository/labels?per_page=100",'--paginate','--jq','.[].name')
        if($label -cnotin ($known -split '\r?\n')){$null=Invoke-Checked gh @('label','create',$label,'-R',$Repository,'--color','D4C5F9')}
        $previous=$Labels.$milestone
        $null=Invoke-Checked gh @('issue','edit',"$Issue",'-R',$Repository,'--remove-label',$previous,'--add-label',$label)
    }finally{$lock.Dispose()}
}
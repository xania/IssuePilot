$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../issue-execution.ps1"
function Move-StateFileWithRetry($Source,$Destination){[IO.File]::Move($Source,$Destination,$true)}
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
    'PASS: per-issue durable events, cursor, idempotent replay, exact task identity, scope isolation and atomic revisions.'
}finally{
    $resolved=(Resolve-Path -LiteralPath $root).Path
    if($resolved -eq $root -and $resolved.StartsWith((Join-Path ([IO.Path]::GetTempPath()) 'issue-execution-test-'))){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

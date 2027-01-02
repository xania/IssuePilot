param([switch]$ExecutionLedger,[switch]$DirectRecovery,[switch]$Routed,[ValidateSet("late-pr","missing-checkpoint","vanished-pr","native-goal","native-base","native-blocker")][string]$ScopeFailure)

# Real disposable repository and actual dispatcher, with mocked GitHub and
# model. A separate fixture process completes CI after code approval.
$ErrorActionPreference='Stop'
$env:FIXTURE=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-parallel-test-'+[guid]::NewGuid().ToString('N'))
$dir=$env:FIXTURE
$env:REAL_GIT=(Get-Command git -CommandType Application|Select-Object -First 1).Source
$env:PATH="$PSScriptRoot/fixtures"+[IO.Path]::PathSeparator+$env:PATH
$env:GIT_AUTHOR_NAME=$env:GIT_COMMITTER_NAME='Test'
$env:GIT_AUTHOR_EMAIL=$env:GIT_COMMITTER_EMAIL='test@example.invalid'
$null=New-Item -ItemType Directory $dir
$fixture=(New-Item -ItemType Directory "$dir/dispatcher").FullName
Copy-Item "$PSScriptRoot/../*.ps1","$PSScriptRoot/../coding-standards.json" $fixture
$common="$fixture/common.ps1"
$s=Get-Content $common -Raw
$s.Replace('([Environment]::GetFolderPath(''LocalApplicationData''))','(Join-Path $env:FIXTURE appdata)')|Set-Content $common
Get-Content -LiteralPath "$PSScriptRoot/fixtures/quota-source.ps1" | Add-Content -LiteralPath $common
$cfg=Get-Content "$PSScriptRoot/../implement.example.json" -Raw|ConvertFrom-Json
$cfg.provider='Codex';$cfg.owners=@('fixture');$cfg.cloneRoot="$dir/clones";$cfg.stateDirectory="$dir/state";$cfg.codex.executable="$PSScriptRoot/fixtures/agent-mock.ps1"
$cfg.cloudFallback=$false;$cfg.hybridReview=!$DirectRecovery;$cfg.errorTriage=$false;$cfg.autoMerge=$true
$cfg.executionStatePilot=[bool]$ExecutionLedger
if($Routed){
    if(!$ExecutionLedger){throw 'Routed fixture requires ledger'}
    $profile=[pscustomobject]@{provider='Codex';model='fixture-codex';reasoningEffort='medium'}
    $roles=[pscustomobject]@{}
    foreach($role in 'implementation','repair','conflict','integration-verification','review','triage','preliminary-review'){
        $roles|Add-Member NoteProperty $role ([pscustomobject]@{standard='fixture-cloud';elevated='fixture-cloud'})
    }
    $cfg|Add-Member NoteProperty modelRouting ([pscustomobject]@{mode='cloud';profiles=[pscustomobject]@{'fixture-cloud'=$profile};roles=$roles}) -Force
}
if($ExecutionLedger){'yes'|Set-Content "$dir/expect-execution-context"}
if($DirectRecovery){
    if(!$ExecutionLedger){throw 'Direct recovery fixture requires ledger'}
    'yes'|Set-Content "$dir/direct-recovery"
    # Simulate abrupt worker exit before changing the original implement label.
    # Only the disposable fixture copy is modified, after param binding.
    $worker=Join-Path $fixture 'worker.ps1'
    $body=Get-Content -LiteralPath $worker -Raw
    $anchor='. "$PSScriptRoot/review-policy.ps1"'
    $crash='if(!(Test-Path "$env:FIXTURE/preclaim-crash")){ "crashed"|Set-Content "$env:FIXTURE/preclaim-crash"; throw "Fixture abruptly exited before claim label" }'
    if(!$body.Contains($anchor)){throw 'Fixture worker anchor missing'}
    $body=$body.Replace($anchor,$crash+[Environment]::NewLine+$anchor)
    Set-Content -LiteralPath $worker -Value $body -NoNewline
}
if($ScopeFailure){
    if(!$ExecutionLedger){throw 'Scope failure fixture requires ledger'}
    $worker=Join-Path $fixture 'worker.ps1'
    $body=Get-Content -LiteralPath $worker -Raw
    $anchor='$issueLock = Enter-Lock $key'
    $injection=if($ScopeFailure -ceq 'late-pr'){
        'function Get-OpenPR($Repo,$Number){[pscustomobject]@{headRefOid=("a"*40);baseRefOid=("b"*40);number=33;state="OPEN"}}'
    }elseif($ScopeFailure -ceq 'missing-checkpoint'){
        'function New-GuardedLocalTaskCheckpoint { $null }'
    }else{'# No checkpoint override for the disappearing PR fixture.'}
    if(!$body.Contains($anchor)){throw 'Scope fixture anchor missing'}
    $body=$body.Replace($anchor,$injection+[Environment]::NewLine+$anchor)
    if($ScopeFailure -ceq 'vanished-pr'){
        # After exact scope admission and initial live worker check, close the
        # mock PR before the second real managed-ref observation.
        $anchor='$initialRefs=Get-ImplementationRefs $local $repo $n $base $branch'
        if(!$body.Contains($anchor)){throw 'Vanished-PR fixture anchor missing'}
        $body=$body.Replace($anchor,'Remove-Item -LiteralPath "$env:FIXTURE/pr33" -ErrorAction Stop; '+$anchor)
    }
    if($ScopeFailure -cin 'native-base','native-blocker'){
        $anchor='    Assert-ScopedTaskNativeStart $Tree $Config $Authorization'
        if(!$body.Contains($anchor)){throw 'Native base/blocker fixture anchor missing'}
        $mutation=if($ScopeFailure -ceq 'native-base'){
            '$oldFixtureBase=& $env:REAL_GIT -C "$env:FIXTURE/remote" rev-parse refs/heads/main; if($LASTEXITCODE){throw "Fixture base unavailable"}; $newFixtureBase=& $env:REAL_GIT -C "$env:FIXTURE/remote" commit-tree "$oldFixtureBase^{tree}" -p $oldFixtureBase -m "Fixture concurrent base advance"; if($LASTEXITCODE){throw "Fixture commit failed"}; & $env:REAL_GIT -C "$env:FIXTURE/remote" update-ref refs/heads/main $newFixtureBase $oldFixtureBase; if($LASTEXITCODE){throw "Fixture ref update failed"}; $newFixtureBase|Set-Content "$env:FIXTURE/native-base-drift"'
        }else{
            '$fixtureRecord=Join-Path $locks "$key.error-repair.json"; $recordBefore=Read-HybridRecord "error-repair"; if(!$recordBefore -or $recordBefore.state -cne "claimed"){throw "Fixture repair never claimed"}; $recordBefore.id|Set-Content "$env:FIXTURE/native-blocker-drift"; Remove-Item -LiteralPath $fixtureRecord -ErrorAction Stop'
        }
        $body=$body.Replace($anchor,$mutation+[Environment]::NewLine+$anchor)
    }
    if($ScopeFailure -ceq 'native-goal'){
        $anchor='    Assert-ScopedTaskNativeStart $Tree $Config $Authorization'
        if(!$body.Contains($anchor)){throw 'Native goal fixture anchor missing'}
        $body=$body.Replace($anchor,'    "missing"|Set-Content "$env:FIXTURE/missing-goal33"'+[Environment]::NewLine+$anchor)
    }
    Set-Content -LiteralPath $worker $body -NoNewline
}
$cfg|ConvertTo-Json -Depth 9|Set-Content "$dir/config.json"
function G([string[]]$Arguments){$o=& $env:REAL_GIT @Arguments;if($LASTEXITCODE){throw 'Fixture Git command failed'};return $o}
function Assert-True($Condition,$Message){if(!$Condition){throw $Message}}
try {
    G @('init','-q','-b','main',"$dir/source")
    G @('-C',"$dir/source",'commit','-qm','initial','--allow-empty')
    G @('clone','-q','--bare',"$dir/source","$dir/remote")
    'implement'|Set-Content "$dir/33"
    'pending'|Set-Content "$dir/checks33"
    if($ExecutionLedger -and !$DirectRecovery -and !$ScopeFailure){
        # Actual scheduler: a known PR and missing body must not create a task.
        $knownHead=G @('-C',"$dir/remote",'rev-parse','refs/heads/main')
        G @('-C',"$dir/remote",'update-ref','refs/heads/readypilot/issue-33',$knownHead)
        @{number=33;url='https://github.com/fixture/project/pull/33';state="OPEN";headRefOid=$knownHead;headRefName="readypilot/issue-33";baseRefName='main';body='Closes #33';isCrossRepository=$false}|ConvertTo-Json|Set-Content "$dir/pr33"
        'missing'|Set-Content "$dir/missing-goal33"
        & "$fixture/implement.ps1" -ConfigPath "$dir/config.json" -Repo fixture/project -Mode Implement -IssueNumber 33
        Assert-True (!(Test-Path "$dir/codex33") -and (Get-Content "$dir/33") -ceq 'implement') 'Known PR with missing goal admitted an agent'
        $ledgerPath="$dir/appdata/IssuePilot/issue-execution-v1/fixture!project!33.json"
        Assert-True (!(Test-Path $ledgerPath)) 'Known PR with missing goal created an unscoped durable task'
        Remove-Item -LiteralPath "$dir/pr33","$dir/missing-goal33"
        G @('-C',"$dir/remote",'update-ref','-d','refs/heads/readypilot/issue-33')
        G @('-C',"$dir/remote",'update-ref','-d','refs/pull/33/head')
        'PASS: actual dispatcher defers known PR missing goal before task creation'
    }
    if($ScopeFailure -ceq 'native-blocker'){
        $sha=G @('-C',"$dir/remote",'rev-parse','refs/heads/main')
        $repairText='Fixture verified local repair task.'
        $identity=ConvertTo-Json -Compress -InputObject @('error-repair','fixture/project',33,0,$sha,$sha,1,$repairText)
        $id=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($identity))).ToLowerInvariant()
        $lockDir="$dir/appdata/IssuePilot/locks";$null=New-Item -ItemType Directory -Path $lockDir -Force
        @{version=1;transport='local-error-v1';id=$id;repository='fixture/project';issue=33;pr=0;sha=$sha;base=$sha;round=1;state='pending';text=$repairText}|ConvertTo-Json -Compress|Set-Content "$lockDir/fixture!project!33.error-repair.json"
    }
    if($ScopeFailure -ceq 'vanished-pr'){
        $knownHead=G @('-C',"$dir/remote",'rev-parse','refs/heads/main')
        G @('-C',"$dir/remote",'update-ref','refs/heads/readypilot/issue-33',$knownHead)
        @{number=33;url='https://github.com/fixture/project/pull/33';state='OPEN';headRefOid=$knownHead;headRefName='readypilot/issue-33';baseRefName='main';body='Closes #33';isCrossRepository=$false}|ConvertTo-Json|Set-Content "$dir/pr33"
    }
    Push-Location $dir
    try {
        & "$fixture/implement.ps1" -ConfigPath "$dir/config.json" -Repo fixture/project -Mode Implement -IssueNumber 33
        if($ScopeFailure){
            Assert-True (!(Test-Path "$dir/codex33")) 'Scope failure launched a mock model'
            $file=Join-Path $dir 'appdata/IssuePilot/issue-execution-v1/fixture!project!33.json'
            $state=Get-Content -LiteralPath $file -Raw|ConvertFrom-Json
            Assert-True ($state.tasks.Count -gt 0) 'Actual worker did not receive admitted task'
            if($ScopeFailure -cin 'native-goal','native-base','native-blocker'){
                $holds=@(Get-ChildItem "$dir/state","$dir/appdata" -Recurse -File -Filter '*.technical-hold.json'|ForEach-Object {Get-Content $_.FullName -Raw|ConvertFrom-Json}|Where-Object {$_.code -ceq 'task-scope-unverified'})
                $attempts=@($state.events|Where-Object {$_.PSObject.Properties['handover']}|ForEach-Object {$_.handover.attempts})
                Assert-True ($holds.Count -eq 1 -and $attempts.Count -eq 1 -and !$attempts[0].leaseNonce -and !$attempts[0].wrapperPid -and $attempts[0].state -ceq 'paused') 'Late goal change did not persist a prelaunch technical hold receipt'
                Assert-True (@($state.tasks|Where-Object status -ceq 'deferred').Count -eq 1) 'Late goal change did not preserve the original deferred task'
                if($ScopeFailure -ceq 'native-base'){
                    $live=G @('-C',"$dir/remote",'rev-parse','refs/heads/main')
                    Assert-True ((Get-Content "$dir/native-base-drift") -ceq $live -and $attempts[0].localCheckpoint.base -cne $live) 'Fixture did not advance live base after saved local checkpoint.'
                }elseif($ScopeFailure -ceq 'native-blocker'){
                    Assert-True ($attempts[0].localCheckpoint.role -ceq 'repair' -and (Get-Content "$dir/native-blocker-drift") -ceq $attempts[0].localCheckpoint.blocker -and !(Test-Path "$dir/appdata/IssuePilot/locks/fixture!project!33.error-repair.json")) 'Fixture did not remove the exact claimed repair blocker at native boundary.'
                }
                & "$fixture/implement.ps1" -ConfigPath "$dir/config.json" -Repo fixture/project -Mode Implement -IssueNumber 33
                $after=Get-Content -LiteralPath $file -Raw|ConvertFrom-Json
                Assert-True (!(Test-Path "$dir/codex33") -and $after.cursor -eq $state.cursor) 'Unchanged missing goal relaunched or requeued a scoped model'
                "PASS: actual worker prevents model start for $ScopeFailure after the capacity gate"
                return
            }
            $expected=if($ScopeFailure -ceq 'late-pr'){'Known PR has no admitted exact task scope'}elseif($ScopeFailure -ceq 'vanished-pr'){'A PR appeared, disappeared or changed after local task admission'}else{'Current ordinary local source checkpoint unavailable'}
            $evidence=@(Get-ChildItem "$dir/state","$dir/appdata" -Recurse -File|Where-Object {$_.Name -in 'paused','run.log' -or $_.Name -like '*.technical-hold.json'}|Select-String -SimpleMatch $expected)
            Assert-True ($evidence.Count -gt 0) "Actual worker did not retain expected hold: $expected"
            "PASS: actual worker safely defers $ScopeFailure"
            return
        }
        Assert-True ((Get-Content "$dir/33") -ceq 'agent-review') 'Implementation did not queue review'
        $head=G @('-C',"$dir/remote",'rev-parse','refs/heads/readypilot/issue-33')
        if($DirectRecovery){
            & "$fixture/implement.ps1" -ConfigPath "$dir/config.json" -Repo fixture/project -Mode Review -IssueNumber 33
            Assert-True ((Get-Content "$dir/33") -ceq 'agent-approved') 'Direct retry did not retain approval'
            Assert-True (!(Test-Path "$dir/merged33")) 'Direct configuration unexpectedly enabled automatic merge'
            $file=Join-Path $dir 'appdata/IssuePilot/issue-execution-v1/fixture!project!33.json'
            $ledger=Get-Content -LiteralPath $file -Raw|ConvertFrom-Json
            Assert-True (!$ledger.claim -and $ledger.cursor -eq 10 -and $ledger.tasks.Count -eq 2) 'Direct recovery did not preserve two durable task identities'
            Assert-True (@($ledger.tasks|Where-Object status -ne 'completed').Count -eq 0) 'Direct completion not persisted'
            Assert-True ((@($ledger.tasks.phase) -join ',') -ceq 'implementation,review') 'Direct task phases changed'
            foreach($task in $ledger.tasks){
                Assert-True (@($ledger.events|Where-Object {$_.task -ceq $task.id -and $_.kind -ceq 'claimed'}).Count -eq 2) 'Interrupted task identity was replaced'
                Assert-True (@($ledger.events|Where-Object {$_.task -ceq $task.id -and $_.kind -ceq 'technical-deferred'}).Count -eq 1) 'Technical failure was not recorded exactly once'
            }
            Assert-True ($ledger.tasks[1].head -ceq $head) 'Direct review lost exact candidate head'
            Assert-True ((@(Get-Content "$dir/codex33") -join ',') -ceq 'implementation,review,review') 'Unexpected model calls after recovery'
            Assert-True (@(Get-Content "$dir/review-task-ids"|Sort-Object -Unique).Count -eq 1) 'Direct review created a different task'
            Assert-True (Test-Path "$dir/preclaim-crash") 'Preclaim crash did not execute'
            'PASS: preclaim implementation crash and direct reviewer process failure retry same task; one implementation, two reviews, exact approval, no automatic merge in direct config'
            return
        }
        $job=Start-Job -ArgumentList $dir -ScriptBlock {
            param($Directory)
            $deadline=[datetime]::UtcNow.AddSeconds(90)
            while(!(Test-Path "$Directory/pending33")){
                if([datetime]::UtcNow -gt $deadline){throw 'No CI check after review approval'}
                Start-Sleep -Milliseconds 100
            }
            if(Test-Path "$Directory/merged33"){throw 'Merged before CI passed'}
            if((Get-Content "$Directory/33") -ne 'agent-approved'){throw 'Pending CI did not retain approval'}
            'passed'|Set-Content "$Directory/checks33"
        }
        try {
            & "$fixture/implement.ps1" -ConfigPath "$dir/config.json" -Repo fixture/project -Mode Review -IssueNumber 33
            $job|Wait-Job -Timeout 5|Out-Null
            if($job.State -ne 'Completed'){throw 'CI fixture did not complete'}
            Receive-Job $job -ErrorAction Stop
        } finally {$job|Remove-Job -Force}
        Assert-True ((Get-Content "$dir/33") -ceq 'closed') 'CI gate did not merge same reviewed head'
        Assert-True ((Get-Content "$dir/merged33") -ceq $head) 'Wrong head merged'
        Assert-True ((@(Get-Content "$dir/codex33") -join ',') -ceq $(if($ExecutionLedger){'implementation,review,review'}else{'implementation,review'})) 'CI-only gate invoked another agent'
        Assert-True ((Get-Content "$dir/required33" -Tail 1) -ceq $head) 'Required CI not checked on merged head'
        Assert-True (@(G @('-C',"$dir/clones/fixture/project",'worktree','list')).Count -eq 1) 'Resumed CI-gate left a verification worktree registered in the separate repository'
        if($ExecutionLedger){
            $file=Join-Path $dir 'appdata/IssuePilot/issue-execution-v1/fixture!project!33.json'
            $ledger=Get-Content -LiteralPath $file -Raw|ConvertFrom-Json
            Assert-True (!$ledger.claim -and $ledger.cursor -eq 11 -and $ledger.tasks.Count -eq 3) 'Execution ledger missed tasks or failed to release dispatcher claim'
            Assert-True ((@($ledger.tasks.phase) -join ',') -ceq 'implementation,review,merge') 'Wrong durable task ordering'
            Assert-True (@($ledger.tasks|Where-Object status -ne 'completed').Count -eq 0) 'Attempt completion not persisted'
            Assert-True ((@(Get-Content "$dir/execution-contexts") -join ',') -ceq 'implementation,review,review') 'Agent did not receive only the selected issue-scoped context'
            Assert-True (@(Get-Content "$dir/review-task-ids"|Sort-Object -Unique).Count -eq 1) 'Malformed review was retried with a new task identity'
            Assert-True (@($ledger.events|Where-Object kind -ceq 'technical-deferred').Count -eq 1) 'Technical interruption not durably recorded'
            $batches=@($ledger.events|Where-Object {$_.PSObject.Properties['handover']})
            $receipts=@($batches|ForEach-Object {$_.handover.attempts})
            Assert-True ($receipts.Count -eq 3 -and @($receipts.id|Sort-Object -Unique).Count -eq 3) 'Every model invocation did not produce exactly one generic receipt'
            Assert-True (@($receipts|Where-Object {$_.repository -cne 'fixture/project' -or $_.issue -ne 33 -or $_.state -ceq 'started'}).Count -eq 0) 'Generic receipt leaked scope or remained nonterminal'
            Assert-True (@($receipts|Where-Object role -ceq 'review'|ForEach-Object task|Sort-Object -Unique).Count -eq 1) 'Resumed review receipt changed internal task ID'
            $expectedMode=if($Routed){'cloud'}else{'legacy'}
            Assert-True (@($receipts|Where-Object {!$_.route -or $_.route.mode -cne $expectedMode -or $_.route.binding -cnotmatch '^[a-f0-9]{64}$'}).Count -eq 0) 'Generic receipt missing exact dispatcher routing binding'
            if($Routed){
                Assert-True (@($receipts|Where-Object {$_.route.profile -cne 'fixture-cloud' -or $_.route.model -cne 'fixture-codex'}).Count -eq 0) 'Routed receipt did not attest selected policy profile'
            }
            $implBatch=@($batches|Where-Object {$_.phase -eq 'implementation' -and $_.kind -eq 'completed'})[0].handover
            Assert-True ($implBatch.next.role -ceq 'independent-review' -and $implBatch.next.intentId -match '^[a-f0-9]{64}$' -and $implBatch.attempts[0].id -cin $implBatch.next.evidenceRefs) 'Follow-up intent was not atomically attached to the implementation handover'
            $localCheckpoint=$implBatch.attempts[0].localCheckpoint
            Assert-True ($localCheckpoint -and $localCheckpoint.source -ceq 'guarded-clean-worktree' -and $localCheckpoint.head -match '^[a-f0-9]{40}$' -and $localCheckpoint.base -match '^[a-f0-9]{40}$' -and $localCheckpoint.goalHash -ceq $implBatch.next.goalHash) 'No-PR dispatcher invocation did not retain exact guarded local source evidence'
            $reviewTask=@($ledger.tasks|Where-Object phase -ceq 'review')[0]
            Assert-True ($reviewTask.id -ceq $implBatch.next.taskId -and $reviewTask.head -ceq $implBatch.next.head) 'Review did not use executable successor registered atomically with implementation'
            $reviewBatch=@($batches|Where-Object {$_.phase -eq 'review' -and $_.kind -eq 'completed'})[0].handover
            $mergeTask=@($ledger.tasks|Where-Object phase -ceq 'merge')[0]
            Assert-True ($mergeTask.id -ceq $reviewBatch.next.taskId -and $mergeTask.head -ceq $reviewBatch.next.head) 'Deterministic merge did not use validated successor'
            Assert-True (@($batches|Where-Object {$_.phase -eq 'merge'}|ForEach-Object {$_.handover.attempts}).Count -eq 0) 'Deterministic merge gate manufactured a model invocation'

        }
        'PASS: independent review starts while CI pending; stored approval survives, status-only gate merges same head without re-review'
    } finally {Pop-Location}
} catch {
    # This fixture contains only disposable synthetic repositories and mocked
    # service credentials. Surface the native Git failure before cleanup.
    foreach ($log in @(Get-ChildItem -LiteralPath "$dir/state/runs" -Filter run.log -File -Recurse -ErrorAction SilentlyContinue)) {
        $diagnostics=@(Select-String -LiteralPath $log.FullName -Pattern 'worktree remove|fatal:|error:|Local cleanup:' -Context 0,2)
        if ($diagnostics.Count) {
            Write-Host ('Fixture Git diagnostics: '+$log.FullName)
            $diagnostics | ForEach-Object {Write-Host $_.ToString()}
        }
    }
    throw
} finally {
    $full=[IO.Path]::GetFullPath($dir)
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if($full.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($full) -match '^issuepilot-parallel-test-[a-f0-9]{32}$'){Remove-Item -LiteralPath $full -Recurse -Force}
}

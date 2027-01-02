param([switch]$ExecutionLedger,[switch]$DirectRecovery)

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
$cfg|ConvertTo-Json -Depth 9|Set-Content "$dir/config.json"
function G([string[]]$Arguments){$o=& $env:REAL_GIT @Arguments;if($LASTEXITCODE){throw 'Fixture Git command failed'};return $o}
function Assert-True($Condition,$Message){if(!$Condition){throw $Message}}
try {
    G @('init','-q','-b','main',"$dir/source")
    G @('-C',"$dir/source",'commit','-qm','initial','--allow-empty')
    G @('clone','-q','--bare',"$dir/source","$dir/remote")
    'implement'|Set-Content "$dir/33"
    'pending'|Set-Content "$dir/checks33"
    Push-Location $dir
    try {
        & "$fixture/implement.ps1" -ConfigPath "$dir/config.json" -Repo fixture/project -Mode Implement -IssueNumber 33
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

. (Join-Path $PSScriptRoot '../technical-hold.ps1')
# Real isolated Git remotes/worktrees, deterministic mock of GitHub and model.
$ErrorActionPreference='Stop'
$env:GIT_AUTHOR_NAME=$env:GIT_COMMITTER_NAME='Test'
$env:GIT_AUTHOR_EMAIL=$env:GIT_COMMITTER_EMAIL='test@example.invalid'
$dir=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-conflict-test-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory $dir
$ConfigPath=Join-Path $dir 'config.json'
$testCfg=Get-Content "$PSScriptRoot/../implement.example.json" -Raw | ConvertFrom-Json
$testCfg.provider='Codex';$testCfg.owners=@('fixture');$testCfg.cloneRoot="$dir/clones";$testCfg.stateDirectory="$dir/state"
# The quota fixture resolves the configured executable; hosted CI has no Codex CLI.
$testCfg.codex.executable=(Resolve-Path -LiteralPath (Join-Path $PSScriptRoot 'fixtures/agent-mock.ps1')).ProviderPath
$testCfg|ConvertTo-Json -Depth 9|Set-Content $ConfigPath
. "$PSScriptRoot/../common.ps1"
. "$PSScriptRoot/fixtures/quota-source.ps1"
. "$PSScriptRoot/../workspace.ps1"
. "$PSScriptRoot/../cloud-fallback.ps1"
. "$PSScriptRoot/../merge-conflict.ps1"
. "$PSScriptRoot/../hybrid-review.ps1"
$locks=Join-Path $dir 'locks'
$null=New-Item -ItemType Directory $locks
$usagePauseFile=Join-Path $locks 'codex-usage-pause.json'
$script:LogFile=Join-Path $dir 'test.log'
$repo='fixture/project';$n=1;$key=Get-Key $repo $n
$managedPath=Join-Path $dir 'managed'
$codingStandards='Test standards';$AllowErrorTriage=$true
function Assert-True($condition,[string]$message) { if (!$condition) { throw $message } }
# Fail immediately rather than entering a production-style quota wait if the mock is misconfigured.
Assert-True ((Get-QuotaContext $cfg).executable -ceq $testCfg.codex.executable) 'Quota context did not resolve the mock executable'
Assert-True (!(Get-BlockingUsagePause)) 'Healthy fixture quota unavailable before conflict scenarios'
function Test-Cancellation {}

function Test-RecordedProcess($Path) { return $false }
function Test-PendingErrorRepair($Key) { return $false }
function Get-QuotaVerificationCommand([string]$Scenario) {
    switch -Wildcard ($Scenario) {
        'cloud-quota-pwsh-command-*' { return 'pwsh -NoProfile -Command "./tests/merge-conflict.ps1"' }
        'cloud-quota-pwsh-quoted-*' { return '& "tests/my test script.ps1"' }
        'cloud-quota-pwsh-*' { return 'pwsh -NoProfile -NonInteractive -File tests/merge-conflict.ps1' }
        'cloud-quota-custom-*' { return './custom-check' }
        default { return 'dotnet test' }
    }
}
function Write-VerificationFixture([string]$Report,[string]$Command,$ExitCode) {
    @{type='item.completed';item=@{type='command_execution';command=$Command;exit_code=$ExitCode}} |
        ConvertTo-Json -Depth 5 -Compress | Add-Content -LiteralPath "$Report.jsonl"
}
function Invoke-RestMethod($Uri,$TimeoutSec) {
    if ($script:scenario -eq 'clean' -or $script:scenario -like 'cloud-*') { throw 'Ollama must not be probed in clean or cloud integration' }
    $expectedModel=if ($cfg.PSObject.Properties['ollamaModel']) { $cfg.ollamaModel } else { 'gpt-oss:20b' }
    return @{models=@(@{name=$expectedModel})}
}
function Assert-LocalSandboxReady { $expected = if ($script:scenario -like 'cloud-*') { 'Codex' } else { 'Ollama' }; Assert-True ($selectedProvider -eq $expected) 'Sandbox used wrong provider' }
function Get-OpenPR($Name,$Number) { return $script:prFixture }
function Get-TrackedPR($Name,$Number) { return $script:prFixture }
function Get-ConflictPR($Url) {
    $result=$script:prFixture.PSObject.Copy()
    if ($script:scenario -in 'base-race','head-race' -and (Test-Path "$runDir/merge-conflict-tree/.git")) {
        $ref=if ($script:scenario -eq 'base-race') { 'refs/heads/main' } else { 'refs/heads/readypilot/issue-1' }
        $null=Invoke-Checked git @('-C',$script:remote,'update-ref',$ref,"$($result.headRefOid)^")
    }
    if ($script:scenario -eq 'retarget' -and (Test-Path "$runDir/merge-conflict-tree/.git")) {
        $result.baseRefName='other'
    }
    $result.headRefOid=Invoke-Checked git @('-C',$script:remote,'rev-parse','readypilot/issue-1')
    if ($result.headRefOid -ne $script:prFixture.headRefOid) {
        $result.mergeable='MERGEABLE'
        $result.baseRefOid=Invoke-Checked git @('-C',$script:remote,'rev-parse','refs/heads/main')
    }
    return $result
}
function Get-Issue($Number) { [pscustomobject]@{number=$Number;state='OPEN';labels=@([pscustomobject]@{name=$script:status})} }
function Set-IssueStatus($Label,$Color) { $script:status=$Label }
function Request-Human($Reason) { $script:status=$labels.human; $script:humanReason=$Reason }
function Request-TechnicalHold($Code,$Reason) { $script:status='technical-hold'; $script:humanReason=$Reason }
$workerAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../worker.ps1'),[ref]$null,[ref]$null)
. ([scriptblock]::Create($workerAst.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Request-OwnerDecisionOrTechnicalHold'},$true).Extent.Text))
function Test-Blocked($Item,$Name) { return $false }
function Sync-Repository { $null=Invoke-Checked git @('-C',$script:clone,'fetch','origin'); return $script:clone }
function Get-GitHubRepository($Url) { if ([IO.Path]::GetFullPath($Url) -eq $script:remote) { return 'fixture/project' } }
function Invoke-Checked([string]$File,[string[]]$Arguments) {
    if ($File -eq 'gh') {
        if ($Arguments[1] -cmatch '^repos/fixture/project/git/ref/heads/(.+)$') {
            $ref="refs/heads/$($Matches[1])"
            $sha=Invoke-Checked git @('-C',$script:remote,'rev-parse','--verify',$ref)
            if ($script:scenario -eq 'wrong-ref') { $ref='refs/heads/other' }
            if ($script:scenario -eq 'fetch-mismatch' -and $ref -eq 'refs/heads/main') {
                $sha=Invoke-Checked git @('-C',$script:remote,'rev-parse','main^')
            }
            return @{ref=$ref;object=@{type='commit';sha=$sha}} | ConvertTo-Json -Compress
        }
        if ($Arguments[1] -cmatch '^repos/fixture/project/compare/([a-f0-9]{40})\.\.\.([a-f0-9]{40})\?') {
            $baseTip=$Matches[1]
            $headTip=$Matches[2]
            $behind=[int](Invoke-Checked git @('-C',$script:remote,'rev-list','--count',"$headTip..$baseTip"))
            $status=if ($behind) { 'diverged' } else { 'ahead' }
            return @{base_commit=@{sha=$baseTip}; status=$status; behind_by=$behind} | ConvertTo-Json -Compress
        }
        if ($Arguments[0] -eq 'api') { return (@{state='open';labels=@(@{name=$script:status});number=$n}|ConvertTo-Json -Depth 4 -Compress) }
        throw 'Unexpected GitHub call'
    }
    if ($File -ceq 'git' -and $Arguments -ccontains 'push' -and $script:scenario -in 'push-delete','push-rewind','push-change') {
        $ref='refs/heads/readypilot/issue-1'
        $raceArgs=switch ($script:scenario) {
            'push-delete' { @('-d',$ref) }
            'push-rewind' { @($ref,"$ref^") }
            'push-change' { @($ref,'refs/heads/main') }
        }
        $null=Invoke-Checked git (@('-C',$script:remote,'update-ref') + $raceArgs)
    }
    $r=Invoke-NativeCaptured $File $Arguments
    if ($r.exitCode -ne 0) {
        Write-Host ((Get-Content -LiteralPath $script:LogFile -Tail 8) -join [Environment]::NewLine)
        throw "$File failed: $($Arguments -join ' ')"
    }
    return $r.output
}
function Invoke-Codex($Settings,$PromptText,$Sandbox,$OutputFile) {
    $script:agentCalls++
    # Match the actual worker, which creates the log even before launch.
    $null=New-Item -ItemType File -Path "$OutputFile.jsonl"
    $omitTurn=$script:scenario -in 'cloud-empty-log','cloud-whitespace-log' -or
        ($script:agentCalls -gt 1 -and $script:scenario -in 'cloud-quota-empty-final','cloud-quota-whitespace-final')
    if ($omitTurn) {
        if ($script:scenario -like '*whitespace*') { '   ' | Set-Content -LiteralPath "$OutputFile.jsonl" }
    } else { '{"type":"turn.started"}' | Add-Content -LiteralPath "$OutputFile.jsonl" }
    $expectedProvider=if ($script:scenario -like 'cloud-*') { 'Codex' } else { 'Ollama' }
    Assert-True ($selectedProvider -eq $expectedProvider) 'Wrong conflict provider'
    if ($expectedProvider -eq 'Ollama') {
        $expectedModel=if ($cfg.PSObject.Properties['ollamaModel']) { $cfg.ollamaModel } else { 'gpt-oss:20b' }
        Assert-True ($localModel -ceq $expectedModel) 'Wrong local conflict model'
    } else {
        Assert-True ($Settings.model -ceq $cfg.codex.implementation.model -and $Settings.reasoningEffort -ceq $cfg.codex.implementation.reasoningEffort) 'Wrong cloud conflict settings'
        if ($script:scenario -eq 'cloud-cancelled') { throw [OperationCanceledException]::new('Synthetic cancellation') }
        if ($script:scenario -like 'cloud-quota*' -and $script:agentCalls -eq 1) {
            'retained partial resolution' | Set-Content "$worktree/conflict.txt"
            if ($script:scenario -eq 'cloud-quota') {
                # Use the real pause record and wait path in the isolated
                # test locks directory, not mutable state across mocks.
                Set-UsagePause ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()+4)
            } elseif ($script:scenario -notin 'cloud-quota-empty-final','cloud-quota-whitespace-final','cloud-quota-incomplete-turn-final') {
                $failedCommand=Get-QuotaVerificationCommand $script:scenario
                switch -Wildcard ($script:scenario) {
                    'cloud-quota-truncated-*' { '{"type":"item.completed","item":{"type":"command_execution","command":"dotnet test","exit_code":' | Set-Content -LiteralPath "$OutputFile.jsonl" -NoNewline }
                    'cloud-quota-capture-*' { 'incomplete output' | Set-Content -LiteralPath "$OutputFile.jsonl.incomplete" }
                    'cloud-quota-missing-*' { Remove-Item -LiteralPath "$OutputFile.jsonl" }
                    'cloud-quota-unfinished-*' {
                        @{type='item.started';item=@{id='verification-1';type='command_execution';command=$failedCommand}} |
                            ConvertTo-Json -Depth 5 -Compress | Set-Content -LiteralPath "$OutputFile.jsonl"
                    }
                    default { Write-VerificationFixture $OutputFile $failedCommand 1 }
                }
            }
            throw (New-UsagePauseError)
        }
        if ($script:scenario -like 'cloud-quota*') {
            Assert-True ((Get-Content "$worktree/conflict.txt") -eq 'retained partial resolution') 'Retry lost prior conflict work'
            Assert-True (Test-Path (Join-Path $locks "$key.merge-conflict.json")) 'Quota wait lost attempt record'
            Assert-True ((Invoke-Checked git @('-C',$script:remote,'rev-parse','refs/heads/readypilot/issue-1')) -eq $prFixture.headRefOid) 'Published during quota wait'
            if ($script:scenario -eq 'cloud-quota') {
                Assert-True ((Get-Content (Join-Path $runDir 'stage')) -eq 'waiting for Codex quota') 'Did not wait on actual pause record'
                Assert-True (!(Get-BlockingUsagePause)) 'Retried before quota reset'
            }
            if ($script:scenario -like 'cloud-quota*-reverified') {
                $verifiedCommand=Get-QuotaVerificationCommand $script:scenario
                Write-VerificationFixture $OutputFile $verifiedCommand 0
            }
            if ($script:scenario -like 'cloud-quota*-unverified') {
                if ($script:scenario -eq 'cloud-quota-malformed-unverified') {
                    Write-VerificationFixture $OutputFile 'dotnet test' $false
                    Write-VerificationFixture $OutputFile 'dotnet test' '0'
                    Write-VerificationFixture $OutputFile 'dotnet test' 0.0
                    Write-VerificationFixture $OutputFile 'dotnet test' $null
                }
                if ($script:scenario -eq 'cloud-quota-bool-unverified') {
                    Write-VerificationFixture $OutputFile 'dotnet test' $false
                }
                if ($script:scenario -eq 'cloud-quota-array-unverified') {
                    Write-VerificationFixture $OutputFile 'dotnet test' @(0)
                }
                Write-VerificationFixture $OutputFile 'dotnet build' 0
                Write-VerificationFixture $OutputFile 'dotnet test OtherProject.csproj' 0
                Write-VerificationFixture $OutputFile 'pwsh -NoProfile -NonInteractive -File tests/other.ps1' 0
            }
        }
        if ($script:scenario -eq 'cloud-failed-verification') {
            Write-VerificationFixture $OutputFile 'dotnet test' 1
        }
        if ($script:scenario -eq 'cloud-null-verification') {
            Write-VerificationFixture $OutputFile 'dotnet test' $null
        }
        if ($script:scenario -eq 'cloud-bool-verification') {
            Write-VerificationFixture $OutputFile 'dotnet test' $false
        }
        if ($script:scenario -eq 'cloud-array-verification') {
            Write-VerificationFixture $OutputFile 'dotnet test' @(0)
        }
    }
    Assert-True ($Sandbox -eq 'workspace-write') 'Incorrect sandbox'
    Assert-True ($PromptText -match 'conflict.txt') 'Missing conflict context'
    if ($script:scenario -eq 'human') { @('REVIEW','OWNER_DECISION: Which public API should be retained?')|Set-Content $OutputFile; return }
    if ($script:scenario -eq 'review-blank') { 'REVIEW'|Set-Content $OutputFile; return }
    if ($script:scenario -eq 'review-technical') { @('REVIEW','Verification evidence is unavailable.')|Set-Content $OutputFile; return }
    "base and topic"|Set-Content "$worktree/conflict.txt"
    if ($script:scenario -eq 'out-of-scope') { 'bad'|Set-Content "$worktree/unrelated.txt" }
    if (!$omitTurn -and $script:scenario -notin 'cloud-incomplete-turn','cloud-quota-incomplete-turn-final') {
        '{"type":"turn.completed"}' | Add-Content -LiteralPath "$OutputFile.jsonl"
    }
    'COMPLETE'|Set-Content $OutputFile
}
function New-Scenario([string]$Scenario) {
    $script:scenario=$Scenario;$script:agentCalls=0;$script:status=$labels.review;$script:humanReason=''
    $path=Join-Path $dir $Scenario
    $null=New-Item -ItemType Directory $path
    $script:runDir=Join-Path $path 'run';$null=New-Item -ItemType Directory $runDir
    $source=Join-Path $path 'source';$remote=Join-Path $path 'remote';$script:remote=$remote;$script:clone=Join-Path $path 'clone'
    $null=Invoke-Checked git @('init','-q','-b','main',$source)
    if($Scenario -eq 'retain-overlap'){
        @('initial')+@(1..10|ForEach-Object {"line $_"})+@('end')|Set-Content "$source/conflict.txt"
    }else{'initial'|Set-Content "$source/conflict.txt"}
    'unchanged'|Set-Content "$source/unrelated.txt"
    $null=Invoke-Checked git @('-C',$source,'add','.')
    $null=Invoke-Checked git @('-C',$source,'commit','-qm','initial')
    $null=Invoke-Checked git @('-C',$source,'switch','-qc','readypilot/issue-1')
    if($Scenario -eq 'retain-overlap'){
        (Get-Content "$source/conflict.txt") -replace '^initial$','topic' |Set-Content "$source/conflict.txt"
    }else{'topic'|Set-Content "$source/conflict.txt"}
    $null=Invoke-Checked git @('-C',$source,'commit','-qam','topic')
    $head=Invoke-Checked git @('-C',$source,'rev-parse','HEAD')
    $null=Invoke-Checked git @('-C',$source,'switch','-q','main')
    if ($Scenario -in 'clean','cloud-clean','base-race','head-race','retarget','invalid-pr','invalid-base','divergent','push-delete','push-rewind','push-change','retain-clean','retain-no-marker','retain-wrong-base','retain-review-label','retain-malformed-origin') { 'base'|Set-Content "$source/base.txt" }
    elseif($Scenario -eq 'retain-overlap'){(Get-Content "$source/conflict.txt") -replace '^end$','base'|Set-Content "$source/conflict.txt"}
    else { 'base'|Set-Content "$source/conflict.txt" }
    $null=Invoke-Checked git @('-C',$source,'add','.')
    $null=Invoke-Checked git @('-C',$source,'commit','-qm','base')
    $baseSha=Invoke-Checked git @('-C',$source,'rev-parse','HEAD')
    $null=Invoke-Checked git @('clone','-q','--bare',$source,$remote)
    $null=Invoke-Checked git @('clone','-q',$remote,$clone)
    $script:prFixture=[pscustomobject]@{number=1;url='https://github.com/fixture/project/pull/1';state='OPEN';headRefOid=$head;baseRefOid=$baseSha;headRefName='readypilot/issue-1';baseRefName='main';isCrossRepository=$false;mergeable='CONFLICTING';mergeStateStatus='DIRTY'}
    $script:issue=[pscustomobject]@{title='test';body='test';state='open';number=1;labels=@([pscustomobject]@{name=$labels.review})}
    Remove-Item (Join-Path $locks "$key.merge-conflict.json") -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $locks "$key.integration-hold") -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $locks "$key.approved"),(Join-Path $locks "$key.ci-review.json") -ErrorAction SilentlyContinue
    return $remote
}
try {
    # Literal JSON fixtures prove that values cannot be converted into a
    # valid integer or command record by PowerShell pipeline enumeration.
    $typeLog=Join-Path $dir 'type-matrix.jsonl'
    $priorLog=Join-Path $dir 'type-prior.jsonl'
    '{"type":"item.completed","item":{"type":"command_execution","command":"dotnet test","exit_code":1}}' | Set-Content -LiteralPath $priorLog
    foreach ($value in '[0]','[false]','[[0]]','[]','false','"0"','0.0','null','{"value":0}') {
        @('{"type":"turn.started"}',('{"type":"item.completed","item":{"type":"command_execution","command":"dotnet test","exit_code":'+$value+'}}'),'{"type":"turn.completed"}') |
            Set-Content -LiteralPath $typeLog
        Assert-True (Test-UnresolvedConflictVerificationFailure @($typeLog)) "Uninterrupted invalid exit type passed: $value"
        Assert-True (Test-UnresolvedConflictVerificationFailure @($priorLog,$typeLog)) "Resumed invalid exit type passed: $value"
    }
    @('{"type":"turn.started"}','{"type":"item.completed","item":{"type":"command_execution","command":"dotnet test","exit_code":0}}','{"type":"turn.completed"}') | Set-Content -LiteralPath $typeLog
    Assert-True (!(Test-UnresolvedConflictVerificationFailure @($priorLog,$typeLog))) 'Valid integer zero incorrectly blocked'
    @('{"type":"turn.started"}','{"type":"item.completed","item":{"type":"command_execution","command":["dotnet test"],"exit_code":0}}','{"type":"turn.completed"}') | Set-Content -LiteralPath $typeLog
    Assert-True (Test-UnresolvedConflictVerificationFailure @($priorLog,$typeLog)) 'Array command incorrectly accepted'
    @('{"type":"turn.started"}','[{"type":"item.completed","item":{"type":"command_execution","command":"dotnet test","exit_code":0}}]','{"type":"turn.completed"}') | Set-Content -LiteralPath $typeLog
    Assert-True (Test-UnresolvedConflictVerificationFailure @($priorLog,$typeLog)) 'Array event incorrectly accepted'
    # Ordinary fallback must not interpret missing exit evidence as a
    # substantive code error, unlike the strict conflict publication gate.
    $ordinaryReport=Join-Path $dir 'ordinary-report.txt'
    'COMPLETE' | Set-Content -LiteralPath $ordinaryReport
    @('{"type":"turn.started"}','{"type":"item.completed","item":{"type":"command_execution","command":"dotnet test"}}','{"type":"turn.completed"}') |
        Set-Content -LiteralPath "$ordinaryReport.jsonl"
    Assert-True ((Get-ImplementationFallbackReason $ordinaryReport '') -ceq 'unknown-incomplete') 'Missing ordinary exit code caused paid fallback eligibility'
    Assert-True (Test-UnresolvedConflictVerificationFailure @("$ordinaryReport.jsonl")) 'Missing conflict exit code incorrectly accepted'
    # COMPLETE is never sufficient without a successful final turn.
    '{"type":"turn.started"}' | Set-Content -LiteralPath $priorLog
    foreach ($case in @(
        @{name='empty';lines=@('')},
        @{name='whitespace';lines=@('   ')},
        @{name='start only';lines=@('{"type":"turn.started"}')},
        @{name='completion without start';lines=@('{"type":"turn.completed"}')},
        @{name='completed then new turn';lines=@('{"type":"turn.started"}','{"type":"turn.completed"}','{"type":"turn.started"}')},
        @{name='failed final';lines=@('{"type":"turn.started"}','{"type":"turn.failed"}')},
        @{name='error after completion';lines=@('{"type":"turn.started"}','{"type":"turn.completed"}','{"type":"error"}')}
    )) {
        $case.lines | Set-Content -LiteralPath $typeLog
        Assert-True (Test-UnresolvedConflictVerificationFailure @($typeLog)) "Uninterrupted invalid final turn: $($case.name)"
        Assert-True (Test-UnresolvedConflictVerificationFailure @($priorLog,$typeLog)) "Resumed invalid final turn: $($case.name)"
    }
    @('{"type":"turn.started"}','{"type":"turn.completed"}') | Set-Content -LiteralPath $typeLog
    Assert-True (!(Test-UnresolvedConflictVerificationFailure @($priorLog,$typeLog))) 'Valid completed no-test turn rejected'
    $selectedProvider='Ollama'
    $remote=New-Scenario 'conflict'
    Assert-True ((Get-JobKind $issue $repo) -eq 'merge-conflict') 'Queue did not detect conflict'
    Assert-True ((Get-PhaseRank 'triage') -lt (Get-PhaseRank 'repair')) 'Triage phase preference'
    Assert-True ((Get-PhaseRank 'repair') -lt (Get-PhaseRank 'merge-conflict')) 'Repair phase preference'
    Assert-True ((Get-PhaseRank 'merge-conflict') -lt (Get-PhaseRank 'implement')) 'Conflict phase preference'
    Assert-True (!(Test-JobCapacity 'merge-conflict' @('implement','review','triage','repair','cloud-review') 'Codex' 5 3)) 'Sixth worker allowed'
    Assert-True (!(Test-JobMode 'merge-conflict' 'Review')) 'Review-only writes code'
    $prFixture.mergeable='UNKNOWN';Assert-True ((Get-JobKind $issue $repo) -eq 'merge-conflict') 'UNKNOWN behind branch bypassed priority'
    $prFixture.mergeable='CONFLICTING';$prFixture.isCrossRepository=$true;Assert-True (!(Test-ManagedIntegrationCandidate $prFixture 1 $repo)) 'Cross-repository conflict'
    $prFixture.isCrossRepository=$false;$issue.labels[0].name=$labels.human;Assert-True (!(Get-JobKind $issue $repo)) 'Human hold'
    $issue.labels[0].name=$labels.review
    $baseTip=$prFixture.baseRefOid
    $prFixture.baseRefOid=Invoke-Checked git @('-C',$remote,'merge-base',$prFixture.headRefOid,$baseTip)
    Invoke-MergeConflictRepair
    Assert-True ($script:agentCalls -eq 1 -and $script:status -eq $labels.review) "Expected one local repair, got $script:agentCalls / $script:status / $script:humanReason"
    Assert-True ((Invoke-Checked git @('-C',$remote,'show','readypilot/issue-1:conflict.txt')) -eq 'base and topic') 'Resolved content not pushed'
    Assert-True ((Invoke-Checked git @('-C',$remote,'show','-s','--format=%P','readypilot/issue-1')) -eq "$($prFixture.headRefOid) $baseTip") 'Bad parents'
    $selectedProvider='Codex'
    $remote=New-Scenario 'cloud-conflict'
    Invoke-MergeConflictRepair
    Assert-True ($script:agentCalls -eq 1 -and $script:status -eq $labels.review) "Cloud repair did not publish: $script:humanReason"
    Assert-True ((Invoke-Checked git @('-C',$remote,'show','readypilot/issue-1:conflict.txt')) -eq 'base and topic') 'Cloud conflict content not pushed'
    $remote=New-Scenario 'cloud-quota'
    Invoke-MergeConflictRepair
    Assert-True ($script:agentCalls -eq 2 -and $script:status -eq $labels.review) "Quota resume did not publish: $script:humanReason"
    Assert-True ((Invoke-Checked git @('-C',$remote,'show','readypilot/issue-1:conflict.txt')) -eq 'base and topic') 'Quota-resumed content not pushed'
    Assert-True (!(Test-Path (Join-Path $locks "$key.merge-conflict.json"))) 'Successful publication did not clear attempt'
    foreach ($scenario in 'cloud-quota-unverified','cloud-quota-pwsh-unverified','cloud-quota-pwsh-command-unverified','cloud-quota-pwsh-quoted-unverified','cloud-quota-custom-unverified','cloud-quota-truncated-unverified','cloud-quota-capture-unverified','cloud-quota-missing-unverified','cloud-quota-unfinished-unverified','cloud-quota-malformed-unverified','cloud-quota-bool-unverified','cloud-quota-array-unverified','cloud-quota-empty-final','cloud-quota-whitespace-final','cloud-quota-incomplete-turn-final') {
        $remote=New-Scenario $scenario
        Invoke-MergeConflictRepair
        Assert-True ($script:agentCalls -eq 2 -and $script:status -eq 'technical-hold') "$scenario previous failed test was lost across quota retries"
        Assert-True ((Invoke-Checked git @('-C',$remote,'rev-parse','refs/heads/readypilot/issue-1')) -eq $prFixture.headRefOid) "$scenario unverified quota retry published"
        Assert-True (Test-Path (Join-Path $locks "$key.merge-conflict.json")) "$scenario failed quota verification lost retained attempt"
        Assert-True (Test-Path (Join-Path $runDir 'merge-conflict-tree/.git')) "$scenario lost retained worktree"
    }
    foreach ($scenario in 'cloud-quota-reverified','cloud-quota-pwsh-reverified','cloud-quota-pwsh-command-reverified','cloud-quota-pwsh-quoted-reverified','cloud-quota-custom-reverified','cloud-quota-unfinished-reverified') {
        $remote=New-Scenario $scenario
        Invoke-MergeConflictRepair
        Assert-True ($script:agentCalls -eq 2 -and $script:status -eq $labels.review) "$scenario successful re-verification did not publish: $script:humanReason"
        Assert-True ((Invoke-Checked git @('-C',$remote,'show','readypilot/issue-1:conflict.txt')) -eq 'base and topic') "$scenario reverified content not pushed"
    }
    $remote=New-Scenario 'cloud-clean'
    Invoke-MergeConflictRepair
    Assert-True ($script:agentCalls -eq 0 -and $script:status -eq $labels.review) 'Cloud clean merge invoked model or failed'
    foreach ($scenario in 'cloud-failed-verification','cloud-null-verification','cloud-bool-verification','cloud-array-verification','cloud-empty-log','cloud-whitespace-log','cloud-incomplete-turn','cloud-cancelled') {
        $remote=New-Scenario $scenario
        Invoke-MergeConflictRepair
        Assert-True ($script:agentCalls -eq 1 -and $script:status -eq 'technical-hold') "$scenario did not stop safely"
        Assert-True ((Invoke-Checked git @('-C',$remote,'rev-parse','refs/heads/readypilot/issue-1')) -eq $prFixture.headRefOid) "$scenario incorrectly published"
        Assert-True (Test-Path "$runDir/merge-conflict-tree/.git") "$scenario lost retained work"
    }
    $selectedProvider='Ollama'
    $remote=New-Scenario 'clean'
    $selectedProvider='Ollama'
    $prFixture.mergeable='MERGEABLE'
    $prFixture.baseRefOid=Invoke-Checked git @('-C',$remote,'merge-base',$prFixture.headRefOid,$prFixture.baseRefOid)
    $approval=Join-Path $locks "$key.approved"
    "1:$($prFixture.headRefOid)" | Set-Content $approval
    $script:status=$labels.approved
    $prFixture.mergeStateStatus='CLEAN'
    Assert-True ((Get-JobKind $issue $repo) -eq 'merge-conflict') 'Queue trusted CLEAN instead of branch ancestry'
    $prFixture.mergeStateStatus='BEHIND'
    Assert-True ((Get-JobKind $issue $repo) -eq 'merge-conflict') 'Queue did not detect clean behind branch'
    Invoke-MergeConflictRepair
    Assert-True ($script:agentCalls -eq 0 -and $script:status -eq $labels.review) "Clean merge unexpectedly invoked model: $script:humanReason"
    Assert-True ((Invoke-Checked git @('-C',$remote,'show','readypilot/issue-1:base.txt')) -eq 'base') 'Clean base change not merged'
    Assert-True (!(Test-Path $approval)) 'Previous-head approval survived integration'
    $prFixture.headRefOid=Invoke-Checked git @('-C',$remote,'rev-parse','refs/heads/readypilot/issue-1')
    $prFixture.baseRefOid=Invoke-Checked git @('-C',$remote,'rev-parse','refs/heads/main')
    Assert-True ((Get-JobKind $issue $repo) -eq 'review') 'Stale BEHIND prevented fresh review'
    Invoke-MergeConflictRepair
    Assert-True ($script:agentCalls -eq 0 -and $script:status -eq $labels.review) 'Up-to-date branch was not a no-op'
    Assert-True ((Invoke-Checked git @('-C',$remote,'rev-parse','refs/heads/readypilot/issue-1')) -eq $prFixture.headRefOid) 'No-op moved the head'
    foreach($case in 'retain-clean','retain-no-marker','retain-wrong-base','retain-review-label','retain-overlap','retain-conflict','retain-malformed-origin'){
        $remote=New-Scenario $case
        $oldHead=$prFixture.headRefOid
        $newBase=$prFixture.baseRefOid
        $oldBase=Invoke-Checked git @('-C',$remote,'merge-base',$oldHead,$newBase)
        $reviewedAt='2026-12-30T08:00:00.0000000Z'
        $approvalRecord=@{pr=1;url=$prFixture.url;sha=$oldHead;base=$(if($case -eq 'retain-wrong-base'){$newBase}else{$oldBase});verdict='APPROVED';reviewedAt=$reviewedAt}
        if($case -eq 'retain-malformed-origin'){$approvalRecord.retainedFrom=@{sha='invalid';base=$oldBase}}
        Write-HybridRecord 'ci-review' $approvalRecord
        if($case -ne 'retain-no-marker'){"1:$oldHead"|Set-Content -LiteralPath $approval}
        if($case -ne 'retain-review-label'){$script:status=$labels.approved}
        $oldRecord=Read-CiReviewApproval $key
        Invoke-MergeConflictRepair
        $newHead=Invoke-Checked git @('-C',$remote,'rev-parse','refs/heads/readypilot/issue-1')
        Assert-True ($newHead -cne $oldHead) "$case did not publish integration: $script:humanReason"
        $record=Read-CiReviewApproval $key
        $next=Get-Content -LiteralPath (Join-Path $runDir 'pipeline-next')
        if($case -eq 'retain-clean'){
            Assert-True ($script:status -ceq $labels.approved -and $script:agentCalls -eq 0 -and $next -ceq 'ci-gate') 'Unchanged approved feature did not retain review and queue fresh CI'
            Assert-True ($record.sha -ceq $newHead -and $record.base -ceq $newBase -and $record.reviewedAt -ceq $oldRecord.reviewedAt -and
                $record.retainedFrom.sha -ceq $oldHead -and $record.retainedFrom.base -ceq $oldBase -and
                (Get-Content -LiteralPath $approval -Raw).Trim() -ceq "1:$newHead") 'Derived receipt lost original review timestamp or identity'
            $prFixture.headRefOid=$newHead;$prFixture.baseRefOid=$newBase
            $AllowAutoMerge=$true
            $approvedItem=Get-Issue $n
            Assert-True ((Get-JobKind $approvedItem $repo) -ceq 'ci-gate') 'Retained approval did not reach exact fresh CI gate'
            $AllowAutoMerge=$false
            # A second non-conflicting base update retains the original
            # independent pair and timestamp, not the first derived pair.
            $source=Join-Path (Join-Path $dir $case) 'source'
            'second base'|Set-Content (Join-Path $source 'second-base.txt')
            $null=Invoke-Checked git @('-C',$source,'add','--','second-base.txt')
            $null=Invoke-Checked git @('-C',$source,'commit','-qm','second base')
            $null=Invoke-Checked git @('-C',$source,'push',$remote,'main')
            $secondBase=Invoke-Checked git @('-C',$remote,'rev-parse','refs/heads/main')
            $script:runDir=Join-Path (Join-Path $dir $case) 'second-run'
            $null=New-Item -ItemType Directory $runDir
            Invoke-MergeConflictRepair
            $secondHead=Invoke-Checked git @('-C',$remote,'rev-parse','refs/heads/readypilot/issue-1')
            $secondRecord=Read-CiReviewApproval $key
            Assert-True ($secondHead -cne $newHead -and $secondRecord.sha -ceq $secondHead -and $secondRecord.base -ceq $secondBase -and
                $secondRecord.retainedFrom.sha -ceq $oldHead -and $secondRecord.retainedFrom.base -ceq $oldBase -and
                $secondRecord.reviewedAt -ceq $oldRecord.reviewedAt -and $script:agentCalls -eq 0 -and $script:status -ceq $labels.approved -and
                (Get-Content -LiteralPath $approval -Raw).Trim() -ceq "1:$secondHead" -and
                (Get-Content -LiteralPath (Join-Path $runDir 'pipeline-next')) -ceq 'ci-gate') 'Second refresh lost original independent provenance or exact CI gate'
        }else{
            Assert-True ($script:status -ceq $labels.review -and $next -ceq 'review' -and
                !(Test-Path -LiteralPath $approval) -and
                $(if($case -ceq 'retain-malformed-origin'){!$record}else{$record.sha -ceq $oldHead})) "$case incorrectly transferred prior approval"
            Assert-True ($script:agentCalls -eq $(if($case -eq 'retain-conflict'){1}else{0})) "$case unexpected conflict-agent use"
        }
    }
    $trustHolds=0
    foreach ($scenario in 'push-delete','push-rewind','push-change') {
        $remote=New-Scenario $scenario
        $ref='refs/heads/readypilot/issue-1'
        $expected=switch ($scenario) {
            'push-delete' { '' }
            'push-rewind' { Invoke-Checked git @('-C',$remote,'rev-parse',"$ref^") }
            'push-change' { $prFixture.baseRefOid }
        }
        Invoke-MergeConflictRepair
        $actual=Invoke-Checked git @('-C',$remote,'for-each-ref','--format=%(objectname)',$ref)
        Assert-True ([string]$actual -ceq [string]$expected) "$scenario resurrected or overwrote the remote head"
        Assert-True ($script:agentCalls -eq 0 -and $script:status -eq 'technical-hold') "$scenario did not stop safely"
        Assert-True (Test-Path "$runDir/merge-conflict-tree/.git") "$scenario lost unpublished integration"
        if (Test-Path (Join-Path $locks "$key.integration-hold")) {
            $trustHolds++
            Assert-True ($script:humanReason -clike 'Repository fixture/project; branch readypilot/issue-1. *') "$scenario trust hold omitted the verified branch"
        }

    }
    Assert-True ($trustHolds -gt 0) 'No guarded checkout rejection scenario exercised the trust notice'
    foreach ($scenario in 'base-race','head-race','retarget','invalid-pr','invalid-base','divergent','wrong-ref','fetch-mismatch','retained') {
        $remote=New-Scenario $scenario
        if ($scenario -eq 'invalid-pr') { $prFixture.url='https://github.com/other/project/pull/1' }
        if ($scenario -eq 'invalid-base') { $prFixture.baseRefOid=$prFixture.headRefOid }
        if ($scenario -eq 'divergent') {
            $null=Invoke-Checked git @('-C',$clone,'branch','readypilot/issue-1','origin/main')
        }
        if ($scenario -eq 'retained') {
            $null=Invoke-Checked git @('-C',$clone,'worktree','add','--detach',$managedPath,$prFixture.headRefOid)
            'pending' | Set-Content "$managedPath/pending.txt"
        }
        $expected=if ($scenario -eq 'head-race') { Invoke-Checked git @('-C',$remote,'rev-parse','main^') } else { $prFixture.headRefOid }
        Invoke-MergeConflictRepair
        Assert-True ($script:agentCalls -eq 0) "$scenario used a model"
        Assert-True ((Invoke-Checked git @('-C',$remote,'rev-parse','refs/heads/readypilot/issue-1')) -eq $expected) "$scenario incorrectly published"
        if ($scenario -in 'base-race','head-race','retarget') {
            Assert-True (Test-Path "$runDir/merge-conflict-tree/.git") "$scenario lost unpublished integration"

        }
        if ($scenario -eq 'retained') {
            Assert-True ((Get-Content "$managedPath/pending.txt") -eq 'pending') 'Detached work was lost'
            $managedPath=Join-Path $dir 'next-managed'
        }
    }
    $cfg.PSObject.Properties.Remove('ollamaModel')
    $remote=New-Scenario 'pending-implementation'
    $script:status=$labels.implement
    Invoke-MergeConflictRepair
    Assert-True ($script:agentCalls -eq 1 -and $script:status -eq $labels.implement) 'Default local repair lost pending implementation'
    Assert-True ((Invoke-Checked git @('-C',$remote,'show','readypilot/issue-1:conflict.txt')) -eq 'base and topic') 'Default local repair failed'
    foreach ($scenario in 'out-of-scope','human','review-blank','review-technical') {
        $remote=New-Scenario $scenario
        Invoke-MergeConflictRepair
        Assert-True ($script:status -eq $(if($scenario -eq 'human'){$labels.human}else{'technical-hold'}) -and $script:agentCalls -eq 1) "$scenario must escalate"
        Assert-True ((Invoke-Checked git @('-C',$remote,'rev-parse','readypilot/issue-1')) -eq $prFixture.headRefOid) "$scenario incorrectly published"
        Assert-True (Test-Path "$runDir/merge-conflict-tree/.git") 'Lost retained work'
        $record=Join-Path $locks "$key.merge-conflict.json"
        $attempt=Get-Content $record -Raw
        $script:status=$labels.review
        Invoke-MergeConflictRepair
        Assert-True ($script:status -eq 'technical-hold' -and $script:agentCalls -eq 1) 'Unchanged failure retried'
        Assert-True ((Get-Content $record -Raw) -ceq $attempt) 'Unresolved attempt was overwritten'
    }
    'PASS: confirmed conflict priority, real Git clean/conflicting merges, selected local/cloud provider, scope restrictions, retained work and bounded retry.'
} finally {
    # Test sandbox only. No user checkout or remote is touched.
    Write-Host "Test fixture: $dir"
}

# Real isolated Git remotes/worktrees, deterministic mock of GitHub and model.
$ErrorActionPreference='Stop'
$env:GIT_AUTHOR_NAME=$env:GIT_COMMITTER_NAME='Test'
$env:GIT_AUTHOR_EMAIL=$env:GIT_COMMITTER_EMAIL='test@example.invalid'
$dir=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-conflict-test-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory $dir
$ConfigPath=Join-Path $dir 'config.json'
$testCfg=Get-Content "$PSScriptRoot/../implement.example.json" -Raw | ConvertFrom-Json
$testCfg.ollamaModel='fixture-implementation:27b';$testCfg.ollamaMergeConflictModel='fixture-conflict:4b'
$testCfg.provider='Codex';$testCfg.owners=@('fixture');$testCfg.cloneRoot="$dir/clones";$testCfg.stateDirectory="$dir/state"
$testCfg|ConvertTo-Json -Depth 9|Set-Content $ConfigPath
. "$PSScriptRoot/../common.ps1"
. "$PSScriptRoot/../workspace.ps1"
. "$PSScriptRoot/../merge-conflict.ps1"
$locks=Join-Path $dir 'locks'
$null=New-Item -ItemType Directory $locks
$script:LogFile=Join-Path $dir 'test.log'
$repo='fixture/project';$n=1;$key=Get-Key $repo $n
$codingStandards='Test standards';$AllowErrorTriage=$true
function Assert-True($condition,[string]$message) { if (!$condition) { throw $message } }
function Test-Cancellation {}
function Test-RecordedProcess($Path) { return $false }
function Test-PendingErrorRepair($Key) { return $false }
function Test-UnresolvedLocalVerificationFailure($Path) { return $false }
function Assert-LocalModelReady { Assert-True ($selectedProvider -eq 'Ollama' -and $localModel -ceq 'fixture-conflict:4b') 'Local readiness used wrong provider/model' }
function Assert-LocalSandboxReady { Assert-True ($selectedProvider -eq 'Ollama') 'Local sandbox used wrong provider' }
function Get-OpenPR($Name,$Number) { return $script:prFixture }
function Get-TrackedPR($Name,$Number) { return $script:prFixture }
function Get-ConflictPR($Url) {
    $result=$script:prFixture.PSObject.Copy()
    $result.headRefOid=Invoke-Checked git @('-C',$script:remote,'rev-parse','readypilot/issue-1')
    if ($result.headRefOid -ne $script:prFixture.headRefOid) { $result.mergeable='MERGEABLE' }
    return $result
}
function Get-Issue($Number) { [pscustomobject]@{state='OPEN';labels=@([pscustomobject]@{name=$script:status})} }
function Set-IssueStatus($Label,$Color) { $script:status=$Label }
function Request-Human($Reason) { $script:status=$labels.human; $script:humanReason=$Reason }
function Test-Blocked($Item,$Name) { return $false }
function Sync-Repository { $null=Invoke-Checked git @('-C',$script:clone,'fetch','origin'); return $script:clone }
function Invoke-Checked([string]$File,[string[]]$Arguments) {
    if ($File -eq 'gh') {
        if ($Arguments[0] -eq 'api') { return (@{state='open';labels=@(@{name=$script:status});number=$n}|ConvertTo-Json -Depth 4 -Compress) }
        throw 'Unexpected GitHub call'
    }
    $r=Invoke-NativeCaptured $File $Arguments
    if ($r.exitCode -ne 0) { throw "$File failed: $($Arguments -join ' ')" }
    return $r.output
}
function Invoke-Codex($Settings,$PromptText,$Sandbox,$OutputFile) {
    $script:agentCalls++
    Assert-True ($selectedProvider -eq 'Ollama') 'Paid implementation provider leaked into repair'
    $arguments=Get-AgentArguments $Settings $Sandbox $OutputFile $worktree
    Assert-True ($arguments[[array]::IndexOf($arguments,'--model')+1] -ceq 'fixture-conflict:4b' -and '--oss' -in $arguments) 'Conflict invocation used wrong phase model/provider'
    Assert-True ($Sandbox -eq 'workspace-write') 'Incorrect sandbox'
    Assert-True ($PromptText -match 'conflict.txt') 'Missing conflict context'
    if ($script:scenario -eq 'human') { 'REVIEW'|Set-Content $OutputFile; return }
    "base and topic"|Set-Content "$worktree/conflict.txt"
    if ($script:scenario -eq 'out-of-scope') { 'bad'|Set-Content "$worktree/unrelated.txt" }
    'COMPLETE'|Set-Content $OutputFile
}
function New-Scenario([string]$Scenario) {
    $script:scenario=$Scenario;$script:agentCalls=0;$script:status=$labels.review;$script:humanReason=''
    $path=Join-Path $dir $Scenario
    $null=New-Item -ItemType Directory $path
    $script:runDir=Join-Path $path 'run';$null=New-Item -ItemType Directory $runDir
    $source=Join-Path $path 'source';$remote=Join-Path $path 'remote';$script:remote=$remote;$script:clone=Join-Path $path 'clone'
    $null=Invoke-Checked git @('init','-q','-b','main',$source)
    'initial'|Set-Content "$source/conflict.txt"
    'unchanged'|Set-Content "$source/unrelated.txt"
    $null=Invoke-Checked git @('-C',$source,'add','.')
    $null=Invoke-Checked git @('-C',$source,'commit','-qm','initial')
    $null=Invoke-Checked git @('-C',$source,'switch','-qc','readypilot/issue-1')
    'topic'|Set-Content "$source/conflict.txt"
    $null=Invoke-Checked git @('-C',$source,'commit','-qam','topic')
    $head=Invoke-Checked git @('-C',$source,'rev-parse','HEAD')
    $null=Invoke-Checked git @('-C',$source,'switch','-q','main')
    if ($Scenario -eq 'clean') { 'base'|Set-Content "$source/base.txt" }
    else { 'base'|Set-Content "$source/conflict.txt" }
    $null=Invoke-Checked git @('-C',$source,'add','.')
    $null=Invoke-Checked git @('-C',$source,'commit','-qm','base')
    $baseSha=Invoke-Checked git @('-C',$source,'rev-parse','HEAD')
    $null=Invoke-Checked git @('clone','-q','--bare',$source,$remote)
    $null=Invoke-Checked git @('clone','-q',$remote,$clone)
    $script:prFixture=[pscustomobject]@{number=1;url='https://github.com/fixture/project/pull/1';state='OPEN';headRefOid=$head;baseRefOid=$baseSha;headRefName='readypilot/issue-1';baseRefName='main';isCrossRepository=$false;mergeable='CONFLICTING'}
    $script:issue=[pscustomobject]@{title='test';body='test';state='open';number=1;labels=@([pscustomobject]@{name=$labels.review})}
    Remove-Item (Join-Path $locks "$key.merge-conflict.json") -ErrorAction SilentlyContinue
    return $remote
}
try {
    $remote=New-Scenario 'conflict'
    Assert-True ((Get-JobKind $issue $repo) -eq 'merge-conflict') 'Queue did not detect conflict'
    Assert-True ((Get-JobPriority 'triage') -lt (Get-JobPriority 'repair')) 'Triage priority'
    Assert-True ((Get-JobPriority 'repair') -lt (Get-JobPriority 'merge-conflict')) 'Repair priority'
    Assert-True ((Get-JobPriority 'merge-conflict') -lt (Get-JobPriority 'implement')) 'Conflict priority'
    Assert-True (!(Test-JobCapacity 'merge-conflict' @('implement') 'Codex' 5 3)) 'Second implementation allowed'
    Assert-True (!(Test-JobMode 'merge-conflict' 'Review')) 'Review-only writes code'
    $prFixture.mergeable='UNKNOWN';Assert-True ((Get-JobKind $issue $repo) -eq 'review') 'Unknown conflict'
    $prFixture.mergeable='CONFLICTING';$prFixture.isCrossRepository=$true;Assert-True (!(Test-ManagedMergeConflict $prFixture 1)) 'Cross-repository conflict'
    $prFixture.isCrossRepository=$false;$issue.labels[0].name=$labels.human;Assert-True (!(Get-JobKind $issue $repo)) 'Human hold'
    $issue.labels[0].name=$labels.review
    Invoke-MergeConflictRepair
    Assert-True ($selectedProvider -eq 'Codex' -and $localModel -ceq 'fixture-implementation:27b') 'Conflict model leaked outside its local invocation'
    Assert-True ($script:agentCalls -eq 1 -and $script:status -eq $labels.review) "Expected one local repair, got $script:agentCalls / $script:status / $script:humanReason"
    Assert-True ((Invoke-Checked git @('-C',$remote,'show','readypilot/issue-1:conflict.txt')) -eq 'base and topic') 'Resolved content not pushed'
    Assert-True ((Invoke-Checked git @('-C',$remote,'show','-s','--format=%P','readypilot/issue-1')) -eq "$($prFixture.headRefOid) $($prFixture.baseRefOid)") 'Bad parents'
    $remote=New-Scenario 'clean'
    Invoke-MergeConflictRepair
    Assert-True ($script:agentCalls -eq 0 -and $script:status -eq $labels.review) "Clean merge unexpectedly invoked model: $script:humanReason"
    Assert-True ((Invoke-Checked git @('-C',$remote,'show','readypilot/issue-1:base.txt')) -eq 'base') 'Clean base change not merged'
    foreach ($scenario in 'out-of-scope','human') {
        $remote=New-Scenario $scenario
        Invoke-MergeConflictRepair
        Assert-True ($script:status -eq $labels.human -and $script:agentCalls -eq 1) "$scenario must escalate"
        Assert-True ((Invoke-Checked git @('-C',$remote,'rev-parse','readypilot/issue-1')) -eq $prFixture.headRefOid) "$scenario incorrectly published"
        Assert-True (Test-Path "$runDir/merge-conflict-tree/.git") 'Lost retained work'
        $script:status=$labels.review
        Invoke-MergeConflictRepair
        Assert-True ($script:status -eq $labels.human -and $script:agentCalls -eq 1) 'Unchanged failure retried'
    }
    'PASS: confirmed conflict priority, real Git clean/conflicting merges, local-only provider, scope restrictions, retained work and bounded retry.'
} finally {
    # Test sandbox only. No user checkout or remote is touched.
    Write-Host "Test fixture: $dir"
}

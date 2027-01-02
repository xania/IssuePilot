$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../native.ps1')
. (Join-Path $PSScriptRoot '../workspace.ps1')
. (Join-Path $PSScriptRoot 'fixtures/quota-source.ps1')
$commonAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../common.ps1'),[ref]$null,[ref]$null)
foreach($name in 'Get-ConfiguredWindowsSandbox','Get-GitHubRepository','Get-Key','New-UsagePauseError','Test-UsagePauseError'){
    $fn=$commonAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    . ([scriptblock]::Create($fn.Extent.Text))
}
# The production transport now binds its quota reservation to a resolved
# context before entering the real guarded checkout gate. This fixture uses
# the same deterministic mock as other dispatcher tests; never a real model.
function Assert-FinalizationFixtureQuotaContext($Context) {
    if(!$Context -or $Context.scope -cne 'fixture-only' -or
        $Context.executable -cne (Get-Command $cfg.codex.executable -ErrorAction Stop).Source -or
        !$Context.home){throw 'Unexpected fixture quota reservation context'}
    $script:fixtureQuotaReservations++
}
function Invoke-Checked($Command,$Arguments) {
    if($Command -ne 'git'){throw 'Unexpected nonfixture operation'}
    $result=@(& git @Arguments)
    if($LASTEXITCODE){throw 'Fixture Git command failed'}
    return ($result -join [Environment]::NewLine)
}
$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
$root=(New-Item -ItemType Directory -Path (Join-Path $temp ('issuepilot-finalization-'+[guid]::NewGuid().ToString('N')))).FullName
$script:LogFile=Join-Path $root 'run.log'
try {
    $workerAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../worker.ps1'),[ref]$null,[ref]$null)
    foreach($name in 'Confirm-SelfMaintenanceProcessStopped','Confirm-SelfMaintenanceCapture','Assert-ScopedTaskNativeStart','Confirm-RepairModelStart','Start-AuthorizedAgentProcess','Invoke-CodexProcess','Invoke-Codex'){
        $fn=$workerAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
        . ([scriptblock]::Create($fn.Extent.Text))
    }
    $cleanup=$workerAst.Find({param($node) $node -is [Management.Automation.Language.TryStatementAst] -and $node.Finally -and $node.Finally.Extent.Text.Contains('$releaseAgentMarker=!$protectedAttempt')},$true)
    if(!$cleanup){throw 'Missing real transport cleanup'}
    foreach($case in 'kill-failed','capture-failed','capture-undrained','complete'){
        & {
            $Sandbox='workspace-write';$selfMaintenanceRoot=$root;$protectedAttempt=$true
            $OutputFile=Join-Path $root "$case-output";$agentMarker=Join-Path $root "$case.agent"
            'fixture process'|Set-Content -LiteralPath $agentMarker
            $proc=[pscustomobject]@{HasExited=($case -ne 'kill-failed')}
            $proc|Add-Member ScriptMethod Kill {param($tree) throw 'Fixture process termination failure'}
            $proc|Add-Member ScriptMethod Dispose {}
            $stdout=[IO.MemoryStream]::new();$stderr=[IO.MemoryStream]::new();$localGate=$null
            $outCopy=[Threading.Tasks.Task]::CompletedTask
            $errCopy=if($case -eq 'capture-failed'){[Threading.Tasks.Task]::FromCanceled([Threading.CancellationToken]::new($true))}elseif($case -eq 'capture-undrained'){[Threading.Tasks.TaskCompletionSource[bool]]::new().Task}else{[Threading.Tasks.Task]::CompletedTask}
            $held=$false
            $clock=[Diagnostics.Stopwatch]::StartNew()
            try {& ([scriptblock]::Create('& '+$cleanup.Finally.Extent.Text))}
            catch {if(!(Test-SelfMaintenanceIsolationError $_)){throw};$held=$true}
            if($case -eq 'capture-undrained' -and $clock.Elapsed.TotalSeconds -gt 15){throw 'Undrained output exceeded the bounded wait'}
            if($case -eq 'complete'){
                if($held -or (Test-Path -LiteralPath $agentMarker)){throw 'Confirmed stopped and drained process retained marker'}
            } elseif(!$held -or !(Test-Path -LiteralPath $agentMarker) -or !(Test-Path -LiteralPath "$OutputFile.jsonl.incomplete")){
                throw "Unconfirmed finalization cleared marker: $case"
            }
        }
    }
    # Check that the real post-exit wait guard bypasses the unbounded
    # ordinary transport wait for protected attempts. The actual protected
    # finally above exercises a genuinely never-completing task.
    $waitGuard=$workerAst.Find({param($node) $node -is [Management.Automation.Language.IfStatementAst] -and $node.Extent.Text.StartsWith('if (!$protectedAttempt)') -and $node.Extent.Text.Contains('$outCopy.Wait()')},$true)
    if(!$waitGuard){throw 'Missing protected process wait guard'}
    & {
        $protectedAttempt=$true
        $outCopy=[pscustomobject]@{};$errCopy=[pscustomobject]@{}
        $outCopy|Add-Member ScriptMethod Wait {throw 'Unbounded protected output wait'}
        $errCopy|Add-Member ScriptMethod Wait {throw 'Unbounded protected error wait'}
        . ([scriptblock]::Create($waitGuard.Extent.Text))
    }
    # Exercise actual wrapper + actual raw transport through the trusted
    # reservation path. It must preserve a genuine before-launch quota race.
    & {
        $selfMaintenanceRoot=$root;$repo='xania/IssuePilot';$n=19;$stage='fixture';$selectedProvider='Codex'
        $state=$root;$worktree=$root;$local=$root;$runDir=$root;$baseSha='fixture'
        $locks=$root;$key=Get-Key $repo $n
        $cfg=[pscustomobject]@{codex=[pscustomobject]@{executable='pwsh'}}
        function Test-Cancellation {}
        function Assert-SelfMaintenanceAgentPreflight {}
        # This fixture isolates transport/quota behavior, not a Git checkout.
        # The real guarded boundary has its own disposable Git fixture.
        $agentCheckoutAuthorization=[pscustomobject]@{Tree=$worktree;Head='fixture';MergeHead=''}
        function Assert-AgentWorktreeSubmodules([string]$Tree,$Config,$Authorization) {
            if ($Tree -cne $worktree -or $Authorization.Head -cne 'fixture' -or $Authorization.Tree -cne $worktree -or ![object]::ReferenceEquals($Config,$cfg)) {
                throw 'Unexpected guarded worktree handoff in quota fixture'
            }
        }
        function Set-RunStage {}
        function Get-AgentArguments {return @('-NoProfile','-NonInteractive')}
        function Set-LocalAgentEnvironment {}
        function Enter-UsageLock {[IO.MemoryStream]::new()}
        $script:fixtureQuotaReservations=0
        function Reserve-UsageProbe($Context) {Assert-FinalizationFixtureQuotaContext $Context;throw (New-UsagePauseError)}
        function Complete-UsageProbe($Probe) {if($Probe){throw 'Unexpected paid probe'}}
        $output=Join-Path $root 'prelaunch-quota'
        $paused=$false
        try {Invoke-Codex @{} 'fixture' 'workspace-write' $output}
        catch {if(!(Test-UsagePauseError $_) -or !$_.Exception.Data['IssuePilotPrelaunchQuotaPause']){throw};$paused=$true}
        if(!$paused -or $script:fixtureQuotaReservations -ne 1 -or (Get-Item -LiteralPath "$output.jsonl").Length -ne 0 -or (Test-Path -LiteralPath "$output.jsonl.incomplete") -or (Test-Path -LiteralPath (Join-Path $locks "$key.agent"))){throw 'Before-launch quota was not preserved'}
        'PASS: actual protected transport quota denial reached exactly one contextual reservation; no process or output marker'
    }
    # The model process waits for a provider lock. A changed HEAD after
    # authorization but before that lock returns must prevent actual process creation.
    & {
        $candidate=Join-Path $root 'lock-race'
        $null=Invoke-Checked git @('init','-q','-b','main',$candidate)
        $null=Invoke-Checked git @('-C',$candidate,'config','user.name','Fixture')
        $null=Invoke-Checked git @('-C',$candidate,'config','user.email','fixture@example.invalid')
        $null=Invoke-Checked git @('-C',$candidate,'config','commit.gpgsign','false')
        $null=Invoke-Checked git @('-C',$candidate,'commit','-qm','first','--allow-empty')
        $first=Invoke-Checked git @('-C',$candidate,'rev-parse','HEAD')
        $null=Invoke-Checked git @('-C',$candidate,'commit','-qm','second','--allow-empty')
        $second=Invoke-Checked git @('-C',$candidate,'rev-parse','HEAD')
        $null=Invoke-Checked git @('-C',$candidate,'update-ref','HEAD',$first)
        $worktree=$candidate; $local=$candidate; $runDir=$root;$state=$root;$locks=$root
        $selfMaintenanceRoot=$null;$stage='fixture';$selectedProvider='Codex';$repo='fixture/project';$n=99;$key='lock-race'
        $cfg=[pscustomobject]@{codex=[pscustomobject]@{executable='pwsh'}}
        $agentCheckoutAuthorization=New-AgentCheckoutAuthorization $worktree $first
        $PSScriptRoot=$root
        # Benign local process, never a model, only a disposable marker if the
        # vulnerable path starts it. Do not depend on a mock of process creation.
        '$args | Out-Null; "started" | Set-Content -LiteralPath (Join-Path $PSScriptRoot "unexpected-agent-start")'|Set-Content -LiteralPath (Join-Path $root 'agent.ps1')
        function Test-Cancellation {}
        function Set-RunStage {}
        function Get-AgentArguments {return @('-NoProfile','-NonInteractive')}
        function Set-LocalAgentEnvironment {}
        function Enter-UsageLock {
            $null=Invoke-Checked git @('-C',$candidate,'update-ref','HEAD',$second)
            [IO.MemoryStream]::new()
        }
        $script:fixtureQuotaReservations=0
        function Reserve-UsageProbe($Context) {Assert-FinalizationFixtureQuotaContext $Context;return $null}
        function Complete-UsageProbe {}
        $out=Join-Path $root 'lock-race-result'
        $held=$false
        try {Invoke-CodexProcess @{} 'fixture' 'read-only' $out $agentCheckoutAuthorization} catch {$held=Test-SubmoduleInfrastructureError $_}
        if(!$held -or $script:fixtureQuotaReservations -ne 1 -or (Test-Path (Join-Path $root 'unexpected-agent-start')) -or
            (Get-Item -LiteralPath "$out.jsonl").Length -or (Test-Path (Join-Path $locks "$key.agent"))){
            throw 'Checkout changed while waiting for provider capacity but process was not prevented'
        }
    }
    # Exercise the actual protected process-start gate after capacity wait.
    # A linked candidate's own hooks directory is outside its writable tree.
    & {
        $repoRoot=Join-Path $root 'protected-source';$candidate=Join-Path $root 'protected-lock-race'
        $null=Invoke-Checked git @('init','-q','-b','main',$repoRoot)
        $null=Invoke-Checked git @('-C',$repoRoot,'config','user.name','Fixture')
        $null=Invoke-Checked git @('-C',$repoRoot,'config','user.email','fixture@example.invalid')
        $null=Invoke-Checked git @('-C',$repoRoot,'config','commit.gpgsign','false')
        $null=Invoke-Checked git @('-C',$repoRoot,'commit','-qm','initial','--allow-empty')
        $head=Invoke-Checked git @('-C',$repoRoot,'rev-parse','HEAD')
        $null=Invoke-Checked git @('-C',$repoRoot,'worktree','add','--detach',$candidate,$head)
        Assert-SelfMaintenanceGitExecution $repoRoot $candidate
        Assert-SelfMaintenanceGitExecution $candidate $candidate
        $worktree=$candidate;$local=$repoRoot;$runDir=$root;$state=$root;$locks=$root
        $selfMaintenanceRoot=$candidate;$stage='fixture';$selectedProvider='Codex';$repo='fixture/project';$n=100;$key='protected-lock-race'
        $cfg=[pscustomobject]@{codex=[pscustomobject]@{executable='pwsh'}}
        $agentCheckoutAuthorization=New-AgentCheckoutAuthorization $worktree $head
        $PSScriptRoot=$root
        [IO.File]::Delete((Join-Path $root 'unexpected-agent-start'))
        function Test-Cancellation {}
        function Set-RunStage {}
        function Get-AgentArguments {return @('-NoProfile','-NonInteractive')}
        function Set-LocalAgentEnvironment {}
        function Enter-UsageLock {
            $null=Invoke-Checked git @('-C',$candidate,'config','core.fsmonitor','true')
            [IO.MemoryStream]::new()
        }
        $script:fixtureQuotaReservations=0
        function Reserve-UsageProbe($Context) {Assert-FinalizationFixtureQuotaContext $Context;return $null}
        function Complete-UsageProbe {}
        $out=Join-Path $root 'protected-lock-race-result'
        $held=$false
        try {Invoke-CodexProcess @{} 'fixture' 'workspace-write' $out $agentCheckoutAuthorization} catch {$held=Test-SelfMaintenanceIsolationError $_}
        if(!$held -or $script:fixtureQuotaReservations -ne 1 -or (Test-Path (Join-Path $root 'unexpected-agent-start')) -or
            (Get-Item -LiteralPath "$out.jsonl").Length -or (Test-Path (Join-Path $locks "$key.agent"))){
            throw 'Protected checkout configured executable monitor while waiting but process was not prevented'
        }
        $null=Invoke-Checked git @('-C',$candidate,'config','--unset','core.fsmonitor')
    }

    # A real disposable remote proves tags are not published even if config
    # ordinarily follows them or mirrors all references.
    $publication=Join-Path $root 'publication'
    $remote=Join-Path $root 'remote.git'
    $null=Invoke-Checked git @('init','--bare',$remote)
    $null=Invoke-Checked git @('init',$publication)
    $null=Invoke-Checked git @('-C',$publication,'config','user.name','Fixture')
    $null=Invoke-Checked git @('-C',$publication,'config','user.email','fixture@example.invalid')
    $null=Invoke-Checked git @('-C',$publication,'config','commit.gpgsign','false')
    'fixture'|Set-Content (Join-Path $publication 'source.txt')
    $null=Invoke-Checked git @('-C',$publication,'add','source.txt')
    $null=Invoke-Checked git @('-C',$publication,'commit','-m','fixture')
    $null=Invoke-Checked git @('-C',$publication,'tag','-a','unrelated-tag','-m','fixture')
    $null=Invoke-Checked git @('-C',$publication,'remote','add','origin',$remote)
    $null=Invoke-Checked git @('-C',$publication,'config','push.followTags','true')
    $null=Invoke-Checked git @('-C',$publication,'config','remote.origin.mirror','true')
    Publish-IssueBranch $publication 'readypilot/issue-19' -BranchOnly
    $refs=Invoke-Checked git @('-C',$remote,'for-each-ref','--format=%(refname)')
    if($refs -cne 'refs/heads/readypilot/issue-19'){throw "Unexpected published refs $refs"}
    if($IsWindows){
        $live=Join-Path $root 'live'
        $state=Join-Path $root 'state'
        $worktree=Join-Path $state 'worktrees/xania_IssuePilot/issue-19'
        $null=New-Item -ItemType Directory -Path $live,(Split-Path -Parent $worktree) -Force
        $null=Invoke-Checked git @('-C',$live,'init')
        $null=Invoke-Checked git @('-C',$live,'config','user.name','Fixture')
        $null=Invoke-Checked git @('-C',$live,'config','user.email','fixture@example.invalid')
        $null=Invoke-Checked git @('-C',$live,'config','commit.gpgsign','false')
        'live sentinel'|Set-Content (Join-Path $live 'worker.ps1')
        $null=Invoke-Checked git @('-C',$live,'add','worker.ps1')
        $null=Invoke-Checked git @('-C',$live,'commit','-m','fixture')
        $null=Invoke-Checked git @('-C',$live,'remote','add','origin','https://github.com/xania/IssuePilot.git')
        $baseSha=Invoke-Checked git @('-C',$live,'rev-parse','HEAD')
        $null=Invoke-Checked git @('-C',$live,'config','extensions.worktreeConfig','true')
        $null=Invoke-Checked git @('-C',$live,'worktree','add','--detach',$worktree,$baseSha)
        $include=Join-Path $root 'branch-only.config'
        $null=Invoke-Checked git @('config','--file',$include,'gpg.ssh.defaultKeyCommand','fixture-must-not-run')
        $branch='readypilot/issue-19'
        $null=Invoke-Checked git @('-C',$worktree,'config','--worktree',"includeIf.onbranch:$branch.path",$include)
        $cfg=[pscustomobject]@{owners=@('xania');windowsSandbox='mxc';selfMaintenanceRepositories=@('xania/IssuePilot')}
        $repo='xania/IssuePilot';$n=19;$local=$live
        $selfMaintenanceRoot=Get-VerifiedSelfMaintenanceRoot $cfg $repo $n $state $worktree $live $live $baseSha
        'candidate changed'|Set-Content (Join-Path $worktree 'worker.ps1')
        $held=$false
        try { & {$PSScriptRoot=$live;Save-IssueChanges 'fixture candidate change'} }
        catch {if(!(Test-SelfMaintenanceIsolationError $_) -and !(Test-SubmoduleInfrastructureError $_)){throw};$held=$true}
        $actualBranch=Invoke-Checked git @('-C',$worktree,'branch','--show-current')
        if(!$held -or $actualBranch -cnotin '',$branch -or
            (Get-Content -LiteralPath (Join-Path $live 'worker.ps1') -Raw).Trim() -cne 'live sentinel'){
            throw 'Effective branch configuration was not held after branch attachment'
        }
    }
    'PASS: actual transport-finally marker retention and branch-conditional signing configuration hold'
} finally {
    $resolved=[IO.Path]::GetFullPath($root)
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -match '^issuepilot-finalization-[a-f0-9]{32}$'){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../workspace.ps1')
$commonAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../common.ps1'),[ref]$null,[ref]$null)
foreach($name in 'Get-ConfiguredWindowsSandbox','Get-GitHubRepository','Get-Key'){
    $fn=$commonAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    . ([scriptblock]::Create($fn.Extent.Text))
}
function Invoke-Checked($Command,$Arguments) {
    if($Command -ne 'git'){throw 'Unexpected nonfixture operation'}
    $result=@(& git @Arguments)
    if($LASTEXITCODE){throw 'Fixture Git command failed'}
    return ($result -join [Environment]::NewLine)
}
$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
$root=(New-Item -ItemType Directory -Path (Join-Path $temp ('issuepilot-finalization-'+[guid]::NewGuid().ToString('N')))).FullName
try {
    $workerAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../worker.ps1'),[ref]$null,[ref]$null)
    foreach($name in 'Confirm-SelfMaintenanceProcessStopped','Confirm-SelfMaintenanceCapture'){
        $fn=$workerAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
        . ([scriptblock]::Create($fn.Extent.Text))
    }
    $cleanup=$workerAst.Find({param($node) $node -is [Management.Automation.Language.TryStatementAst] -and $node.Finally -and $node.Finally.Extent.Text.Contains('$releaseAgentMarker=!$protectedAttempt')},$true)
    if(!$cleanup){throw 'Missing real transport cleanup'}
    foreach($case in 'kill-failed','capture-failed','complete'){
        & {
            $Sandbox='workspace-write';$selfMaintenanceRoot=$root
            $OutputFile=Join-Path $root "$case-output";$agentMarker=Join-Path $root "$case.agent"
            'fixture process'|Set-Content -LiteralPath $agentMarker
            $proc=[pscustomobject]@{HasExited=($case -ne 'kill-failed')}
            $proc|Add-Member ScriptMethod Kill {param($tree) throw 'Fixture process termination failure'}
            $proc|Add-Member ScriptMethod Dispose {}
            $stdout=[IO.MemoryStream]::new();$stderr=[IO.MemoryStream]::new();$localGate=$null
            $outCopy=[Threading.Tasks.Task]::CompletedTask
            $errCopy=if($case -eq 'capture-failed'){[Threading.Tasks.Task]::FromCanceled([Threading.CancellationToken]::new($true))}else{[Threading.Tasks.Task]::CompletedTask}
            $held=$false
            try {& ([scriptblock]::Create('& '+$cleanup.Finally.Extent.Text))}
            catch {if(!(Test-SelfMaintenanceIsolationError $_)){throw};$held=$true}
            if($case -eq 'complete'){
                if($held -or (Test-Path -LiteralPath $agentMarker)){throw 'Confirmed stopped and drained process retained marker'}
            } elseif(!$held -or !(Test-Path -LiteralPath $agentMarker) -or !(Test-Path -LiteralPath "$OutputFile.jsonl.incomplete")){
                throw "Unconfirmed finalization cleared marker: $case"
            }
        }
    }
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
        catch {if(!(Test-SelfMaintenanceIsolationError $_)){throw};$held=$true}
        if(!$held -or (Invoke-Checked git @('-C',$worktree,'branch','--show-current')) -cne $branch -or
            (Invoke-Checked git @('-C',$worktree,'config','--get','gpg.ssh.defaultKeyCommand')) -cne 'fixture-must-not-run' -or
            (Get-Content -LiteralPath (Join-Path $live 'worker.ps1') -Raw).Trim() -cne 'live sentinel'){
            throw 'Effective branch configuration was not held after branch attachment'
        }
    }
    'PASS: actual transport-finally marker retention and branch-conditional signing configuration hold'
} finally {
    $resolved=[IO.Path]::GetFullPath($root)
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -match '^issuepilot-finalization-[a-f0-9]{32}$'){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

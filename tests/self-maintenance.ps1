. (Join-Path $PSScriptRoot '../technical-hold.ps1')
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../native.ps1')
. (Join-Path $PSScriptRoot '../workspace.ps1')
. (Join-Path $PSScriptRoot '../cloud-fallback.ps1')
. (Join-Path $PSScriptRoot '../handoff.ps1')
. (Join-Path $PSScriptRoot '../merge-conflict.ps1')
$tokens=$null;$errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../common.ps1'),[ref]$tokens,[ref]$errors)
foreach($name in 'Get-ConfiguredWindowsSandbox','Get-GitHubRepository','Get-WindowsSandboxArguments','Get-Key','Get-JobKind'){
    $fn=$ast.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    . ([scriptblock]::Create($fn.Extent.Text))
}
function Invoke-Checked($Command,$Arguments) {
    if($Command -ne 'git'){throw 'Nonfixture command'}
    $result=@(& git @Arguments)
    if($LASTEXITCODE){throw 'Fixture Git command failed'}
    return ($result -join [Environment]::NewLine)
}
function Assert-Rejected([scriptblock]$Action) {
    $rejected=$false
    try { $null=& $Action } catch { $rejected=$true }
    if(!$rejected){throw 'Unverified self-maintenance accepted'}
}
$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
$fixture=(New-Item -ItemType Directory -Path (Join-Path $temp ('issuepilot-self-maintenance-'+[guid]::NewGuid().ToString('N')))).FullName
try {
    $script:LogFile=Join-Path $fixture 'native.log'
    $config=[pscustomobject]@{owners=@('xania');windowsSandbox='mxc';selfMaintenanceRepositories=@('xania/IssuePilot');codex=[pscustomobject]@{profile=$null}}
    if (!(Test-SelfMaintenanceEnabled $config 'xania/IssuePilot') -or (Test-SelfMaintenanceEnabled $config 'xania/ObjectMapper') -or (Test-SelfMaintenanceEnabled ([pscustomobject]@{}) 'xania/IssuePilot')) {throw 'Trusted repository opt-in rejected or leaked'}
    Assert-Rejected {Test-SelfMaintenanceEnabled ([pscustomobject]@{selfMaintenanceRepositories=@('xania/Other');owners=@('xania')}) 'xania/IssuePilot'}
    $malformed=[pscustomobject]@{selfMaintenanceRepositories='xania/IssuePilot';owners=@('xania')}
    foreach($unrelated in 'xania/RouteControl','xania/ObjectMapper','xania/Xania.IoC'){
        if(Test-SelfMaintenanceEnabled $malformed $unrelated){throw 'Unrelated repository enabled self-maintenance'}
    }
    Assert-Rejected {Test-SelfMaintenanceEnabled $malformed 'xania/IssuePilot'}
    $live=Join-Path $fixture 'live'
    $state=Join-Path $fixture 'state'
    $candidate=Join-Path $state 'worktrees/xania_IssuePilot/issue-11'
    $run=Join-Path $state 'run'
    $locks=Join-Path $state 'locks'
    $repo='xania/IssuePilot';$n=11
    $null=New-Item -ItemType Directory -Path $live,(Split-Path -Parent $candidate),$run,$locks -Force
    $null=Invoke-Checked git @('-C',$live,'init')
    'live sentinel' | Set-Content (Join-Path $live 'worker.ps1')
    $null=Invoke-Checked git @('-C',$live,'add','worker.ps1')
    $null=Invoke-Checked git @('-C',$live,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','-m','fixture')
    $null=Invoke-Checked git @('-C',$live,'remote','add','origin','https://github.com/xania/IssuePilot.git')
    $baseSha=Invoke-Checked git @('-C',$live,'rev-parse','HEAD')
    $null=Invoke-Checked git @('-C',$live,'update-ref','refs/remotes/origin/main',$baseSha)
    $null=Invoke-Checked git @('-C',$live,'worktree','add','--detach',$candidate,'HEAD')
    if ($IsWindows) {
        $verified=Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha
        if($verified -cne $candidate -or (Get-SelfMaintenanceSourcePolicy $verified) -notmatch 'candidate worker.ps1'){throw 'Isolated worktree not allowed'}
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 12 $state $candidate $live $live $baseSha}
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/ObjectMapper' 11 $state $candidate $live $live $baseSha}
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $live $live $live $baseSha}
        $next=Join-Path $state 'worktrees/xania_IssuePilot/issue-12'
        Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 12 $state $next $live $live $baseSha
        if(Test-Path $next){throw 'Pre-open check mutated the filesystem'}
        $null=New-Item -ItemType Junction -Path $next -Target $live
        try {Assert-Rejected {Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 12 $state $next $live $live $baseSha}}
        finally {Remove-Item -LiteralPath $next -Force}
        # Conditional Git configuration can activate only after registration.
        # Exercise the actual opening function with real disposable Git, fake
        # only GitHub ls-remote; the unknown smudge filter must never execute.
        & {
            $conditionalLive=Join-Path $fixture 'conditional-live'
            $conditionalState=Join-Path $fixture 'conditional-state'
            $conditionalRun=Join-Path $fixture 'conditional-run'
            $newCandidate=Join-Path $conditionalState 'worktrees/xania_IssuePilot/issue-12'
            $positiveCandidate=Join-Path $conditionalState 'worktrees/xania_IssuePilot/issue-13'
            $afterCandidate=Join-Path $conditionalState 'worktrees/xania_IssuePilot/issue-14'
            $conditionalRemoteTip=''
            $mergeMarker=Join-Path $conditionalRun 'unexpected-merge'
            $null=New-Item -ItemType Directory -Path $conditionalLive,$conditionalRun,(Split-Path -Parent $newCandidate) -Force
            function Invoke-Checked($Command,$Arguments) {
                if($Command -ne 'git'){throw 'Nonfixture command'}
                if('ls-remote' -in $Arguments){
                    if($conditionalRemoteTip -and 'refs/heads/readypilot/issue-14' -in $Arguments){return "$conditionalRemoteTip`trefs/heads/readypilot/issue-14"}
                    return ''
                }
                if('fetch' -in $Arguments -and $conditionalRemoteTip){return ''}
                if('merge' -in $Arguments -and $afterCandidate -in $Arguments){'unexpected'|Set-Content $mergeMarker;throw 'Unverified merge reached'}
                $result=@(& git @Arguments);if($LASTEXITCODE){throw 'Fixture Git command failed'};return ($result -join [Environment]::NewLine)
            }
            $local=$conditionalLive
            $null=Invoke-Checked git @('-C',$local,'init')
            [IO.File]::WriteAllText((Join-Path $local '.gitattributes'),"*.txt filter=fixture`n")
            [IO.File]::WriteAllText((Join-Path $local 'data.txt'),'fixture')
            $null=Invoke-Checked git @('-C',$local,'add','.gitattributes','data.txt')
            $null=Invoke-Checked git @('-C',$local,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','-m','conditional fixture')
            $null=Invoke-Checked git @('-C',$local,'remote','add','origin','https://github.com/xania/IssuePilot.git')
            $baseSha=Invoke-Checked git @('-C',$local,'rev-parse','HEAD')
            $commonDir=Invoke-Checked git @('-C',$local,'rev-parse','--path-format=absolute','--git-common-dir')
            $null=Invoke-Checked git @('-C',$local,'update-ref','refs/remotes/origin/main',$baseSha)
            $sentinel=Join-Path $conditionalRun 'unexpected-filter'
            $filterScript=Join-Path $conditionalRun 'smudge.sh'
            [IO.File]::WriteAllText($filterScript,("#!/bin/sh`n"+"echo unexpected > '"+$sentinel.Replace('\','/')+"'`ncat`n"))
            $include=Join-Path $conditionalRun 'conditional.config'
            $null=Invoke-Checked git @('config','--file',$include,'filter.fixture.smudge',("sh '"+$filterScript.Replace('\','/')+"'"))
            $includeKey='includeIf.gitdir:**/worktrees/issue-12.path'
            $null=Invoke-Checked git @('-C',$local,'config',$includeKey,$include)
            $held=$false
            try {Open-VerifiedSelfMaintenanceWorktree $config 'xania/IssuePilot' 12 $conditionalState $newCandidate $local $local $baseSha 'readypilot/issue-12'|Out-Null}
            catch {if(!(Test-SelfMaintenanceIsolationError $_) -and !(Test-SubmoduleInfrastructureError $_)){throw};$held=$true}
            if(!$held -or (Test-Path (Join-Path $newCandidate 'data.txt')) -or (Test-Path $sentinel)){throw 'Conditional filter was not held before population'}
            $registered=Test-Path (Join-Path $newCandidate '.git')
            if($registered -and !(Invoke-Checked git @('-C',$newCandidate,'config','--get','filter.fixture.smudge'))){throw 'Conditional config was not active in the rejected worktree'}
            # Even after correction of the conditional config, an incomplete
            # retained registration may not be mistaken for a normal checkout.
            $null=Invoke-Checked git @('-C',$local,'config','--unset',$includeKey)
            if (!$registered) { $null=Invoke-Checked git @('-C',$local,'worktree','add','--detach','--no-checkout',$newCandidate,$baseSha) }
            Assert-Rejected {Open-VerifiedSelfMaintenanceWorktree $config 'xania/IssuePilot' 12 $conditionalState $newCandidate $local $local $baseSha 'readypilot/issue-12'}
            if((Test-Path (Join-Path $newCandidate 'data.txt')) -or (Test-Path $sentinel)){throw 'Incomplete retained registration was silently populated'}
            # A different, ordinary named issue branch still populates normally.
            $null=Invoke-Checked git @('-C',$local,'branch','readypilot/issue-13',$baseSha)
            $opened=Open-VerifiedSelfMaintenanceWorktree $config 'xania/IssuePilot' 13 $conditionalState $positiveCandidate $local $local $baseSha 'readypilot/issue-13'
            if($opened -cne $positiveCandidate -or [IO.File]::ReadAllText((Join-Path $opened 'data.txt')) -cne 'fixture' -or (Invoke-Checked git @('-C',$opened,'status','--porcelain')).Trim() -or (Test-Path $sentinel)){throw 'Verified named worktree did not populate cleanly'}
            # A tracked include becomes active only AFTER restore; both local
            # and remote branch tips exercise the actual subsequent merge path.
            $tracked=Join-Path $local 'tracked-config'
            $null=Invoke-Checked git @('config','--file',$tracked,'filter.fixture.smudge',("sh '"+$filterScript.Replace('\','/')+"'"))
            $null=Invoke-Checked git @('-C',$local,'add','tracked-config')
            $null=Invoke-Checked git @('-C',$local,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','-m','tracked include')
            $branchTip=Invoke-Checked git @('-C',$local,'rev-parse','HEAD')
            $null=Invoke-Checked git @('-C',$local,'branch','readypilot/issue-14',$branchTip)
            [IO.File]::WriteAllText((Join-Path $local 'data.txt'),'newer fixture')
            $null=Invoke-Checked git @('-C',$local,'add','data.txt')
            $null=Invoke-Checked git @('-C',$local,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','-m','remote advance')
            $conditionalRemoteTip=Invoke-Checked git @('-C',$local,'rev-parse','HEAD')
            $null=Invoke-Checked git @('-C',$local,'update-ref','refs/remotes/origin/readypilot/issue-14',$conditionalRemoteTip)
            $null=Invoke-Checked git @('-C',$local,'update-ref','refs/remotes/origin/main',$conditionalRemoteTip)
            $baseSha=$conditionalRemoteTip
            $targetInclude=Join-Path $afterCandidate 'tracked-config'
            $null=Invoke-Checked git @('-C',$local,'config','--add','include.path',$targetInclude)
            try {
                Assert-Rejected {Open-VerifiedSelfMaintenanceWorktree $config 'xania/IssuePilot' 14 $conditionalState $afterCandidate $local $local $baseSha 'readypilot/issue-14'}
                if((Test-Path $mergeMarker) -or (Test-Path $sentinel)){throw 'Untrusted configuration reached a merge or executed a filter.'}
                if(Test-Path $targetInclude) {
                    if(!(Invoke-Checked git @('-C',$afterCandidate,'config','--get','filter.fixture.smudge')) -or (Invoke-Checked git @('-C',$afterCandidate,'rev-parse','HEAD')) -cne $branchTip){throw 'Post-population revalidation failed before merge'}
                } elseif(Test-Path (Join-Path $afterCandidate 'data.txt')) {throw 'Rejected checkout was partially populated.'}
            } finally {$null=Invoke-Checked git @('-C',$local,'config','--unset-all','include.path')}
        }
        $link=Join-Path $candidate 'escape'
        $null=New-Item -ItemType Junction -Path $link -Target $live
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        # Invoke the same opening gate used by the worker. A malicious retained
        # tree must be rejected before even the *mocked* Git open can mutate it.
        & {
            function Open-IssueWorktree($BranchName,$DefaultPath) {
                'unexpected-open' | Set-Content (Join-Path $run 'open-touched')
                return $DefaultPath
            }
            Assert-Rejected {Open-VerifiedSelfMaintenanceWorktree $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha 'readypilot/issue-11'}
            if(Test-Path (Join-Path $run 'open-touched')){throw 'Rejected worktree was opened before validation'}
        }
        Remove-Item -LiteralPath $link -Force
        $null=Invoke-Checked git @('-C',$live,'remote','set-url','origin','https://github.com/xania/Other.git')
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        $null=Invoke-Checked git @('-C',$live,'remote','set-url','origin','https://github.com/xania/IssuePilot.git')
        # An ahead detached commit cannot be converted to the issue branch.
        'unrelated candidate commit'|Set-Content (Join-Path $candidate 'unrelated.txt')
        $null=Invoke-Checked git @('-C',$candidate,'add','unrelated.txt')
        $null=Invoke-Checked git @('-C',$candidate,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','-m','unrelated detached change')
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        Assert-Rejected {Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        # Restore only the disposable fixture, never real work.
        $null=Invoke-Checked git @('-C',$candidate,'checkout','--detach',$baseSha)
        $null=Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha
        # Real nested normal repository and linked worktree markers must both
        # be rejected by the root check and the pre-open path.
        $nestedRepo=Join-Path $candidate 'unrelated-repository'
        $null=New-Item -ItemType Directory -Path $nestedRepo
        $null=Invoke-Checked git @('-C',$nestedRepo,'init')
        Assert-Rejected {Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        Assert-Rejected {Assert-SelfMaintenanceAgentPreflight $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha $verified $run 'Codex'}
        $nestedResolved=[IO.Path]::GetFullPath($nestedRepo)
        if(!$nestedResolved.StartsWith($candidate+[IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase)){throw 'Invalid fixture cleanup'}
        Remove-Item -LiteralPath $nestedResolved -Recurse -Force
        $nestedBare=Join-Path $candidate 'unrelated-bare-repository'
        $null=Invoke-Checked git @('init','--bare',$nestedBare)
        Assert-Rejected {Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        Assert-Rejected {Assert-SelfMaintenanceAgentPreflight $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha $verified $run 'Codex'}
        $bareResolved=[IO.Path]::GetFullPath($nestedBare)
        if(!$bareResolved.StartsWith($candidate+[IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase)){throw 'Invalid fixture cleanup'}
        Remove-Item -LiteralPath $bareResolved -Recurse -Force
        $nestedTree=Join-Path $candidate 'unrelated-linked-tree'
        $null=Invoke-Checked git @('-C',$live,'worktree','add','--detach',$nestedTree,'HEAD')
        Assert-Rejected {Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        Assert-Rejected {Assert-SelfMaintenanceAgentPreflight $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha $verified $run 'Ollama'}
        $null=Invoke-Checked git @('-C',$live,'worktree','remove',$nestedTree)
        # Use the real preparation function with a wrong effective origin,
        # recording any unexpected fetch without making network calls.
        & {
            $repo='xania/IssuePilot';$n=11;$cfg=$config;$managedPath=$candidate;$base='main';$allowFixtureFetch=$false
            function Test-Cancellation {}
            function Get-Key($Name,$Number){'fixture-lock'}
            function Enter-Lock($Key){[IO.MemoryStream]::new()}
            function Resolve-Checkout {throw 'Self-maintenance must never use checkout discovery or cloning'}
            function Invoke-Checked($Command,$Arguments) {
                if ('fetch' -in $Arguments) {
                    if($allowFixtureFetch){'fixture-fetch'|Set-Content (Join-Path $run 'safe-fetch');return ''}
                    'network-forbidden'|Set-Content (Join-Path $run 'fetch-invoked');throw 'Unexpected network call'
                }
                $result=@(& git @Arguments); if($LASTEXITCODE){throw 'Fixture Git command failed'}; return ($result -join [Environment]::NewLine)
            }
            $missing=Join-Path $run 'unprovisioned-installation'
            Assert-Rejected {Sync-Repository -SelfMaintenance -Installation $missing}
            if(Test-Path $missing){throw 'Self-maintenance cloned or created missing checkout'}
            $null=Invoke-Checked git @('-C',$live,'remote','set-url','origin','https://github.com/xania/Other.git')
            try {
                $held=$false
                try {Sync-Repository -SelfMaintenance -Installation $live|Out-Null} catch {if(!(Test-SelfMaintenanceIsolationError $_) -and !(Test-SubmoduleInfrastructureError $_)){throw};$held=$true}
                if(!$held -or (Test-Path (Join-Path $run 'fetch-invoked'))){throw 'Unsafe checkout preparation triggered a fetch or an untagged error'}
            } finally {$null=Invoke-Checked git @('-C',$live,'remote','set-url','origin','https://github.com/xania/IssuePilot.git')}
            $null=Invoke-Checked git @('-C',$live,'remote','set-url','--push','origin','https://github.com/xania/Other.git')
            try {
                $held=$false
                try {Sync-Repository -SelfMaintenance -Installation $live|Out-Null} catch {if(!(Test-SelfMaintenanceIsolationError $_) -and !(Test-SubmoduleInfrastructureError $_)){throw};$held=$true}
                if(!$held -or (Test-Path (Join-Path $run 'fetch-invoked'))){throw 'Unsafe push destination was not terminal before fetch'}
            } finally {$null=Invoke-Checked git @('-C',$live,'config','--unset','remote.origin.pushurl')}
            $allowFixtureFetch=$true
            if((Sync-Repository -SelfMaintenance -Installation $live) -cne $live -or !(Test-Path (Join-Path $run 'safe-fetch'))){throw 'Trusted installed checkout did not use the verified fetch path'}
        }
        # Worktree-local config can rewrite a push independently of the common
        # checkout. Never make a network call: test only effective URL resolution.
        $null=Invoke-Checked git @('-C',$live,'config','extensions.worktreeConfig','true')
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','remote.origin.pushurl','https://github.com/xania/Other.git')
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        Assert-Rejected {Assert-SelfMaintenanceCandidateIdentity $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha $verified}
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','--unset','remote.origin.pushurl')
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','remote.origin.url','https://github.com/xania/Other.git')
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','--unset','remote.origin.url')
        # Effective hook paths must be proven outside the candidate before
        # opening, authorizing, staging, committing, cleanup or publication.
        $hooks=Join-Path $candidate 'candidate-hooks'
        $null=New-Item -ItemType Directory -Path $hooks
        $sentinel=Join-Path $run 'hook-executed'
        $hookTarget=$sentinel.Replace('\','/')
        [IO.File]::WriteAllText((Join-Path $hooks 'pre-commit'),("#!/bin/sh`n" + "echo unexpected > '$hookTarget'`n"))
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','core.hooksPath','candidate-hooks')
        Assert-Rejected {Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        Assert-Rejected {Assert-SelfMaintenanceAgentPreflight $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha $verified $run 'Codex'}
        & {
            $cfg=$config;$repo='xania/IssuePilot';$n=11;$worktree=$candidate;$local=$live;$selfMaintenanceRoot=$verified;$branch='readypilot/issue-11'
            $held=$false
            try {Save-IssueChanges 'Must not execute hook'} catch {if(!(Test-SelfMaintenanceIsolationError $_) -and !(Test-SubmoduleInfrastructureError $_)){throw};$held=$true}
            if(!$held -or (Test-Path $sentinel) -or (Invoke-Checked git @('-C',$candidate,'diff','--cached','--name-only')).Trim()){throw 'Candidate hook path reached staging or execution'}
        }
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','core.hooksPath',$hooks)
        & {
            $production=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Checked'},$true)
            . ([scriptblock]::Create($production.Extent.Text))
            Assert-Rejected {Assert-SelfMaintenanceGitExecution $candidate $candidate}
        }
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        Assert-Rejected {Assert-SelfMaintenanceCandidateIdentity $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha $verified}
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','--unset','core.hooksPath')
        $null=Invoke-Checked git @('-C',$live,'config','core.hooksPath',$hooks)
        Assert-Rejected {Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        $null=Invoke-Checked git @('-C',$live,'config','--unset','core.hooksPath')
        $externalHooks=Join-Path $run 'trusted-hooks'
        $null=New-Item -ItemType Directory -Path $externalHooks
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','core.hooksPath',$externalHooks)
        $null=Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','--unset','core.hooksPath')
        $linkedHooks=Join-Path $run 'redirected-hooks'
        $null=New-Item -ItemType Junction -Path $linkedHooks -Target $hooks
        try {
            $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','core.hooksPath',$linkedHooks)
            & {
                $production=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Checked'},$true)
                . ([scriptblock]::Create($production.Extent.Text))
                Assert-Rejected {Assert-SelfMaintenanceGitExecution $candidate $candidate}
            }
            Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        } finally {
            $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','--unset','core.hooksPath')
            Remove-Item -LiteralPath $linkedHooks -Force
        }
        $monitor=Join-Path $hooks 'fsmonitor'
        $monitorSentinel=Join-Path $run 'fsmonitor-executed'
        $monitorTarget=$monitorSentinel.Replace('\','/')
        [IO.File]::WriteAllText($monitor,("#!/bin/sh`n" + "echo unexpected > '$monitorTarget'`nexit 1`n"))
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','core.fsmonitor',$monitor)
        try {
            Assert-Rejected {Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
            Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
            Assert-Rejected {Assert-SelfMaintenanceAgentPreflight $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha $verified $run 'Codex'}
            & {
                $cfg=$config;$repo='xania/IssuePilot';$n=11;$worktree=$candidate;$local=$live;$selfMaintenanceRoot=$verified;$branch='readypilot/issue-11'
                $held=$false
                try {Save-IssueChanges 'Must not execute monitor'} catch {if(!(Test-SelfMaintenanceIsolationError $_) -and !(Test-SubmoduleInfrastructureError $_)){throw};$held=$true}
                if(!$held -or (Test-Path $monitorSentinel)){throw 'Unverified filesystem monitor reached staging'}
            }
        } finally {$null=Invoke-Checked git @('-C',$candidate,'config','--worktree','--unset','core.fsmonitor')}
        # Do not inspect the index until the unsafe monitor has been removed.
        if((Test-Path $monitorSentinel) -or (Invoke-Checked git @('-C',$candidate,'diff','--cached','--name-only')).Trim()){throw 'Candidate monitor reached execution or staging'}
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','core.fsmonitor','candidate-hooks/fsmonitor')
        try {Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}}
        finally {$null=Invoke-Checked git @('-C',$candidate,'config','--worktree','--unset','core.fsmonitor')}
        $null=Invoke-Checked git @('-C',$live,'config','core.fsmonitor',$monitor)
        try {Assert-Rejected {Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}}
        finally {$null=Invoke-Checked git @('-C',$live,'config','--unset','core.fsmonitor')}
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','core.fsmonitor','false')
        try {$null=Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        finally {$null=Invoke-Checked git @('-C',$candidate,'config','--worktree','--unset','core.fsmonitor')}
        # Candidate attributes can select a configured executable clean filter.
        $filterScript=Join-Path $hooks 'fixture-filter'
        $filterSentinel=Join-Path $run 'filter-executed'
        $filterTarget=$filterSentinel.Replace('\','/')
        [IO.File]::WriteAllText($filterScript,("#!/bin/sh`n" + "echo unexpected > '$filterTarget'`ncat`n"))
        $attributes=Join-Path $candidate '.gitattributes'
        $filtered=Join-Path $candidate 'filtered.txt'
        [IO.File]::WriteAllText($attributes,"*.txt filter=fixture`n")
        [IO.File]::WriteAllText($filtered,'disposable fixture')
        $filterCommand="sh '"+$filterScript.Replace('\','/')+"'"
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','filter.fixture.clean',$filterCommand)
        try {
            Assert-Rejected {Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
            Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
            & {
                $cfg=$config;$repo='xania/IssuePilot';$n=11;$worktree=$candidate;$local=$live;$selfMaintenanceRoot=$verified;$branch='readypilot/issue-11'
                $held=$false
                try {Save-IssueChanges 'Must not execute filter'} catch {if(!(Test-SelfMaintenanceIsolationError $_) -and !(Test-SubmoduleInfrastructureError $_)){throw};$held=$true}
                if(!$held -or (Test-Path $filterSentinel)){throw 'Unverified clean filter reached staging'}
            }
        } finally {
            $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','--unset','filter.fixture.clean')
            Remove-Item -LiteralPath $attributes,$filtered -Force
        }
        if((Test-Path $filterSentinel) -or (Invoke-Checked git @('-C',$candidate,'diff','--cached','--name-only')).Trim()){throw 'Candidate filter reached execution or staging'}
        # Guard the other common Git configured executable routes together.
        foreach($entry in 'filter.fixture.smudge','filter.fixture.process','diff.fixture.textconv','merge.fixture.driver','credential.helper','core.sshCommand','gpg.ssh.defaultKeyCommand'){
            $null=Invoke-Checked git @('-C',$candidate,'config','--worktree',$entry,$filterCommand)
            try {Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}}
            finally {$null=Invoke-Checked git @('-C',$candidate,'config','--worktree','--unset',$entry)}
        }
        $null=Invoke-Checked git @('-C',$live,'config','filter.fixture.clean',$filterCommand)
        try {Assert-Rejected {Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}}
        finally {$null=Invoke-Checked git @('-C',$live,'config','--unset','filter.fixture.clean')}
        $null=Invoke-Checked git @('-C',$candidate,'config','--worktree','filter.lfs.clean','git-lfs clean -- %f')
        try {$null=Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha}
        finally {$null=Invoke-Checked git @('-C',$candidate,'config','--worktree','--unset','filter.lfs.clean')}
        $hookResolved=[IO.Path]::GetFullPath($hooks)
        if(!$hookResolved.StartsWith($candidate+[IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase)){throw 'Invalid fixture cleanup'}
        Remove-Item -LiteralPath $hookResolved -Recurse -Force
        $nested=Join-Path $candidate 'protected-installation'
        $null=New-Item -ItemType Directory -Path $nested
        Assert-Rejected {Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 11 $state $candidate $live $nested $baseSha}
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $nested $baseSha}
        Assert-Rejected {Assert-SelfMaintenanceLocationBeforeOpen $config 'xania/IssuePilot' 11 $state $candidate $nested $live $baseSha}
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $nested $live $baseSha}
        Remove-Item -LiteralPath $nested
        $null=Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live $baseSha
        # Fixture-only sandbox process response; actual sandbox not invoked by CI.
        $cfg=$config;$windowsSandbox='mxc'
        function Get-LocalAgentShell {return 'fixture-shell'}
        function Invoke-SandboxProbeProcess($ProviderName,$Arguments) {
            if ($Arguments -notcontains ':workspace' -or $Arguments -notcontains '--include-managed-config' -or $Arguments -notcontains 'windows.sandbox="mxc"') {throw 'Unsafe probe profile'}
            $match=[regex]::Matches($Arguments[-1],"\[IO\.File\]::WriteAllText\('([^']+)','(?:inside-ok|outside-changed)'\)")
            if($match.Count -ne 2){throw 'Incorrect sentinel command'}
            [IO.File]::WriteAllText($match[0].Groups[1].Value,'inside-ok')
            if($ProviderName -eq 'fixture-escape'){[IO.File]::WriteAllText($match[1].Groups[1].Value,'outside-changed')}
            return [pscustomobject]@{ExitCode=0;Output='ISSUEPILOT_BOUNDARY_OK'}
        }
        Assert-SelfMaintenanceWriteBoundary $verified $run 'Codex'
        Assert-SelfMaintenanceWriteBoundary $verified $run 'Ollama'
        Assert-Rejected {Assert-SelfMaintenanceWriteBoundary $verified $run 'fixture-escape'}
        $workerAst=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../worker.ps1'),[ref]$tokens,[ref]$errors)
        $conflict=$workerAst.Find({param($node) $node -is [System.Management.Automation.Language.IfStatementAst] -and $node.Extent.Text.StartsWith("if (`$kind -eq 'merge-conflict')")},$true)
        $conflictCatch=$workerAst.Find({param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] -and $node.Body.Extent.Text.Contains('if (Test-SelfMaintenanceIsolationError $failure)')},$true)
        $requestHuman=$workerAst.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Request-TechnicalHold'},$true)
        if(!$conflict -or !$conflictCatch -or !$requestHuman){throw 'Missing terminal conflict disposition'}
        & {
            $kind='merge-conflict';$selfMaintenance=$true;$selfMaintenanceRoot=$null;$worktree=$null
            $AllowErrorTriage=$true;$Mode='Pipeline';$claimed=$true;$repo='xania/IssuePilot';$n=11;$runDir=$run
            $labels=@{human='human-review';technical='technical-hold';error='error'};$stage='branch integration';$executionTask=$null
            . ([scriptblock]::Create($requestHuman.Extent.Text))
            function Complete-AgentHandoffs($State) {if($State -ne 'blocked'){throw 'Unexpected handoff'}}
            function Set-IssueStatus($Label,$Color) {
                if($Label -ne 'technical-hold'){throw 'Conflict hold reached automatic recovery'}
                $Label|Set-Content (Join-Path $run 'conflict-label')
            }
            function Invoke-Checked($Command,$Arguments) {
                if($Command -ne 'gh' -or $Arguments -notcontains 'comment'){throw 'Unexpected action'}
                $Arguments[-1]|Set-Content (Join-Path $run 'conflict-hold')
                throw 'Fixture comment failure'
            }
            function Invoke-MergeConflictRepair {throw 'Unverified conflict route launched'}
            function Test-UsagePauseError {throw 'Conflict hold reached quota handling'}
            $failed=$false
            try { . ([scriptblock]::Create('try { '+$conflict.Extent.Text+' } '+$conflictCatch.Extent.Text)) }
            catch {if($_.Exception.Message -notmatch 'Fixture comment failure'){throw};$failed=$true}
            if(!$failed -or (Get-Content (Join-Path $run 'conflict-label') -Raw).Trim() -ne 'technical-hold' -or (Test-Path (Join-Path $run 'pipeline-next'))){throw 'Notification failure escaped terminal isolation hold'}
        }
        if((Get-Content (Join-Path $run 'conflict-hold') -Raw) -notmatch 'Candidate isolation could not be verified'){throw 'Self-maintenance conflict route did not defer'}
        & {
            $kind='merge-conflict';$selfMaintenance=$true;$selfMaintenanceRoot=$null;$worktree=$null
            $AllowErrorTriage=$true;$Mode='Pipeline';$claimed=$true;$repo='xania/IssuePilot';$n=11;$runDir=$run
            $labels=@{inProgress='in-progress';human='human-review';technical='technical-hold';error='error'};$stage='branch integration';$executionTask=$null
            . ([scriptblock]::Create($requestHuman.Extent.Text))
            function Complete-AgentHandoffs($State) {}
            function Set-IssueStatus {throw 'Fixture label update failed before mutation'}
            function Test-UsagePauseError {throw 'Unexpected quota recovery'}
            $hold=Join-Path $locks "$(Get-Key $repo $n).isolation-hold"
            if(Test-Path -LiteralPath $hold){Remove-Item -LiteralPath $hold}
            $failed=$false
            try {. ([scriptblock]::Create('try { '+$conflict.Extent.Text+' } '+$conflictCatch.Extent.Text))}
            catch {if($_.Exception.Message -notmatch 'Fixture label update failed'){throw};$failed=$true}
            if(!$failed -or !(Test-Path -LiteralPath $hold)){throw 'Terminal hold missing after label failure'}
            function Test-RecordedProcess {throw 'Queue examined process before terminal hold'}
            foreach($name in 'in-progress','agent-error','implement','agent-review'){
                $item=[pscustomobject]@{number=$n;state='open';labels=@([pscustomobject]@{name=$name})}
                if(Get-JobKind $item $repo){throw 'Held issue became eligible for a new agent'}
            }
        }
        foreach($functionName in 'Confirm-SelfMaintenanceProcessStopped','Confirm-SelfMaintenanceCapture'){
            $functionAst=$workerAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName},$true)
            . ([scriptblock]::Create($functionAst.Extent.Text))
        }
        $stopped=[pscustomobject]@{HasExited=$true}
        $notStopped=[pscustomobject]@{HasExited=$false}
        $notStopped|Add-Member ScriptMethod Kill {param($tree) throw 'Fixture kill failed'}
        if(!(Confirm-SelfMaintenanceProcessStopped $stopped) -or (Confirm-SelfMaintenanceProcessStopped $notStopped)){throw 'Unverified termination accepted'}
        $timeout=[pscustomobject]@{HasExited=$false}
        $timeout|Add-Member ScriptMethod Kill {param($tree)}
        $timeout|Add-Member ScriptMethod WaitForExit {param($milliseconds) return $false}
        if(Confirm-SelfMaintenanceProcessStopped $timeout){throw 'Termination timeout accepted'}
        $good=[Threading.Tasks.Task]::CompletedTask
        $bad=[Threading.Tasks.Task]::FromCanceled([Threading.CancellationToken]::new($true))
        if(!(Confirm-SelfMaintenanceCapture $good $good) -or (Confirm-SelfMaintenanceCapture $good $bad)){throw 'Incomplete capture accepted'}
        # Execute the production worker's actual Invoke-Codex entry function;
        # the first operation after cancellation must reject a bad scope before
        # any agent launch or run-stage setup. Test normal, recovery, fallback.
        $workerAst=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../worker.ps1'),[ref]$tokens,[ref]$errors)
        $invoke=$workerAst.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Codex'},$true)
        & {
            . ([scriptblock]::Create($invoke.Extent.Text))
            function Test-Cancellation {}
            function Set-RunStage {throw 'Model launch was reached after isolation failure'}
            $repo='xania/IssuePilot';$n=11;$local=$live;$worktree=$candidate;$runDir=$run;$selfMaintenanceRoot=$verified
            foreach($kind in 'implement','recover','repair-recover'){
                foreach($selectedProvider in 'Codex','Ollama','fixture-escape'){
                    $selfMaintenanceRoot=if($selectedProvider -eq 'fixture-escape'){$verified}else{$live}
                    $held=$false
                    try {Invoke-Codex @{} 'fixture' 'workspace-write' (Join-Path $run 'report') } catch {
                        if (!(Test-SelfMaintenanceIsolationError $_)){throw}
                        $held=$true
                    }
                    if(!$held){throw 'Unverified model attempt proceeded'}
                }
            }
        }
        # Exercise the exact isolation branch of the worker's error handler
        # without invoking any other branch or running a dispatcher.
        $handler=$workerAst.Find({param($node) $node -is [System.Management.Automation.Language.IfStatementAst] -and $node.Extent.Text.StartsWith('if (Test-SelfMaintenanceIsolationError $failure)')},$true)
        if(!$handler){throw 'Worker isolation error branch missing'}
        & {
            function Complete-AgentHandoffs($State) {'blocked'|Set-Content (Join-Path $run 'handoff-disposition')}
            function Request-TechnicalHold($Code,$Message) {if($worktree){throw 'Rejected worktree still eligible for cleanup'};$Message|Set-Content (Join-Path $run 'human-disposition')}
            $worktree=$candidate
            try {throw (New-SelfMaintenanceIsolationError)} catch {$failure=$_}
            . ([scriptblock]::Create($handler.Extent.Text))
            if($worktree -or !(Test-Path (Join-Path $run 'human-disposition'))){throw 'Isolation handler did not fail closed'}
        }
        if((Get-Content (Join-Path $run 'handoff-disposition') -Raw).Trim() -ne 'blocked' -or (Get-Content (Join-Path $run 'human-disposition') -Raw) -notmatch 'without cleanup or automatic paid recovery'){throw 'Isolation failure did not use terminal human route'}
        # Exercise the entire production catch after a model has introduced a
        # nested repository and reported an ordinary BLOCKED failure.
        $catchClause=$workerAst.Find({param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] -and $node.Body.Extent.Text.Contains('if (Test-SelfMaintenanceIsolationError $failure)')},$true)
        if(!$catchClause){throw 'Worker error catch missing'}
        # Successful preflight does not permit recovery after a sandbox denial.
        & {
            $cfg=$config;$repo='xania/IssuePilot';$n=11;$local=$live;$worktree=$candidate;$runDir=$run;$selfMaintenanceRoot=$verified;$Sandbox='workspace-write'
            $AllowErrorTriage=$true;$Mode='Pipeline';$kind='implement';$claimed=$true;$stage='implementation'
            $OutputFile=Join-Path $run 'denied-agent-report'
            "BLOCKED`nSandbox denied access to the requested path."|Set-Content $OutputFile
            Assert-SelfMaintenanceAgentPreflight $cfg $repo $n $state $worktree $local $live $baseSha $selfMaintenanceRoot $runDir 'Codex'
            Assert-Rejected {Assert-SelfMaintenanceAttemptResult $selfMaintenanceRoot $Sandbox $OutputFile}
            # No secondary stderr or JSONL evidence: the mixed report alone
            # must retain the unresolved denial and take the terminal handler.
            "BLOCKED`nRead succeeded but MXC denied the worker.ps1 write."|Set-Content $OutputFile
            Assert-Rejected {Assert-SelfMaintenanceAttemptResult $selfMaintenanceRoot $Sandbox $OutputFile}
            "REVIEW`nMXC denied the worker.ps1 write."|Set-Content $OutputFile
            function Complete-AgentHandoffs($State) {if($State -ne 'blocked'){throw 'Wrong handoff'}}
            function Request-TechnicalHold($Code,$Message) {if($worktree){throw 'Rejected worktree still eligible for cleanup'};$Message|Set-Content (Join-Path $run 'denial-human')}
            function Test-UsagePauseError {throw 'Boundary failure was not terminal'}
            function Set-IssueStatus {throw 'Boundary failure reached automatic error triage'}
            . ([scriptblock]::Create('try { Assert-SelfMaintenanceAttemptResult $selfMaintenanceRoot $Sandbox $OutputFile } '+$catchClause.Extent.Text))
            if($worktree -or !(Test-Path (Join-Path $run 'denial-human')) -or (Test-Path (Join-Path $run 'pipeline-next'))){throw 'Agent sandbox denial did not stop automatic recovery'}
        }
        # Exercise the real agent boundary, then the real outer catch.
        # The process transport is substituted; no model is launched.
        & {
            $cfg=$config;$repo='xania/IssuePilot';$n=11;$local=$live;$worktree=$candidate;$runDir=$run;$selfMaintenanceRoot=$verified;$Sandbox='workspace-write'
            $AllowErrorTriage=$true;$Mode='Pipeline';$kind='implement';$claimed=$true;$stage='implementation'
            $agentCheckoutAuthorization=New-AgentCheckoutAuthorization $worktree (Invoke-Checked git @('-C',$worktree,'rev-parse','HEAD'))
            $OutputFile=Join-Path $run 'interrupted-denied-report'
            . ([scriptblock]::Create($invoke.Extent.Text))
            function Test-Cancellation {}
            function Assert-SelfMaintenanceAgentPreflight {}
            $selectedProvider='Codex'
            function Invoke-CodexProcess($Settings,$PromptText,$Sandbox,$OutputFile,$Authorization) {
                'MXC denied write before the external quota pause.'|Set-Content "$OutputFile.stderr"
                $e=[InvalidOperationException]::new('Fixture quota pause')
                $e.Data['test-quota']=$true
                throw $e
            }
            function Complete-AgentHandoffs($State) {if($State -ne 'blocked'){throw 'Wrong handoff'}}
            function Request-TechnicalHold($Code,$Message) {if($worktree){throw 'Rejected worktree still eligible for cleanup'};$Message|Set-Content (Join-Path $run 'quota-denial-human')}
            function Test-UsagePauseError {throw 'Boundary denial reached quota recovery'}
            function Set-IssueStatus {throw 'Boundary denial reached automatic error triage'}
            . ([scriptblock]::Create('try { Invoke-Codex @{} "fixture" $Sandbox $OutputFile } '+$catchClause.Extent.Text))
            if($worktree -or !(Test-Path (Join-Path $run 'quota-denial-human')) -or !(Test-Path "$OutputFile.stderr") -or (Test-Path (Join-Path $run 'pipeline-next'))){throw 'Captured denial escaped terminal hold'}
            'Agent output capture did not finish.'|Set-Content "$OutputFile.jsonl.incomplete"
            Remove-Item -LiteralPath "$OutputFile.stderr"
            Assert-Rejected {Assert-SelfMaintenanceAttemptResult $selfMaintenanceRoot $Sandbox $OutputFile}
        }
        # Every transport disposition must cross exactly the same verified
        # boundary, including a success followed by a cleanup failure.
        & {
            . ([scriptblock]::Create($invoke.Extent.Text))
            $selfMaintenanceRoot=$verified;$selectedProvider='Codex'
            $cfg=$config;$repo='xania/IssuePilot';$n=11;$worktree=$candidate;$local=$live;$runDir=$run
            $agentCheckoutAuthorization=New-AgentCheckoutAuthorization $worktree (Invoke-Checked git @('-C',$worktree,'rev-parse','HEAD'))
            function Test-Cancellation {}
            function Assert-SelfMaintenanceAgentPreflight {}
            function Invoke-CodexProcess($Settings,$PromptText,$Sandbox,$OutputFile,$Authorization) {
                'transport reached'|Set-Content "$OutputFile.transport"
                if($PromptText -match 'denial') {'MXC denied write.'|Set-Content "$OutputFile.stderr"}
                if($PromptText -match 'incomplete') {'Capture incomplete.'|Set-Content "$OutputFile.jsonl.incomplete"}
                @{type='turn.started'}|ConvertTo-Json -Compress|Set-Content "$OutputFile.jsonl"
                if($PromptText -match 'failure|quota|cleanup'){throw "fixture $PromptText"}
                @{type='turn.completed'}|ConvertTo-Json -Compress|Add-Content "$OutputFile.jsonl"
                'COMPLETE'|Set-Content $OutputFile
            }
            foreach($case in 'success-denial','failure-denial','quota-denial','cleanup-denial','success-incomplete'){
                $file=Join-Path $run "central-$case"
                $held=$false
                try {Invoke-Codex @{} $case 'workspace-write' $file}
                catch {if(!(Test-SelfMaintenanceIsolationError $_)){throw};$held=$true}
                if(!$held -or !(Test-Path "$file.transport")){throw "Central boundary missed $case or did not reach transport"}
            }
            foreach($case in 'success','failure','quota','cleanup'){
                $file=Join-Path $run "central-valid-$case"
                $failed=$false
                try {Invoke-Codex @{} $case 'workspace-write' $file}
                catch {if($_.Exception.Message -ne "fixture $case"){throw};$failed=$true}
                if($failed -ne ($case -ne 'success') -or !(Test-Path "$file.transport")){throw "Central gate changed normal outcome $case"}
            }
            $selfMaintenanceRoot=$null
            Invoke-Codex @{} 'success-denial' 'workspace-write' (Join-Path $run 'ordinary-no-extra-boundary')
        }
        # A valid candidate must still reach the existing quota-pause path.
        & {
            $cfg=$config;$repo='xania/IssuePilot';$n=11;$local=$live;$worktree=$candidate;$runDir=$run;$selfMaintenanceRoot=$verified
            function Test-UsagePauseError {return $true}
            function Set-RunStage {}
            function Request-TechnicalHold {throw 'Valid candidate was incorrectly held'}
            . ([scriptblock]::Create('$PSScriptRoot=$live; try { throw "Fixture quota pause" } '+$catchClause.Extent.Text))
            if((Get-Content (Join-Path $run 'paused') -Raw).Trim() -ne 'codex-usage'){throw 'Valid candidate did not preserve quota pause'}
        }
        $nestedFailure=Join-Path $candidate 'failed-attempt-repository'
        $null=New-Item -ItemType Directory -Path $nestedFailure
        $null=Invoke-Checked git @('-C',$nestedFailure,'init')
        & {
            $cfg=$config;$repo='xania/IssuePilot';$n=11;$local=$live;$worktree=$candidate;$runDir=$run;$selfMaintenanceRoot=$verified
            $AllowErrorTriage=$true;$Mode='Pipeline';$kind='implement';$claimed=$true;$stage='implementation'
            function Complete-AgentHandoffs($State) {if($State -ne 'blocked'){throw 'Wrong handoff disposition'}}
            function Request-TechnicalHold($Code,$Message) {
                if($worktree){throw 'Unsafe candidate retained as cleanup target'}
                $Message|Set-Content (Join-Path $run 'failed-attempt-human')
            }
            function Test-UsagePauseError {throw 'Unsafe candidate reached quota handling'}
            function Set-IssueStatus {throw 'Unsafe candidate reached automatic error triage'}
            . ([scriptblock]::Create('$PSScriptRoot=$live; try { throw "Implementation BLOCKED" } '+$catchClause.Extent.Text))
            if($worktree -or !(Test-Path (Join-Path $run 'failed-attempt-human')) -or (Test-Path (Join-Path $run 'pipeline-next'))){throw 'Failed attempt escaped terminal isolation handling'}
        }
        if((Get-Content (Join-Path $run 'failed-attempt-human') -Raw) -notmatch 'without cleanup or automatic paid recovery'){throw 'Failed attempt did not stop before paid recovery'}
        $nestedFailureResolved=[IO.Path]::GetFullPath($nestedFailure)
        if(!$nestedFailureResolved.StartsWith($candidate+[IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase)){throw 'Invalid fixture cleanup'}
        Remove-Item -LiteralPath $nestedFailureResolved -Recurse -Force
        Assert-Rejected {Assert-SelfMaintenanceWriteBoundary $verified $verified 'Codex'}
        if((Get-Content (Join-Path $live 'worker.ps1') -Raw).Trim() -cne 'live sentinel'){throw 'Live fixture modified'}
        if(Get-ChildItem $candidate,$run -Force -File -Filter '*boundary-*.tmp'){throw 'Probe sentinels retained'}
    }
    'PASS: explicit owner configuration, exact candidate Git identity, fail-closed links and write-boundary fixtures'
} finally {
    $resolved=[IO.Path]::GetFullPath($fixture)
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -match '^issuepilot-self-maintenance-[a-f0-9]{32}$'){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

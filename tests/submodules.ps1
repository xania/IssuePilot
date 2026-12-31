# Real Git fixture. Only this test enables the local transport.
param([string]$ResumeTree,[string]$ResumeBase,[string]$ResumeModule,[string]$ResumeLeaf)

$ErrorActionPreference='Stop'
$PSNativeCommandUseErrorActionPreference=$false
. "$PSScriptRoot/../native.ps1"
. "$PSScriptRoot/../workspace.ps1"
. "$PSScriptRoot/../merge-conflict.ps1"
$env:GIT_AUTHOR_NAME=$env:GIT_COMMITTER_NAME='Fixture'
$env:GIT_AUTHOR_EMAIL=$env:GIT_COMMITTER_EMAIL='fixture@example.invalid'
function Invoke-Checked([string]$File,[string[]]$Arguments) {
    $result=Invoke-NativeCaptured $File $Arguments
    if ($result.exitCode) {
        throw "Fixture Git command failed ($($Arguments -join ' ')): $(Get-Content -LiteralPath $script:LogFile -Tail 8)"
    }
    return $result.output
}

# Raw fixture Git is intentionally unrestricted for positive-control hooks.
function G([string[]]$Arguments) {
    $result=@(& git @Arguments 2>> $script:LogFile)
    if ($LASTEXITCODE) {throw "Fixture Git command failed ($($Arguments -join ' '))"}
    return ($result -join [Environment]::NewLine)
}
function Test-Cancellation {}
function Assert-SubmoduleCommitSources($Tree,$Head,$Config) {
    $null=@(Get-CommitSubmoduleSources $Tree $Head -ApprovedUrls @($Config.fixtureUrls) -LocalFixture)
}
function Prepare-WorktreeSubmodules($Tree,$Config,$ExpectedHead,[switch]$VerifyOnly) {
    Assert-GuardedCheckoutPopulation $Tree
    Update-PinnedSubmodules $Tree @($Config.fixtureUrls) $ExpectedHead -LocalFixture -VerifyOnly:$VerifyOnly
    Update-PinnedSubmodules $Tree @($Config.fixtureUrls) $ExpectedHead -LocalFixture -VerifyOnly -LocalRecheck
}
function Assert-Pin($Tree,$Head,$Pin,$Sources) {
    Update-PinnedSubmodules $Tree $Sources $Head -LocalFixture -VerifyOnly
    if ((G @('-C',"$Tree/modules/vendor",'rev-parse','HEAD')) -cne $Pin) { throw 'Incorrect submodule pin.' }
}

$resolve={ throw 'Clean base integration launched a model.' }
if ($ResumeTree) {
    $script:LogFile=Join-Path (Split-Path -Parent $ResumeTree) 'restart.log'
    $policy=[pscustomobject]@{fixtureUrls=@($ResumeModule,$ResumeLeaf)}
    if (Merge-ImplementationBase $ResumeTree $ResumeBase {} $resolve $policy) { throw 'Restart created a second merge.' }
    return
}

$root=(New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-submodules-'+[guid]::NewGuid().ToString('N')))).FullName
$script:LogFile=Join-Path $root 'run.log'
try {
    $leaf=Join-Path $root 'leaf'
    $module=Join-Path $root 'module'
    $source=Join-Path $root 'source'
    $tree=Join-Path $root 'candidate'
    $verifier=Join-Path $root 'verifier'
    $failedTree=Join-Path $root 'failed-fetch'
    foreach ($path in @($leaf,$module,$source)) {
        $null=G @('init','-q','-b','main',$path)
        'initial' | Set-Content (Join-Path $path 'file.txt')
        $null=G @('-C',$path,'add','file.txt')
        $null=G @('-C',$path,'commit','-qm','initial')
    }
    $empty=G @('-C',$source,'rev-parse','HEAD')
    Update-PinnedSubmodules $source @() $empty -VerifyOnly
    $leafPin=G @('-C',$leaf,'rev-parse','HEAD')
    $null=G @('-C',$module,'-c','protocol.file.allow=always','submodule','add',$leaf,'nested')
    $null=G @('-C',$module,'commit','-qam','nested dependency')
    $oldPin=G @('-C',$module,'rev-parse','HEAD')
    $null=G @('-C',$source,'-c','protocol.file.allow=always','submodule','add',$module,'modules/vendor')
    $null=G @('-C',$source,'commit','-qm','first pin')
    $old=G @('-C',$source,'rev-parse','HEAD')
    $null=G @('-C',$source,'worktree','add','--detach',$tree,$old)
    $null=G @('-C',$source,'config','--remove-section','submodule.modules/vendor')

    # Windows PowerShell background jobs supply a remoting stdin pipe. The
    # production ls-files runner must close it and preserve NUL-separated pins.
    if($IsWindows){
        $job=Start-Job -ScriptBlock {
            param($scriptRoot,$target,$logPath)
            $ErrorActionPreference='Stop'
            $script:LogFile=$logPath
            . (Join-Path $scriptRoot 'submodules.ps1')
            Get-SubmodulePins @('-C',$target)
        } -ArgumentList (Split-Path -Parent $PSScriptRoot),$tree,(Join-Path $root 'background-index.log')
        try {
            if(!(Wait-Job -Job $job -Timeout 100)){Stop-Job -Job $job;throw 'Background gitlink inspection timed out'}
            $pins=@(Receive-Job -Job $job -ErrorAction Stop)
            if($job.State -ne 'Completed' -or $pins.Count -ne 1 -or $pins[0].Commit -cne $oldPin -or $pins[0].Path -cne 'modules/vendor'){throw 'Background Git index lost its pin'}
        } finally {Remove-Job -Job $job -Force}
    }
    $sources=@($module,$leaf)
    $configPolicy=[pscustomobject]@{fixtureUrls=$sources}
    $config=Get-Content (Join-Path $source '.git/config') -Raw
    # A candidate-controlled executable filter must stop before any child is
    # initialized; then verify that a configured post-checkout hook cannot run
    # during the trusted submodule operation. Use only disposable marker files.
    $sentinel=Join-Path $root 'unsafe-executed'
    $unsafe="sh -c 'touch $($sentinel.Replace('\','/'))'"
    $null=G @('-C',$tree,'config','filter.fixture.smudge',$unsafe)
    $blocked=$false
    try {Update-PinnedSubmodules $tree $sources $old -LocalFixture} catch {$blocked=$_.Exception.Message -like '*configuration could not be verified*'}
    if (!$blocked -or (Test-Path $sentinel) -or (Test-Path "$tree/modules/vendor/.git")) {throw 'Unsafe filter was not blocked before materialization.'}
    $null=G @('-C',$tree,'config','--remove-section','filter.fixture')
    $config=Get-Content (Join-Path $source '.git/config') -Raw
    $hooks=(New-Item -ItemType Directory -Path (Join-Path $root 'hooks')).FullName
    [IO.File]::WriteAllText((Join-Path $hooks 'post-checkout'),"#!/bin/sh`nprintf unsafe > '$($sentinel.Replace('\','/'))'`n")
    if (!$IsWindows) { & chmod +x (Join-Path $hooks 'post-checkout'); if ($LASTEXITCODE){throw 'Fixture chmod failed'} }
    # Scope the hook configuration to this process alone rather than changing
    # the owner's system/user config. Validate with a positive control first.
    $saved=@{}
    foreach($name in 'GIT_CONFIG_COUNT','GIT_CONFIG_KEY_0','GIT_CONFIG_VALUE_0'){$saved[$name]=[Environment]::GetEnvironmentVariable($name,'Process')}
    try {
        $env:GIT_CONFIG_COUNT='1'; $env:GIT_CONFIG_KEY_0='core.hooksPath'; $env:GIT_CONFIG_VALUE_0=$hooks
        $null=G @('-C',$source,'checkout','--detach',$old)
        if (!(Test-Path -LiteralPath $sentinel)){throw 'Positive-control checkout hook did not run.'}
        [IO.File]::Delete($sentinel)
        Update-PinnedSubmodules $tree $sources $old -LocalFixture
        if (Test-Path -LiteralPath $sentinel){throw 'Checkout hook ran during trusted submodule preparation.'}
        $guarded=Join-Path $root 'guarded'
        Open-GuardedDetachedWorktree $source $guarded $old $configPolicy
        Assert-Pin $guarded $old $oldPin $sources
        $verifiedRoots=@(Get-VerifiedSubmoduleRoots $guarded $old)
        if ($verifiedRoots.Count -ne 2) {throw 'Verified nested roots missing'}
        Assert-PlainCandidateTree $guarded -CandidateRoot -VerifiedSubmoduleRoots $verifiedRoots
        if (Test-Path -LiteralPath $sentinel){throw 'Checkout hook ran in central worktree operation.'}
        # A retry must use the previously authorized SHA, not observe a new one.
        $authorization=New-AgentCheckoutAuthorization $guarded $old
        Assert-AgentWorktreeSubmodules $guarded $configPolicy $authorization
        $null=G @('-C',$guarded,'branch','same-sha-ref',$old)
        $null=G @('-C',$guarded,'symbolic-ref','HEAD','refs/heads/same-sha-ref')
        $rejected=$false
        try {Assert-AgentWorktreeSubmodules $guarded $configPolicy $authorization} catch {$rejected=Test-SubmoduleInfrastructureError $_}
        if(!$rejected){throw 'Same-SHA symbolic HEAD change escaped authorization'}
        $null=G @('-C',$guarded,'update-ref','--no-deref','HEAD',$old)
        $reversePath=Join-Path (G @('-C',$guarded,'rev-parse','--absolute-git-dir')) 'gitdir'
        $savedReverse=[IO.File]::ReadAllBytes($reversePath)
        try {
            "$source/.git"|Set-Content -LiteralPath $reversePath
            $rejected=$false
            try {Assert-AgentWorktreeSubmodules $guarded $configPolicy $authorization} catch {$rejected=Test-SubmoduleInfrastructureError $_}
            if(!$rejected){throw 'Changed reverse registration escaped authorization'}
        } finally {[IO.File]::WriteAllBytes($reversePath,$savedReverse)}
        $null=G @('-C',$guarded,'update-ref','HEAD',$empty)
        $rejected=$false
        try {Assert-AgentWorktreeSubmodules $guarded $configPolicy $authorization} catch {$rejected=Test-SubmoduleInfrastructureError $_}
        if (!$rejected){throw 'Changed HEAD accepted on retry'}
        $null=G @('-C',$guarded,'update-ref','HEAD',$old)
        $mergePath=Join-Path (G @('-C',$guarded,'rev-parse','--absolute-git-dir')) 'MERGE_HEAD'
        try {
            $empty|Set-Content -LiteralPath $mergePath
            $rejected=$false
            try {Assert-AgentWorktreeSubmodules $guarded $configPolicy $authorization} catch {$rejected=Test-SubmoduleInfrastructureError $_}
            if (!$rejected){throw 'Unexpected merge allowed on ordinary retry'}
            $mergeAuthorization=New-AgentCheckoutAuthorization $guarded $old $empty
            Assert-AgentWorktreeSubmodules $guarded $configPolicy $mergeAuthorization
            foreach($bad in @("$empty`n$old", "$empty`ninvalid")) {
                $bad|Set-Content -LiteralPath $mergePath
                $rejected=$false
                try {Assert-AgentWorktreeSubmodules $guarded $configPolicy $mergeAuthorization} catch {$rejected=Test-SubmoduleInfrastructureError $_}
                if (!$rejected){throw 'Additional or malformed MERGE_HEAD parent escaped authorization'}
            }
            foreach($encoding in [Text.UTF8Encoding]::new($true),[Text.UnicodeEncoding]::new($false,$true)) {
                [IO.File]::WriteAllBytes($mergePath, [byte[]]($encoding.GetPreamble()+$encoding.GetBytes("$empty`n")))
                $rejected=$false
                try {Assert-AgentWorktreeSubmodules $guarded $configPolicy $mergeAuthorization} catch {$rejected=Test-SubmoduleInfrastructureError $_}
                if(!$rejected){throw 'BOM/UTF-16 merge record escaped authorization'}
            }
            $empty|Set-Content -LiteralPath $mergePath
            $null=G @('-C',$guarded,'update-index','--force-remove','modules/vendor')
            $rejected=$false
            try {Assert-AgentWorktreeSubmodules $guarded $configPolicy $mergeAuthorization} catch {$rejected=Test-SubmoduleInfrastructureError $_}
            if (!$rejected){throw 'Modified merge gitlink accepted on retry'}
            $null=G @('-C',$guarded,'update-index','--add','--cacheinfo',"160000,$oldPin,modules/vendor")
            '# changed'|Add-Content -LiteralPath "$guarded/.gitmodules"
            $null=G @('-C',$guarded,'add','.gitmodules')
            $rejected=$false
            try {Assert-AgentWorktreeSubmodules $guarded $configPolicy $mergeAuthorization} catch {$rejected=Test-SubmoduleInfrastructureError $_}
            if (!$rejected){throw 'Modified merge declaration accepted on retry'}
            $null=G @('-C',$guarded,'restore','--source=HEAD','--staged','--worktree','--','.gitmodules')
        } finally {if(Test-Path -LiteralPath $mergePath){[IO.File]::Delete($mergePath)}}
        # Guarded staging and commit must not run any candidate hooks.
        $commitMarker=Join-Path $root 'unsafe-commit-executed'
        [IO.File]::WriteAllText((Join-Path $hooks 'pre-commit'),"#!/bin/sh`nprintf unsafe > '$($commitMarker.Replace('\','/'))'`n")
        if(!$IsWindows){& chmod +x (Join-Path $hooks 'pre-commit'); if($LASTEXITCODE){throw 'Fixture chmod failed'}}
        'positive control'|Set-Content -LiteralPath "$guarded/guarded.txt"
        $null=G @('-C',$guarded,'add','guarded.txt')
        $null=G @('-C',$guarded,'commit','-qm','positive control')
        if (!(Test-Path -LiteralPath $commitMarker)){throw 'Positive control pre-commit hook did not run'}
        [IO.File]::Delete($commitMarker)
        'protected'|Set-Content -LiteralPath "$guarded/guarded.txt"
        $null=Invoke-GuardedCheckoutGit $guarded @('status','--porcelain')
        $null=Invoke-GuardedCheckoutGit $guarded @('add','guarded.txt')
        $null=Invoke-GuardedCheckoutGit $guarded @('commit','-qm','guarded commit')
        if (Test-Path -LiteralPath $commitMarker){throw 'Candidate hook ran during guarded commit'}
        # The complete detached Save-IssueChanges branch attachment must also
        # prevent reference-transaction hooks, not just checkout or commit.
        $refMarker=Join-Path $root 'unsafe-ref-transaction'
        [IO.File]::WriteAllText((Join-Path $hooks 'reference-transaction'),"#!/bin/sh`nprintf unsafe > '$($refMarker.Replace('\','/'))'`n")
        if(!$IsWindows){& chmod +x (Join-Path $hooks 'reference-transaction'); if($LASTEXITCODE){throw 'Fixture chmod failed'}}
        $null=G @('-C',$guarded,'branch','positive-control-ref','HEAD')
        if(!(Test-Path -LiteralPath $refMarker)){throw 'Positive-control reference-transaction hook did not run'}
        [IO.File]::Delete($refMarker)
        & {
            $worktree=$guarded;$local=$source;$baseSha=$old;$branch='fixture-safe-attachment';$selfMaintenanceRoot=$null
            'detached operation'|Set-Content -LiteralPath "$worktree/guarded.txt"
            Save-IssueChanges 'protected detached commit and branch'
            if((G @('-C',$worktree,'branch','--show-current')) -cne $branch){throw 'Guarded branch attachment failed'}
        }
        if(Test-Path -LiteralPath $refMarker){throw 'Candidate reference-transaction hook ran during protected attachment'}
        if(Test-Path -LiteralPath $commitMarker){throw 'Candidate pre-commit hook ran during protected attachment'}
        $filterMarker=Join-Path $root 'unsafe-clean-filter'
        'guarded.txt filter=fixture' | Set-Content -LiteralPath "$guarded/.gitattributes"
        $filter="sh -c 'printf unsafe > $($filterMarker.Replace('\','/')); cat'"
        $null=G @('-C',$guarded,'config','filter.fixture.clean',$filter)
        try {
            'filter positive control'|Set-Content -LiteralPath "$guarded/guarded.txt"
            $null=G @('-C',$guarded,'add','guarded.txt')
            if(!(Test-Path -LiteralPath $filterMarker)){throw 'Positive-control clean filter did not run'}
            [IO.File]::Delete($filterMarker)
            'protected staging'|Set-Content -LiteralPath "$guarded/guarded.txt"
            $held=$false
            try {Invoke-GuardedCheckoutGit $guarded @('add','guarded.txt')} catch {$held=Test-SubmoduleInfrastructureError $_}
            if(!$held -or (Test-Path -LiteralPath $filterMarker)){throw 'Unsafe filter was not blocked during staging'}
        } finally {$null=G @('-C',$guarded,'config','--remove-section','filter.fixture')}
        # Positive controls exercised two marker hooks; remove their own
        # scratch markers so later assertions cannot confuse them with guarded runs.
        foreach($m in $refMarker,$commitMarker){if(Test-Path -LiteralPath $m){[IO.File]::Delete($m)}}
        # Even on a case-insensitive filesystem a differently spelled retained
        # directory must never be exempted by an authorized lower-case gitlink.
        $caseRoot=(New-Item -ItemType Directory (Join-Path $root 'case-topology')).FullName
        $null=G @('init','-q',(Join-Path $caseRoot 'Vendor'))
        $rejected=$false
        try {Assert-SubmoduleTopology $caseRoot @([pscustomobject]@{Path='vendor'})} catch {$rejected=$true}
        if (!$rejected){throw 'Case-folded unregistered repository escaped topology check'}
    } finally {
        foreach($name in $saved.Keys){[Environment]::SetEnvironmentVariable($name,$saved[$name],'Process')}
        $null=G @('-C',$source,'switch','main')
    }
    Assert-Pin $tree $old $oldPin $sources
    if ((G @('-C',"$tree/modules/vendor/nested",'rev-parse','HEAD')) -cne $leafPin) { throw 'Wrong nested pin.' }
    if ((Get-Content (Join-Path $source '.git/config') -Raw) -cne $config) { throw 'Preparation changed shared Git configuration.' }
    'candidate edit' | Set-Content (Join-Path $tree 'candidate.txt')
    $null=G @('-C',$tree,'add','candidate.txt')
    $null=G @('-C',$tree,'commit','-qm','candidate edit')

    'base change' | Set-Content (Join-Path $module 'file.txt')
    $null=G @('-C',$module,'commit','-qam','new dependency commit')
    $newPin=G @('-C',$module,'rev-parse','HEAD')
    $null=G @('-C',$source,'update-index','--cacheinfo',"160000,$newPin,modules/vendor")
    $null=G @('-C',$source,'commit','-qm','change pin on base')
    $base=G @('-C',$source,'rev-parse','HEAD')
    $integrationTree=$tree
    $verifyTransition={
        param([switch]$StructuralOnly,[string[]]$VerifiedSubmoduleRoots)
        Assert-SelfMaintenanceTree $integrationTree $configPolicy -StructuralOnly:$StructuralOnly -VerifiedSubmoduleRoots $VerifiedSubmoduleRoots
    }
    if (!(Merge-ImplementationBase $tree $base $verifyTransition $resolve $configPolicy)) { throw 'Base was not integrated.' }
    $fastForward=Join-Path $root 'fast-forward'
    Open-GuardedDetachedWorktree $source $fastForward $old $configPolicy
    $integrationTree=$fastForward
    if (!(Merge-ImplementationBase $fastForward $base $verifyTransition $resolve $configPolicy)) {throw 'Self-maintenance fast-forward failed'}
    Assert-Pin $fastForward $base $newPin $sources
    $integrated=G @('-C',$tree,'rev-parse','HEAD')
    Assert-Pin $tree $integrated $newPin $sources
    & pwsh -NoProfile -NonInteractive -File $PSCommandPath -ResumeTree $tree -ResumeBase $base -ResumeModule $module -ResumeLeaf $leaf
    if ($LASTEXITCODE) { throw 'Fresh process could not resume integration.' }
    Assert-Pin $tree $integrated $newPin $sources

    $null=G @('-C',"$tree/modules/vendor",'checkout','--detach',$oldPin)
    $file=Join-Path $tree 'modules/vendor/file.txt'
    'retain me' | Set-Content $file
    $failed=$false
    try { Update-PinnedSubmodules $tree $sources $integrated -LocalFixture } catch { $failed=$_.Exception.Message -like '*Retained dirty*' }
    if (!$failed -or (Get-Content $file) -cne 'retain me' -or
        (G @('-C',"$tree/modules/vendor",'rev-parse','HEAD')) -cne $oldPin) { throw 'Dirty module was not preserved.' }

    $null=G @('-C',$source,'worktree','add','--detach',$verifier,$integrated)
    Update-PinnedSubmodules $verifier $sources $integrated -LocalFixture
    Assert-Pin $verifier $integrated $newPin $sources

    $null=G @('-C',$source,'worktree','add','--detach',$failedTree,$base)
    $failed=$false
    try { Update-PinnedSubmodules $failedTree @($leaf) $base -LocalFixture } catch { $failed=$_.Exception.Message -like '*requires repository-specific approval*' }
    if (!$failed -or (Test-Path "$failedTree/modules/vendor/.git")) { throw 'Unapproved source was fetched.' }

    # A staged deletion must not hide a committed, populated module.
    $null=G @('-C',$verifier,'rm','--cached','--','modules/vendor')
    $blocked=$false
    try {Update-PinnedSubmodules $verifier $sources $integrated -LocalFixture -VerifyOnly} catch {$blocked=$_.Exception.Message -like '*differs from the committed candidate*'}
    if (!$blocked -or !(Test-Path "$verifier/modules/vendor/.git")) {throw 'Staged gitlink removal hid retained module.'}
    # Detached arbitrary or obsolete module metadata must be rejected even if
    # there are no current gitlinks at all. Do not clean it up on failure.
    $obsolete=Join-Path $root 'obsolete'
    $null=G @('-C',$source,'worktree','add','--detach',$obsolete,$empty)
    $nestedPath=Join-Path $obsolete 'obsolete-module'
    $null=G @('init','-q',$nestedPath)
    $blocked=$false
    try {Update-PinnedSubmodules $obsolete $sources $empty -LocalFixture -VerifyOnly} catch {$blocked=$_.Exception.Message -like '*Unregistered*'}
    if (!$blocked -or !(Test-Path "$nestedPath/.git")) {throw 'Obsolete nested module checkout was missed or destroyed.'}
    Move-Item -LiteralPath $module -Destination (Join-Path $root 'offline')
    $failed=$false
    try { Update-PinnedSubmodules $failedTree $sources $base -LocalFixture } catch { $failed=$_.Exception.Message -cmatch '^Submodule pin [a-f0-9]{40}: Verified submodule update failed; retain candidate\.$' }
    if (!$failed -or (G @('-C',$failedTree,'rev-parse','HEAD')) -cne $base) { throw 'Fetch failure did not preserve candidate identity.' }
    'PASS: pinned nested setup, changed base, restart, no-op, retained dirt and blocked fetch using local Git'
} finally {
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    $resolved=[IO.Path]::GetFullPath($root)
    if ($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved) -match '^issuepilot-submodules-[a-f0-9]{32}$') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}

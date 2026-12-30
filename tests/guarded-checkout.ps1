# Real disposable Git repositories; only the remote provenance response is mocked.
$ErrorActionPreference='Stop'
$PSNativeCommandUseErrorActionPreference=$false
. "$PSScriptRoot/../native.ps1"
. "$PSScriptRoot/../workspace.ps1"
. "$PSScriptRoot/../merge-conflict.ps1"
$ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../common.ps1",[ref]$null,[ref]$null)
$def=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Checked'},$true)
. ([scriptblock]::Create($def.Extent.Text))
$env:GIT_AUTHOR_NAME=$env:GIT_COMMITTER_NAME='Fixture'
$env:GIT_AUTHOR_EMAIL=$env:GIT_COMMITTER_EMAIL='fixture@example.invalid'
$root=(New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-guarded-boundary-'+[guid]::NewGuid().ToString('N')))).FullName
$script:LogFile=Join-Path $root 'run.log'
function G([string[]]$Arguments) {
    $result=@(& git @Arguments 2>> $script:LogFile)
    if($LASTEXITCODE){throw "Git fixture operation failed: $($Arguments -join ' ')"}
    return ($result -join [Environment]::NewLine)
}
function Test-Cancellation {}
try {
    $dep=Join-Path $root 'dependency'
    $source=Join-Path $root 'source'
    $null=G @('init','-q','-b','main',$dep)
    'dependency file'|Set-Content -LiteralPath "$dep/file.txt"
    'file.txt filter=fixture'|Set-Content -LiteralPath "$dep/.gitattributes"
    $null=G @('-C',$dep,'add','file.txt','.gitattributes')
    $null=G @('-C',$dep,'commit','-qm','first')
    $first=G @('-C',$dep,'rev-parse','HEAD')
    $null=G @('-C',$dep,'commit','-qm','second','--allow-empty')
    $second=G @('-C',$dep,'rev-parse','HEAD')
    $null=G @('init','-q','-b','main',$source)
    $null=G @('-C',$source,'-c','protocol.file.allow=always','submodule','add',$dep,'dep')
    $url='https://github.com/fixture/dependency.git'
    $null=G @('-C',$source,'config','-f','.gitmodules','submodule.dep.url',$url)
    $null=G @('-C',$source,'add','.gitmodules')
    $null=G @('-C',$source,'commit','-qm','pinned dependency')
    $head=G @('-C',$source,'rev-parse','HEAD')
    $child=Join-Path $source 'dep'
    $null=G @('-C',$child,'remote','set-url','origin',$url)
    $cfg=[pscustomobject]@{submoduleOwner=[pscustomobject]@{login='fixture';id=123}}
    # Immutable parent proof must reject a foreign source before any checkout.
    $foreign=Join-Path $root 'foreign'
    $null=G @('init','-q','-b','main',$foreign)
    'must not be materialized'|Set-Content -LiteralPath "$foreign/marker.txt"
    $null=G @('-C',$foreign,'config','-f','.gitmodules','submodule.dep.path','dep')
    $null=G @('-C',$foreign,'config','-f','.gitmodules','submodule.dep.url','https://github.com/foreign/dependency.git')
    $null=G @('-C',$foreign,'add','marker.txt','.gitmodules')
    $null=G @('-C',$foreign,'update-index','--add','--cacheinfo',"160000,$second,dep")
    $null=G @('-C',$foreign,'commit','-qm','foreign source')
    $foreignHead=G @('-C',$foreign,'rev-parse','HEAD')
    $bad=Join-Path $root 'foreign-candidate'
    $held=$false
    try {New-GuardedWorktree $foreign $bad $foreignHead $cfg @('--detach',$bad,$foreignHead)}catch{
        $held=Test-SubmoduleInfrastructureError $_
        $public=Get-SubmodulePublicReason $_ 'fixture/project' 'readypilot/issue-27'
        if($public -notlike "*fixture/project*readypilot/issue-27*$second*" -or $public -match 'https://|foreign/dependency'){throw 'Public hold context missing or unsafe'}
    }
    if(!$held -or (Test-Path -LiteralPath $bad)){throw 'Foreign source was not rejected before worktree registration'}
    # A pinned child may change during verification adapter resolution. The
    # saved checkout authorization must stop the actual process before launch.
    if($IsWindows){
        & {
            . "$PSScriptRoot/../verification.ps1"
            $cfg=[pscustomobject]@{submoduleOwner=$cfg.submoduleOwner;codex=[pscustomobject]@{profile=''}}
            $state=[pscustomobject]@{Launched=$false}
            $selectedProvider='Codex'
            function Get-ConfiguredWindowsSandbox {return 'mxc'}
            function Get-WindowsSandboxArguments {return @()}
            function Get-LocalAgentShell {return 'pwsh'}
            function Get-VerifiedSubmoduleSnapshot($Url,$Pin,$Owner){
                return [pscustomobject]@{Base=$second;Default='main';Repository='fixture/dependency';RepositoryId=123}
            }
            function Assert-TrustedVerificationScript {
                $null=G @('-C',$child,'update-ref','--no-deref','HEAD',$first)
                return 'unused.ps1'
            }
            function Invoke-SandboxProbeProcess {$state.Launched=$true;throw 'Unexpected launch'}
            $held=$false
            try {$null=Invoke-RepositoryVerification ([pscustomobject]@{}) $source $head $head} catch {$held=Test-SubmoduleInfrastructureError $_}
            if(!$held -or $state.Launched){throw 'Changed submodule reached verifier'}
            $null=G @('-C',$child,'update-ref','--no-deref','HEAD',$second)
        }
    }
    # An unchanged pin with changing trusted metadata is held with its
    # exact pin and a sanitized, actionable reason, also at handover.
    & {
        $state=[pscustomobject]@{Calls=0}
        function Get-VerifiedSubmoduleSnapshot($Url,$Pin,$Owner){
            $state.Calls++
            return [pscustomobject]@{Base=if($state.Calls -eq 3){$first}else{$second};Default='main';Repository='fixture/dependency';RepositoryId=123}
        }
        $held=$false
        try {Prepare-WorktreeSubmodules $source $cfg $head -VerifyOnly} catch {
            $held=Test-SubmoduleInfrastructureError $_
            $public=Get-SubmodulePublicReason $_ 'fixture/project' 'readypilot/issue-27'
            if($public -notlike "*$second*Submodule authorization changed before handover.*"){throw 'Pin race diagnostic missing'}
        }
        if(!$held){throw 'Changed trusted snapshot accepted'}
    }
    # Change the actual child HEAD after its final remote authorization lookup.
    # Local working files remain identical because the two commits share a tree.
    & {
        $state=[pscustomobject]@{Calls=0}
        function Assert-RemoteSubmoduleChildren($Snapshot,$Owner) {}
        function Get-VerifiedSubmoduleSnapshot($Url,$Pin,$Owner) {
            if($Url -cne $url -or $Pin -cne $second){throw 'Unexpected provenance request'}
            $state.Calls++
            if($state.Calls -eq 3){$null=G @('-C',$child,'update-ref','HEAD',$first)}
            return [pscustomobject]@{Base=$second;Default='main';Repository='fixture/dependency';RepositoryId=123}
        }
        $held=$false
        try {Prepare-WorktreeSubmodules $source $cfg $head -VerifyOnly} catch {$held=Test-SubmoduleInfrastructureError $_}
        if(!$held -or $state.Calls -ne 3 -or (G @('-C',$child,'rev-parse','HEAD')) -cne $first){
            throw 'Final local verification did not reject a changed child at the end of remote authorization'
        }
    }
    $null=G @('-C',$child,'update-ref','HEAD',$second)
    # Preserve the recursive symbolic checkout identity even if SHA is unchanged.
    $null=G @('-C',$child,'update-ref','refs/heads/replacement-same',$second)
    & {
        $state=[pscustomobject]@{Calls=0}
        function Assert-RemoteSubmoduleChildren($Snapshot,$Owner) {}
        function Get-VerifiedSubmoduleSnapshot($Url,$Pin,$Owner) {
            if(++$state.Calls -eq 3){$null=G @('-C',$child,'symbolic-ref','HEAD','refs/heads/replacement-same')}
            return [pscustomobject]@{Base=$second;Default='main';Repository='fixture/dependency';RepositoryId=123}
        }
        $held=$false
        try {Prepare-WorktreeSubmodules $source $cfg $head -VerifyOnly} catch {$held=Test-SubmoduleInfrastructureError $_}
        if(!$held -or $state.Calls -ne 3 -or (G @('-C',$child,'rev-parse','HEAD')) -cne $second){throw 'Same-SHA symbolic child replacement was accepted'}
    }
    $null=G @('-C',$child,'update-ref','--no-deref','HEAD',$second)
    # The saved authorization also holds across provider-capacity waits and
    # the last publication advertisement, with no new remote branch created.
    $authorization=New-AgentCheckoutAuthorization $source $head
    $remote=Join-Path $root 'publication.git'
    $null=G @('clone','-q','--bare',$source,$remote)
    $null=G @('-C',$source,'remote','add','origin',$remote)
    $savedGuard=(Get-Command Invoke-GuardedCheckoutGit -CommandType Function).ScriptBlock
    & {
        $state=[pscustomobject]@{Injected=$false}
        function Invoke-GuardedCheckoutGit([string]$Path,[string[]]$Arguments,[switch]$Capture) {
            $result=& $savedGuard $Path $Arguments -Capture:$Capture
            if($Arguments -ccontains 'ls-remote'){
                $state.Injected=$true
                $null=G @('-C',$child,'symbolic-ref','HEAD','refs/heads/replacement-same')
            }
            return $result
        }
        $held=$false
        try {Publish-VerifiedImplementation $source 'fixture-unpublished' '' $head 'main' $head $cfg $authorization} catch {$held=Test-SubmoduleInfrastructureError $_}
        if(!$held -or !$state.Injected -or (G @('-C',$remote,'for-each-ref','--format=%(objectname)','refs/heads/fixture-unpublished'))){throw 'Final publication accepted a replacement submodule'}
    }
    $null=G @('-C',$child,'update-ref','--no-deref','HEAD',$second)

    # The second metadata read must not allow the live index to choose a
    # different commit. Give the child an older authorized-looking checkout,
    # add a distinct third pin available locally, and mutate the parent index.
    $null=G @('-C',$dep,'commit','-qm','third','--allow-empty')
    $third=G @('-C',$dep,'rev-parse','HEAD')
    $null=G @('-C',$child,'fetch','--no-tags',$dep,$third)
    $null=G @('-C',$child,'update-ref','HEAD',$first)
    & {
        $state=[pscustomobject]@{Calls=0}
        function Assert-RemoteSubmoduleChildren($Snapshot,$Owner) {}
        function Get-VerifiedSubmoduleSnapshot($Url,$Pin,$Owner) {
            if($Url -cne $url -or $Pin -cne $second){throw 'Unexpected authorization'}
            if(++$state.Calls -eq 2){$null=G @('-C',$source,'update-index','--cacheinfo',"160000,$third,dep")}
            return [pscustomobject]@{Base=$second;Default='main';Repository='fixture/dependency';RepositoryId=123}
        }
        $held=$false
        try {Prepare-WorktreeSubmodules $source $cfg $head} catch {$held=Test-SubmoduleInfrastructureError $_}
        if(!$held -or $state.Calls -ne 2 -or (G @('-C',$child,'rev-parse','HEAD')) -cne $first){
            throw 'Unauthorized pin was materialized or the checkout was not held'
        }
    }
    $null=G @('-C',$source,'update-index','--cacheinfo',"160000,$second,dep")
    $null=G @('-C',$child,'update-ref','HEAD',$second)
    $pending=Get-GuardedPopulationMarker $source
    & {
        $state=[pscustomobject]@{Calls=0}
        function Assert-RemoteSubmoduleChildren($Snapshot,$Owner) {}
        function Get-VerifiedSubmoduleSnapshot($Url,$Pin,$Owner) {
            if(++$state.Calls -eq 3){'incomplete'|Set-Content -LiteralPath $pending}
            return [pscustomobject]@{Base=$second;Default='main';Repository='fixture/dependency';RepositoryId=123}
        }
        $held=$false
        try {Assert-AgentWorktreeSubmodules $source $cfg (New-AgentCheckoutAuthorization $source $head)} catch {$held=Test-SubmoduleInfrastructureError $_}
        if(!$held -or $state.Calls -ne 3 -or !(Test-Path -LiteralPath $pending)){
            throw 'A late pending population marker was not held'
        }
    }
    [IO.File]::Delete($pending)
    # A pending marker on a retained child must block an otherwise advancing pin.
    $null=G @('-C',$child,'update-ref','HEAD',$first)
    $childPending=Get-GuardedPopulationMarker $child
    'incomplete'|Set-Content -LiteralPath $childPending
    & {
        function Assert-RemoteSubmoduleChildren($Snapshot,$Owner) {}
        function Get-VerifiedSubmoduleSnapshot($Url,$Pin,$Owner) {
            return [pscustomobject]@{Base=$second;Default='main';Repository='fixture/dependency';RepositoryId=123}
        }
        $held=$false
        try {Prepare-WorktreeSubmodules $source $cfg $head} catch {$held=Test-SubmoduleInfrastructureError $_}
        if(!$held -or (G @('-C',$child,'rev-parse','HEAD')) -cne $first -or !(Test-Path -LiteralPath $childPending)){
            throw 'Pending child population was not retained'
        }
    }
    [IO.File]::Delete($childPending)
    $null=G @('-C',$child,'update-ref','HEAD',$second)
    # An origin must be rejected without logging a credential-shaped sentinel.
    $secret='fixture-origin-secret-'+[guid]::NewGuid().ToString('N')
    $null=G @('-C',$child,'remote','set-url','origin',"https://fixture:$secret@github.com/fixture/dependency.git")
    & {
        function Assert-RemoteSubmoduleChildren($Snapshot,$Owner) {}
        function Get-VerifiedSubmoduleSnapshot($Url,$Pin,$Owner) {
            return [pscustomobject]@{Base=$second;Default='main';Repository='fixture/dependency';RepositoryId=123}
        }
        $held=$false
        try {Prepare-WorktreeSubmodules $source $cfg $head -VerifyOnly} catch {$held=Test-SubmoduleInfrastructureError $_}
        if(!$held -or (Select-String -LiteralPath $script:LogFile -SimpleMatch $secret)){
            throw 'Credential-shaped origin was not safely rejected'
        }
    }
    $null=G @('-C',$child,'remote','set-url','origin',$url)
    # Reverse registration can change during the second metadata lookup.
    $coreWorktree=G @('-C',$child,'config','--local','--get','core.worktree')
    $other=(New-Item -ItemType Directory -Path (Join-Path $root 'wrong-worktree')).FullName
    & {
        $state=[pscustomobject]@{Calls=0}
        function Assert-RemoteSubmoduleChildren($Snapshot,$Owner) {}
        function Get-VerifiedSubmoduleSnapshot($Url,$Pin,$Owner) {
            if(++$state.Calls -eq 2){$null=G @('-C',$child,'config','core.worktree',$other)}
            return [pscustomobject]@{Base=$second;Default='main';Repository='fixture/dependency';RepositoryId=123}
        }
        $held=$false
        try {Prepare-WorktreeSubmodules $source $cfg $head -VerifyOnly} catch {$held=Test-SubmoduleInfrastructureError $_}
        if(!$held -or $state.Calls -ne 2){throw 'Changed reverse registration was accepted'}
    }
    $null=G @('-C',$child,'config','core.worktree',$coreWorktree)
    # A previously missing metadata ancestor must not become a junction while
    # the second remote authorization is in flight.
    $fresh=Join-Path $root 'fresh-redirect'
    $null=G @('-C',$source,'worktree','add','--detach',$fresh,$head)
    $gitDir=G @('-C',$fresh,'rev-parse','--absolute-git-dir')
    $metadataAncestor=Join-Path $gitDir 'modules'
    $outside=(New-Item -ItemType Directory -Path (Join-Path $root 'redirect-target')).FullName
    & {
        $state=[pscustomobject]@{Calls=0}
        function Assert-RemoteSubmoduleChildren($Snapshot,$Owner) {}
        function Get-VerifiedSubmoduleSnapshot($Url,$Pin,$Owner) {
            if(++$state.Calls -eq 2){
                if($IsWindows){$null=New-Item -ItemType Junction -Path $metadataAncestor -Target $outside}
                else {$null=[IO.Directory]::CreateSymbolicLink($metadataAncestor,$outside)}
            }
            return [pscustomobject]@{Base=$second;Default='main';Repository='fixture/dependency';RepositoryId=123}
        }
        try {
            $held=$false
            try {Prepare-WorktreeSubmodules $fresh $cfg $head} catch {$held=Test-SubmoduleInfrastructureError $_}
            if(!$held -or $state.Calls -ne 2 -or @(Get-ChildItem -LiteralPath $outside -Force).Count -or (Test-Path "$fresh/dep/.git")){throw 'Fresh redirected metadata ancestor was not held'}
        } finally {
            if(Test-Path -LiteralPath $metadataAncestor){[IO.Directory]::Delete($metadataAncestor)}
        }
    }

    # Positive control: ordinary parent status can run a child-local clean
    # filter. The actual retained conflict workspace inspection must not.
    $retained=Join-Path $root 'retained'
    $null=G @('-C',$source,'worktree','add','-b','fixture-retained',$retained,$head)
    $null=G @('-C',$retained,'-c','protocol.file.allow=always','-c',"submodule.dep.url=$dep",'submodule','update','--init','--checkout')
    $retainedChild=Join-Path $retained 'dep'
    $null=G @('-C',$retainedChild,'remote','set-url','origin',$url)
    Assert-SelfMaintenanceTree $retained $cfg -StructuralOnly -VerifiedSubmoduleRoots @($retainedChild)
    $null=G @('-C',$retainedChild,'config','core.fsmonitor','true')
    $held=$false
    try {Assert-SelfMaintenanceTree $retained $cfg -StructuralOnly -VerifiedSubmoduleRoots @($retainedChild)} catch {$held=$_.Exception.Message -like '*filesystem monitor*'}
    if(!$held){throw 'Protected nested repository executable configuration was not held'}
    $null=G @('-C',$retainedChild,'config','--unset','core.fsmonitor')
    'changed content'|Set-Content -LiteralPath "$retainedChild/file.txt"
    $marker=Join-Path $root 'child-filter-executed'
    $command="sh -c 'printf unsafe > $($marker.Replace('\','/')); cat'"
    $null=G @('-C',$retainedChild,'config','filter.fixture.clean',$command)
    $null=G @('-C',$retained,'status','--porcelain','--ignore-submodules=none')
    # Git versions can short-circuit parent/child status based on stat evidence.
    # If so, prove the configured filter is executable via actual child staging
    # and restore only the fixture index before invoking the guarded workflow.
    if(!(Test-Path -LiteralPath $marker)){
        $null=G @('-C',$retainedChild,'add','file.txt')
        $null=G @('-C',$retainedChild,'reset','HEAD','--','file.txt')
    }
    if(!(Test-Path -LiteralPath $marker)){throw 'Positive-control clean filter did not execute'}
    [IO.File]::Delete($marker)
    & {
        function Assert-RemoteSubmoduleChildren($Snapshot,$Owner) {}
        function Get-VerifiedSubmoduleSnapshot($Url,$Pin,$Owner) {
            return [pscustomobject]@{Base=$second;Default='main';Repository='fixture/dependency';RepositoryId=123}
        }
        $held=$false
        try {Assert-IntegrationWorkspace $source 'fixture-retained' $head $retained $cfg} catch {$held=Test-SubmoduleInfrastructureError $_}
        if(!$held -or (Test-Path -LiteralPath $marker) -or (Get-Content "$retainedChild/file.txt") -ne 'changed content'){
            throw 'Retained child filter executed or dirty work was not preserved'
        }
    }
    $null=G @('-C',$retainedChild,'config','--remove-section','filter.fixture')
    # Simulate interruption immediately after ordinary no-checkout registration.
    $ordinary=Join-Path $root 'ordinary';$bare=Join-Path $root 'ordinary.git';$partial=Join-Path $root 'partial'
    $null=G @('init','-q','-b','main',$ordinary)
    'tracked contents'|Set-Content -LiteralPath "$ordinary/file.txt"
    $null=G @('-C',$ordinary,'add','file.txt')
    $null=G @('-C',$ordinary,'commit','-qm','ordinary')
    $baseSha=G @('-C',$ordinary,'rev-parse','HEAD')
    $null=G @('clone','-q','--bare',$ordinary,$bare)
    $null=G @('-C',$ordinary,'remote','add','origin',$bare)
    $null=G @('-C',$ordinary,'worktree','add','--no-checkout','--detach',$partial,$baseSha)
    $local=$ordinary;$commonDir=G @('-C',$ordinary,'rev-parse','--path-format=absolute','--git-common-dir')
    $held=$false
    try {Open-IssueWorktree 'readypilot/issue-1' $partial $null $cfg} catch {$held=Test-SubmoduleInfrastructureError $_}
    if(!$held -or !(Test-Path "$partial/.git") -or (Test-Path "$partial/file.txt")){throw 'Interrupted ordinary population was accepted, deleted or rewritten'}
    # Change a named branch while its initial checkout is not yet populated.
    'replacement contents'|Set-Content -LiteralPath "$ordinary/replacement.txt"
    $null=G @('-C',$ordinary,'add','replacement.txt')
    $null=G @('-C',$ordinary,'commit','-qm','replacement')
    $replacement=G @('-C',$ordinary,'rev-parse','HEAD')
    $named=Join-Path $root 'named-race'
    $held=$false
    try {
        New-GuardedWorktree $ordinary $named $baseSha $cfg @('-b','fixture-named-race',$named,$baseSha) {
            param($candidate)
            $null=G @('-C',$ordinary,'update-ref','refs/heads/fixture-named-race',$replacement)
        }
    } catch {$held=$true}
    if(!$held -or !(Test-Path "$named/.git") -or (Test-Path "$named/replacement.txt") -or (Test-Path "$named/file.txt")){
        throw 'Mutable named HEAD was materialized before rejection'
    }
    # Inject a child-local executable filter during the actual missing-object
    # fetch, using only the explicitly enabled local fixture transport.
    'new authorized contents'|Set-Content -LiteralPath "$dep/file.txt"
    $null=G @('-C',$dep,'add','file.txt')
    $null=G @('-C',$dep,'commit','-qm','fourth')
    $fourth=G @('-C',$dep,'rev-parse','HEAD')
    $null=G @('-C',$source,'config','-f','.gitmodules','submodule.dep.url',$dep)
    $null=G @('-C',$source,'add','.gitmodules')
    $null=G @('-C',$source,'update-index','--cacheinfo',"160000,$fourth,dep")
    $null=G @('-C',$source,'commit','-qm','new local pin')
    $newHead=G @('-C',$source,'rev-parse','HEAD')
    $null=G @('-C',$child,'remote','set-url','origin',$dep)
    $fetchMarker=Join-Path $root 'fetch-filter-executed'
    $savedChecked=(Get-Command Invoke-Checked -CommandType Function).ScriptBlock
    & {
        $state=[pscustomobject]@{Injected=$false}
        function Invoke-Checked([string]$File,[string[]]$Arguments) {
            $result=& $savedChecked $File $Arguments
            if($File -ceq 'git' -and $Arguments -ccontains 'fetch' -and $Arguments -ccontains $child){
                $state.Injected=$true
                $command="sh -c 'printf unsafe > $($fetchMarker.Replace('\','/')); cat'"
                $null=G @('-C',$child,'config','filter.fixture.smudge',$command)
            }
            return $result
        }
        $held=$false
        try {Update-PinnedSubmodules $source @($dep) $newHead -LocalFixture} catch {$held=$true}
        if(!$held -or !$state.Injected -or (Test-Path -LiteralPath $fetchMarker) -or (G @('-C',$child,'rev-parse','HEAD')) -cne $second){
            throw 'Child fetch introduced an executable filter without holding the old checkout'
        }
    }
    $null=G @('-C',$child,'config','--remove-section','filter.fixture')
    'PASS: final local child pin verification, retained child filter safety, incomplete ordinary checkout retained'
} finally {
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    $resolved=[IO.Path]::GetFullPath($root)
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -match '^issuepilot-guarded-boundary-[a-f0-9]{32}$'){
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}

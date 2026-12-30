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
    # Change the actual child HEAD after its final remote authorization lookup.
    # Local working files remain identical because the two commits share a tree.
    & {
        $state=[pscustomobject]@{Calls=0}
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
    # The second metadata read must not allow the live index to choose a
    # different commit. Give the child an older authorized-looking checkout,
    # add a distinct third pin available locally, and mutate the parent index.
    $null=G @('-C',$dep,'commit','-qm','third','--allow-empty')
    $third=G @('-C',$dep,'rev-parse','HEAD')
    $null=G @('-C',$child,'fetch','--no-tags',$dep,$third)
    $null=G @('-C',$child,'update-ref','HEAD',$first)
    & {
        $state=[pscustomobject]@{Calls=0}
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
    # Positive control: ordinary parent status can run a child-local clean
    # filter. The actual retained conflict workspace inspection must not.
    $retained=Join-Path $root 'retained'
    $null=G @('-C',$source,'worktree','add','-b','fixture-retained',$retained,$head)
    $null=G @('-C',$retained,'-c','protocol.file.allow=always','-c',"submodule.dep.url=$dep",'submodule','update','--init','--checkout')
    $retainedChild=Join-Path $retained 'dep'
    $null=G @('-C',$retainedChild,'remote','set-url','origin',$url)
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
    'PASS: final local child pin verification, retained child filter safety, incomplete ordinary checkout retained'
} finally {
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    $resolved=[IO.Path]::GetFullPath($root)
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -match '^issuepilot-guarded-boundary-[a-f0-9]{32}$'){
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}

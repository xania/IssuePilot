#requires -Version 7.0
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if(!$IsWindows){Write-Host 'Canonical measurement fixture requires Windows.';exit 0}
. "$PSScriptRoot/../repository-providers.ps1"
. "$PSScriptRoot/../workspace.ps1"
$root=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-canonical-measure-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $root
$tree=Join-Path $root 'candidate';$cache=Join-Path $root 'trusted'
$null=New-Item -ItemType Directory -Path $tree,$cache
$script:defaultHead='a'*40;$script:mode='ok';$script:probeCount=0;$script:workspaceCount=0;$script:invocations=0;$script:legacyCount=0
$source=(Get-Item -LiteralPath "$PSScriptRoot/../adapters/issuepilot-powershell-measurement.ps1").FullName
function Invoke-Checked($File,$Arguments){
    $result=@(& $File --no-replace-objects -c core.hooksPath=/dev/null -c core.fsmonitor=false -c commit.gpgsign=false @Arguments)
    if($LASTEXITCODE){throw 'Fixture Git failed'};$result -join [Environment]::NewLine
}
function Invoke-GuardedCheckoutGit($Tree,$Arguments){Invoke-Checked git (@('-C',$Tree)+$Arguments)}
function Get-ConfiguredWindowsSandbox($Config){'mxc'}
function Get-WindowsSandboxArguments($ProviderName){@('-c','windows.sandbox="mxc"')}
function Test-Cancellation {}
function New-AgentCheckoutAuthorization($Tree,$Head){[pscustomobject]@{Tree=$Tree;Head=$Head}}
function Assert-AgentWorktreeSubmodules($Tree,$Config,$Authorization){if((Invoke-GuardedCheckoutGit $Tree @('rev-parse','HEAD')) -cne $Authorization.Head){throw 'Candidate identity mismatch'}}
function Get-CanonicalProviderDefault($Repository){if($script:mode -ceq 'offline'){throw 'Fixture remote unavailable'};[pscustomobject]@{repository=$Repository;branch='main';head=$script:defaultHead}}
# The independent resolver is covered separately against real Git object
# identities. In this routing fixture only remote materialization and the
# native MXC launch boundary are mocked; source/result/parser and bundle
# verification use real files and the actual provider.
function New-CanonicalProviderBundle($Repository,$Entrypoint,$Helpers,$Tree,$Head,$TrustedRoot,$ExcludedRoots){
    if($script:mode -ceq 'offline'){throw 'Fixture remote unavailable'}
    if($Repository -cne 'xania/issuepilot' -or $Entrypoint -cne 'adapters/issuepilot-powershell-measurement.ps1' -or @($Helpers).Count){throw 'Unexpected source scope'}
    $dir=Join-Path $TrustedRoot ([guid]::NewGuid().ToString('N'))
    $null=New-Item -ItemType Directory -Path (Join-Path $dir 'adapters')
    $path=Join-Path $dir $Entrypoint
    Copy-Item -LiteralPath $source -Destination $path
    if($script:mode -ceq 'incompatible'){[IO.File]::WriteAllText($path,'param($RequestJson)')}
    $sha=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    [pscustomobject]@{repository=$Repository;defaultHead=$script:defaultHead;defaultBranch='main';candidateHead=$Head;directory=$dir;entrypoint=$Entrypoint;script=$path;sha256=$sha;files=@([pscustomobject]@{path=$Entrypoint;blob='b'*40;sha256=$sha;size=(Get-Item -LiteralPath $path).Length})}
}
function Assert-SelfMaintenanceWriteBoundary($Root,$RunDirectory,$ProviderName){
    $script:workspaceCount++
    if($Root -cne $tree -or !(Test-PathContainedIn $RunDirectory $cache)){throw 'Wrong workspace proof scope'}
    if($script:mode -ceq 'workspace-failed'){throw 'Fixture actual workspace proof denied'}
}
function Invoke-SandboxProbeProcess($ProviderName,$Arguments,[int]$TimeoutSeconds,[int]$MaxOutputCharacters,[scriptblock]$CheckCancellation,[scriptblock]$BeforeStart){
    if(':read-only' -cnotin $Arguments -or '--include-managed-config' -cnotin $Arguments -or 'windows.sandbox="mxc"' -cnotin $Arguments){throw 'Sandbox route changed'}
    $i=[Array]::IndexOf($Arguments,'-C');$cwd=$Arguments[$i+1]
    if(!(Test-PathContainedIn $cwd $cache) -or (Test-PathContainedIn $cwd $tree)){throw 'Wrong protected CWD'}
    if('-Command' -cin $Arguments){
        $script:probeCount++
        if($script:mode -ceq 'readonly-failed'){return [pscustomobject]@{ExitCode=19;Diagnostic='';Output=''}}
        return [pscustomobject]@{ExitCode=0;Diagnostic='';Output='ISSUEPILOT_CANONICAL_BOUNDARY_OK'}
    }
    $script:invocations++
    if($TimeoutSeconds -ne 60 -or $MaxOutputCharacters -ne 32768 -or !$BeforeStart){throw 'Provider bounds absent'}
    & $BeforeStart
    $fileIndex=[Array]::IndexOf($Arguments,'-File');$file=$Arguments[$fileIndex+1]
    $repoIndex=[Array]::IndexOf($Arguments,'-RepositoryPath')
    if($Arguments[$repoIndex+1] -cne $tree -or (Split-Path -Parent $file) -cne $cwd){throw 'Wrong candidate data or source scope'}
    if($script:mode -ceq 'stale-post'){$script:defaultHead='d'*40}
    if($script:mode -ceq 'tool-changed'){[IO.File]::WriteAllText($Arguments[$repoIndex+3],'changed fixture tool')}
    $requestIndex=[Array]::IndexOf($Arguments,'-RequestJson')
    $request=ConvertFrom-Json $Arguments[$requestIndex+1] -AsHashtable
    # Deterministic trusted synthetic result, not a claimed actual MXC run.
    $result=[ordered]@{version=1;repository=$request.repository;operation=$request.operation;phase=$request.phase;base=$request.base;head=$request.head;revision=$request.revision;scope=$request.scope;status='measured';reason='';metrics=@([ordered]@{id='fixture';unit='count';subject='fixture';location='source.ps1';value=if($request.revision -ceq $request.base){1}else{2};threshold=$null;reason=''})}
    [pscustomobject]@{ExitCode=0;Diagnostic='';Output=(ConvertTo-Json -InputObject $result -Depth 6 -Compress)}
}
function Invoke-RegisteredRepositoryProvider($Policy,$Tree,$Request,$Config,$ProviderName,$ExcludedRoots){
    $script:legacyCount++;throw 'Fixture pinned path selected'
}
try{
    $null=Invoke-Checked git @('-C',$tree,'init','-q','-b','main')
    $null=Invoke-Checked git @('-C',$tree,'config','user.name','Fixture')
    $null=Invoke-Checked git @('-C',$tree,'config','user.email','fixture@example.invalid')
    [IO.File]::WriteAllText((Join-Path $tree 'source.ps1'),'function A { 1 }')
    $null=Invoke-Checked git @('-C',$tree,'add','.')
    $null=Invoke-Checked git @('-C',$tree,'commit','-qm','base')
    $base=Invoke-GuardedCheckoutGit $tree @('rev-parse','HEAD')
    [IO.File]::WriteAllText((Join-Path $tree 'source.ps1'),'function A { if($x){1} }')
    $null=Invoke-Checked git @('-C',$tree,'add','.')
    $null=Invoke-Checked git @('-C',$tree,'commit','-qm','head')
    $head=Invoke-GuardedCheckoutGit $tree @('rev-parse','HEAD')
    # Tool identity is checked by production code. These are disposable
    # absolute plain fixture files; the mock boundary never executes them.
    $tools=Join-Path $root 'tools';$null=New-Item -ItemType Directory -Path $tools
    $shell=Join-Path $tools 'pwsh.exe';$git=Join-Path $tools 'git.exe'
    [IO.File]::WriteAllText($shell,'fixture shell');[IO.File]::WriteAllText($git,'fixture git')
    $policy=[pscustomobject]@{root=$cache;gitExecutable=$git;shellExecutable=$shell}
    $cfg=[pscustomobject]@{canonicalMeasurementAdapters=[pscustomobject]@{'xania/IssuePilot'=$policy};codex=[pscustomobject]@{profile=$null}}
    $record=Get-RepositoryMeasurementEvidence $cfg 'xania/IssuePilot' $tree $base $head Codex @()
    if($record.status -cne 'measured' -or $record.version -ne 2 -or $record.canonical.defaultHead -cne $script:defaultHead -or
        $record.comparisons.Count -ne 1 -or $record.comparisons[0].delta -ne 1 -or $script:workspaceCount -ne 1 -or $script:probeCount -ne 1 -or $script:invocations -ne 2){throw "Canonical route failed: $($record.reason), executions=$script:invocations"}
    if((Get-RepositoryMeasurementReviewPrompt $record 'xania/IssuePilot' $base $head $cfg) -notmatch 'Exact-head advisory'){throw 'Canonical record not eligible'}
    $roundtrip=ConvertFrom-Json (ConvertTo-Json -InputObject $record -Depth 8 -Compress)
    if((Get-RepositoryMeasurementReviewPrompt $roundtrip 'xania/IssuePilot' $base $head $cfg) -notmatch 'Canonical default commit'){throw 'Persisted canonical receipt not eligible'}
    $roundtrip.version=1
    if((Get-RepositoryMeasurementReviewPrompt $roundtrip 'xania/IssuePilot' $base $head $cfg) -notmatch 'currently enrolled source mode'){throw 'Old pinned record reused after opt-in'}
    $script:defaultHead='c'*40
    if((Get-RepositoryMeasurementReviewPrompt $record 'xania/IssuePilot' $base $head $cfg) -notmatch 'stale'){throw 'Stale canonical record reused'}
    $script:defaultHead='a'*40
    $record.canonical.files[0].blob='e'*40
    if((Get-RepositoryMeasurementReviewPrompt $record 'xania/IssuePilot' $base $head $cfg) -notmatch 'stale'){throw 'Changed manifest accepted'}
    foreach($failure in 'offline','incompatible','workspace-failed','readonly-failed','stale-post','tool-changed'){
        $script:mode=$failure;$script:defaultHead='a'*40
        $count=$script:invocations
        $failed=Get-RepositoryMeasurementEvidence $cfg 'xania/IssuePilot' $tree $base $head Codex @()
        if($failed.status -cne 'not-measured' -or $failed.comparisons.Count -or $script:legacyCount){throw "Canonical fail closed incorrect: $failure"}
        if($failure -cnotin 'stale-post','tool-changed' -and $script:invocations -ne $count){throw "Provider executed despite preflight failure: $failure"}
    }
    $script:mode='ok'
    $foreign=[pscustomobject]@{canonicalMeasurementAdapters=[pscustomobject]@{'fixture/project'=$policy}}
    $failed=Get-RepositoryMeasurementEvidence $foreign 'fixture/project' $tree $base $head Codex @()
    if($failed.status -cne 'not-measured' -or $script:legacyCount){throw 'Foreign canonical route accepted'}
    $legacy=[pscustomobject]@{measurementAdapters=[pscustomobject]@{'fixture/project'=[pscustomobject]@{script=(Join-Path $root 'pinned.ps1');sha256='a'*64}}}
    $null=Get-RepositoryMeasurementEvidence $legacy 'fixture/project' $tree $base $head Codex @()
    if($script:legacyCount -ne 1){throw 'Non-enrolled pinned route changed'}
    Write-Host 'Canonical measurement routing fixture: scope, boundary, result and stale/missing fallback tests passed.'
}finally{
    $resolved=[IO.Path]::GetFullPath($root)
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -match '^issuepilot-canonical-measure-[a-f0-9]{32}$'){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

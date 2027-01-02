#requires -Version 7.0
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if(!$IsWindows){Write-Host 'Canonical ServiceHub verifier fixture requires Windows.';exit 0}
. "$PSScriptRoot/../verification.ps1"
. "$PSScriptRoot/../workspace.ps1"
$fixtureRoot=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-servicehub-verifier-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $fixtureRoot
$tree=Join-Path $fixtureRoot 'candidate';$cache=Join-Path $fixtureRoot 'trusted';$toolsPath=Join-Path $fixtureRoot 'tools'
$state=Join-Path $fixtureRoot 'state';$root=Join-Path $fixtureRoot 'clones';$locks=Join-Path $fixtureRoot 'locks'
$null=New-Item -ItemType Directory -Path $tree,$cache,$toolsPath,$state,$root,$locks
$script:mode='ok';$script:defaultHead='d'*40;$script:workspaceCount=0;$script:readerCount=0;$script:verifierCount=0
$selectedProvider='Codex'
function Invoke-Checked($File,$Arguments){
    if($File -ceq 'gh'){return ($script:checks|ConvertTo-Json -Depth 5 -Compress)}
    $result=@(& $File --no-replace-objects -c core.hooksPath=/dev/null -c core.fsmonitor=false -c commit.gpgsign=false @Arguments)
    if($LASTEXITCODE){throw 'Fixture Git failed'};$result -join [Environment]::NewLine
}
function Invoke-GuardedCheckoutGit($Tree,$Arguments){Invoke-Checked git (@('-C',$Tree)+$Arguments)}
function Get-ConfiguredWindowsSandbox($Config){'mxc'}
function Get-WindowsSandboxArguments($ProviderName){@('-c','windows.sandbox="mxc"')}
function Test-Cancellation {}
function New-AgentCheckoutAuthorization($Tree,$Head){[pscustomobject]@{Tree=$Tree;Head=$Head}}
function Assert-AgentWorktreeSubmodules($Tree,$Config,$Authorization){if((Invoke-GuardedCheckoutGit $Tree @('rev-parse','HEAD')) -cne $Authorization.Head){throw 'Fixture candidate identity mismatch'}}
function Get-CanonicalProviderDefault($Repository){if($script:mode -ceq 'offline'){throw 'Fixture remote unavailable'};[pscustomobject]@{repository=$Repository;branch='main';head=$script:defaultHead}}
# Independent resolver fixture separately covers actual Git blob retrieval.
# Only remote materialization and native sandbox execution are mocked here.
function New-CanonicalProviderBundle($Repository,$Entrypoint,$Helpers,$Tree,$Head,$TrustedRoot,$ExcludedRoots){
    if($script:mode -ceq 'offline'){throw 'Fixture remote unavailable'}
    if($Repository -cne 'xania/servicehub' -or $Entrypoint -cne 'verify.ps1' -or @($Helpers).Count){throw 'Foreign verifier source'}
    $dir=Join-Path $TrustedRoot ([guid]::NewGuid().ToString('N'));$null=New-Item -ItemType Directory -Path $dir
    $path=Join-Path $dir $Entrypoint
    $code=@(
        'param([string]$CandidateRoot=$PSScriptRoot,[string]$Head="",[switch]$AllowLocalNuGetAuditUnavailable)',
        'function Get-VerificationWarnings { }',
        'function Invoke-VerificationDotNet { & dotnet --version }',
        '& git -C $CandidateRoot rev-parse HEAD'
    ) -join [Environment]::NewLine
    if($script:mode -ceq 'incompatible'){$code+="`n. (Join-Path `$CandidateRoot 'untrusted.ps1')"}
    [IO.File]::WriteAllText($path,$code)
    $sha=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    [pscustomobject]@{repository=$Repository;defaultHead=$script:defaultHead;defaultBranch='main';candidateHead=$Head;directory=$dir;entrypoint=$Entrypoint;script=$path;sha256=$sha;files=@([pscustomobject]@{path=$Entrypoint;blob='b'*40;sha256=$sha;size=(Get-Item -LiteralPath $path).Length})}
}
function Assert-SelfMaintenanceWriteBoundary($Root,$RunDirectory,$ProviderName){
    $script:workspaceCount++
    if($Root -cne $tree -or !(Test-PathContainedIn $RunDirectory $cache)){throw 'Wrong workspace probe scope'}
    if($script:mode -ceq 'workspace-failed'){throw 'Fixture workspace proof denied'}
}
function Invoke-SandboxProbeProcess($ProviderName,$Arguments,[int]$TimeoutSeconds,[int]$MaxOutputCharacters,[scriptblock]$CheckCancellation,[scriptblock]$BeforeStart){
    if('--include-managed-config' -cnotin $Arguments -or 'windows.sandbox="mxc"' -cnotin $Arguments){throw 'Strict sandbox lost'}
    $i=[Array]::IndexOf($Arguments,'-C');$cwd=$Arguments[$i+1]
    if(':read-only' -cin $Arguments){
        $script:readerCount++
        if(!(Test-PathContainedIn $cwd $cache)){throw 'Wrong read-only proof CWD'}
        if($script:mode -ceq 'readonly-failed'){return [pscustomobject]@{ExitCode=19;Diagnostic='';Output=''}}
        return [pscustomobject]@{ExitCode=0;Diagnostic='';Output='ISSUEPILOT_CANONICAL_BOUNDARY_OK'}
    }
    $script:verifierCount++
    if(':workspace' -cnotin $Arguments -or $cwd -cne $tree -or $TimeoutSeconds -ne 1200 -or !$BeforeStart -or
        $MaxOutputCharacters -ne 16384 -or '-NoProfile' -cnotin $Arguments){throw 'Original verifier sandbox/timeout changed'}
    & $BeforeStart
    $launcher=$Arguments[[Array]::IndexOf($Arguments,'-Command')+1]
    $tokens=$errors=$null;$null=[Management.Automation.Language.Parser]::ParseInput($launcher,[ref]$tokens,[ref]$errors)
    if($errors.Count -or $launcher -notmatch '(?m)^\$env:PATH=' -or $launcher -notmatch 'Unexpected Git tool resolution' -or
        $launcher -notmatch 'Unexpected dotnet tool resolution' -or !$launcher.Contains(" -CandidateRoot '$tree' -Head '$head'") -or
        $launcher -match '-AllowLocalNuGetAuditUnavailable' -or $launcher.Contains((Join-Path $tree 'verify.ps1'))){throw 'Unsafe trusted launcher shape'}
    $clearAt=$launcher.IndexOf("'MSBuildSDKsPath'")
    $setAt=$launcher.IndexOf(('$env:MSBuildSDKsPath='+ (ConvertTo-ServiceHubLauncherLiteral $policy.sdkRoot)))
    if($clearAt -lt 0 -or $setAt -le $clearAt -or $launcher.Contains($script:untrustedSdkPath) -or
        $launcher -notmatch 'Unexpected enrolled dotnet SDK version' -or $launcher -notmatch '& dotnet --version' -or
        $launcher -notmatch "-cne '10.0.401'" -or $launcher -notmatch "'MSBuildEnableWorkloadResolver'" -or
        $launcher -notmatch '\^DOTNET_MSBUILD_SDK_RESOLVER_' -or $launcher -match '\$env:MSBuildEnableWorkloadResolver\s*='){throw 'Trusted SDK launcher binding changed'}
    if($script:mode -ceq 'sdk-changed'){[IO.File]::WriteAllText($standardProps,'changed fixture SDK props')}
    if($script:mode -ceq 'stale-post'){$script:defaultHead='e'*40}
    if($script:mode -ceq 'tool-changed'){[IO.File]::WriteAllText($policy.dotnetExecutable,'changed fixture tool')}
    if($script:mode -ceq 'failed-diagnostic'){
        return [pscustomobject]@{ExitCode=17;Diagnostic='MSB4166 error NU1905 private-secret-token xCS9999 CS12345 NETSDK1045 MSB4166';Output='forged receipt CS1002 MSB1234x private-stdout-secret'}
    }
    if($script:mode -ceq 'failed-many-codes'){
        return [pscustomobject]@{ExitCode=1;Diagnostic=(('CS1000','CS1001','CS1002','CS1003','CS1004','CS1005','CS1006','CS1007','CS1008','CS1009') -join ' ');Output=''}
    }
    if($script:mode -ceq 'failed-no-codes'){return [pscustomobject]@{ExitCode=-1;Diagnostic='arbitrary private-secret-token';Output=''}}
    if($script:mode -ceq 'diagnostic-only'){return [pscustomobject]@{ExitCode=0;Diagnostic='unexpected stderr MSB1001 private-secret-token';Output=(ConvertTo-Json -InputObject @{version=2;head=$head;status='audit-pending';warnings=@();warningsDropped=0} -Compress)}}
    if($script:mode -ceq 'malformed-output'){return [pscustomobject]@{ExitCode=0;Diagnostic='';Output='private-stdout-secret MSB1001'}}
    $status=if($script:mode -ceq 'wrong-audit'){'passed'}else{'audit-pending'}
    $result=@{version=2;head=$head;status=$status;warnings=@();warningsDropped=0}
    [pscustomobject]@{ExitCode=0;Diagnostic='';Output=(ConvertTo-Json -InputObject $result -Compress)}
}
function Assert-Rejected([scriptblock]$Action){$caught=$false;try{& $Action|Out-Null}catch{$caught=$true};if(!$caught){throw 'Expected verifier failure'}}
try{
    $null=Invoke-Checked git @('-C',$tree,'init','-q','-b','main')
    $null=Invoke-Checked git @('-C',$tree,'config','user.name','Fixture')
    $null=Invoke-Checked git @('-C',$tree,'config','user.email','fixture@example.invalid')
    $null=New-Item -ItemType Directory -Path (Join-Path $tree 'tests/Fixture'),(Join-Path $tree 'src/Fixture')
    [IO.File]::WriteAllText((Join-Path $tree 'tests/Fixture/Fixture.csproj'),'<Project/>')
    [IO.File]::WriteAllText((Join-Path $tree 'src/Fixture/Fixture.Web.csproj'),'<Project/>')
    [IO.File]::WriteAllText((Join-Path $tree 'verify.ps1'),'throw "Candidate must never be trusted"')
    $null=Invoke-Checked git @('-C',$tree,'add','.')
    $null=Invoke-Checked git @('-C',$tree,'commit','-qm','base')
    $base=Invoke-GuardedCheckoutGit $tree @('rev-parse','HEAD')
    [IO.File]::WriteAllText((Join-Path $tree 'verify.ps1'),'throw "Modified candidate must never execute"')
    $null=Invoke-Checked git @('-C',$tree,'commit','-qam','head')
    $head=Invoke-GuardedCheckoutGit $tree @('rev-parse','HEAD')
    $shell=Join-Path $toolsPath 'pwsh.exe';$git=Join-Path $toolsPath 'git.exe';$dotnet=Join-Path $toolsPath 'dotnet.exe'
    foreach($p in $shell,$git,$dotnet){[IO.File]::WriteAllText($p,'fixture tool')}
    $sdkRoot=Join-Path $toolsPath 'sdk/10.0.401/Sdks'
    $standardProps=Join-Path $sdkRoot 'Microsoft.NET.Sdk/Sdk/Sdk.props'
    $webProps=Join-Path $sdkRoot 'Microsoft.NET.Sdk.Web/Sdk/Sdk.props'
    $null=New-Item -ItemType Directory -Path (Split-Path -Parent $standardProps),(Split-Path -Parent $webProps)
    [IO.File]::WriteAllText($standardProps,'standard fixture props')
    [IO.File]::WriteAllText($webProps,'web fixture props')
    $script:untrustedSdkPath=Join-Path $tree 'foreign-sdks'
    $enrollment=[pscustomobject]@{root=$cache;shellExecutable=$shell;gitExecutable=$git;dotnetExecutable=$dotnet;sdkRoot=$sdkRoot;requiredCheck='strict-audit';checkAppId=123}
    $cfg=[pscustomobject]@{canonicalVerificationAdapters=[pscustomobject]@{'xania/ServiceHub'=$enrollment};codex=[pscustomobject]@{profile=$null}}
    $policy=Get-RepositoryVerification $cfg 'xania/ServiceHub'
    $previousSdkPath=[Environment]::GetEnvironmentVariable('MSBuildSDKsPath','Process')
    $previousResolver=[Environment]::GetEnvironmentVariable('DOTNET_MSBUILD_SDK_RESOLVER_SDKS_DIR','Process')
    try{
        [Environment]::SetEnvironmentVariable('MSBuildSDKsPath',$script:untrustedSdkPath,'Process')
        [Environment]::SetEnvironmentVariable('DOTNET_MSBUILD_SDK_RESOLVER_SDKS_DIR',$script:untrustedSdkPath,'Process')
        $record=Invoke-RepositoryVerification $policy $tree $head $base
    }finally{
        [Environment]::SetEnvironmentVariable('MSBuildSDKsPath',$previousSdkPath,'Process')
        [Environment]::SetEnvironmentVariable('DOTNET_MSBUILD_SDK_RESOLVER_SDKS_DIR',$previousResolver,'Process')
    }
    if($record.version -ne 2 -or $record.status -cne 'audit-pending' -or $record.canonical.defaultHead -cne $script:defaultHead -or
        $record.canonical.sdk.version -cne '10.0.401' -or $record.canonical.sdk.standardPropsHash -ine (Get-FileHash -LiteralPath $standardProps -Algorithm SHA256).Hash -or
        $script:workspaceCount -ne 1 -or $script:readerCount -ne 1 -or $script:verifierCount -ne 1 -or
        !(Test-RepositoryVerificationRecord $record $policy $head $base)){throw 'Canonical verification receipt was not bound'}
    $replayed=ConvertFrom-Json (ConvertTo-Json -InputObject $record -Depth 8 -Compress)
    if(!(Test-RepositoryVerificationRecord $replayed $policy $head $base)){throw 'Persisted canonical receipt rejected'}
    $bad=ConvertFrom-Json (ConvertTo-Json -InputObject $record -Depth 8 -Compress)
    $bad.source=@('canonical-servicehub-v1')
    if(Test-RepositoryVerificationRecord $bad $policy $head $base){throw 'Array-valued receipt source accepted'}
    $bad=ConvertFrom-Json (ConvertTo-Json -InputObject $record -Depth 8 -Compress)
    $bad.canonical.files[0].path=@('verify.ps1')
    if(Test-RepositoryVerificationRecord $bad $policy $head $base){throw 'Array-valued receipt path accepted'}
    $bad=ConvertFrom-Json (ConvertTo-Json -InputObject $record -Depth 8 -Compress)
    $bad.canonical.PSObject.Properties.Remove('sdk')
    if(Test-RepositoryVerificationRecord $bad $policy $head $base){throw 'Old canonical receipt without SDK identity accepted'}
    $bad=ConvertFrom-Json (ConvertTo-Json -InputObject $record -Depth 8 -Compress)
    $bad.canonical.sdk.pathHash='a'*64
    $bad.canonical.manifestHash=(New-CanonicalServiceHubIdentity $bad.canonical).manifestHash
    if(Test-RepositoryVerificationRecord $bad $policy $head $base){throw 'Foreign SDK identity accepted even after manifest recalculation'}
    [IO.File]::WriteAllText($webProps,'changed SDK after verification')
    if(Test-RepositoryVerificationRecord $record $policy $head $base){throw 'Changed SDK props receipt accepted'}
    [IO.File]::WriteAllText($webProps,'web fixture props')
    $oldEnrollment=ConvertFrom-Json (ConvertTo-Json -InputObject $enrollment -Compress)
    $oldEnrollment.PSObject.Properties.Remove('sdkRoot')
    Assert-Rejected {Get-RepositoryVerification ([pscustomobject]@{canonicalVerificationAdapters=[pscustomobject]@{'xania/ServiceHub'=$oldEnrollment}}) 'xania/ServiceHub'}
    $nested=Join-Path $tree 'nested/project'
    $null=New-Item -ItemType Directory -Path $nested
    foreach($selector in @((Join-Path $tree 'global.json'),(Join-Path $nested 'global.json'),(Join-Path $fixtureRoot 'global.json'))){
        [IO.File]::WriteAllText($selector,'{"sdk":{"version":"10.0.401","paths":["./candidate-sdk"]}}')
        try{
            $caught=$null;$count=$script:verifierCount
            try{Invoke-RepositoryVerification $policy $tree $head $base|Out-Null}catch{$caught=$_.Exception.Message}
            if($caught -notmatch '^Canonical ServiceHub SDK selection does not allow' -or $script:verifierCount -ne $count){throw 'Candidate or ancestor SDK selector was not rejected before launch'}
        }finally{Remove-Item -LiteralPath $selector -Force}
    }
    $foreignRoot=Join-Path $fixtureRoot 'foreign/sdk/10.0.401/Sdks'
    $null=New-Item -ItemType Directory -Path $foreignRoot
    $count=$script:verifierCount
    $policy.sdkRoot=$foreignRoot
    Assert-Rejected {Invoke-RepositoryVerification $policy $tree $head $base}
    if($script:verifierCount -ne $count){throw 'Foreign SDK path launched verifier'}
    $policy.sdkRoot=$sdkRoot
    Assert-Rejected {Get-CanonicalServiceHubSdkIdentity $policy $dotnet @($toolsPath)}
    $linkRoot=Join-Path $toolsPath 'sdk/10.0.402/Sdks'
    $null=New-Item -ItemType Directory -Path (Split-Path -Parent $linkRoot)
    $junction=$null
    try{$junction=New-Item -ItemType Junction -Path $linkRoot -Target $sdkRoot -ErrorAction Stop}catch{
        $denied=$_.Exception -is [System.UnauthorizedAccessException] -or $_.Exception.InnerException -is [System.UnauthorizedAccessException] -or
            ($_.Exception -is [ComponentModel.Win32Exception] -and $_.Exception.NativeErrorCode -in 5,1314)
        if(!$denied){throw}
        Write-Host 'Fixture sandbox denied junction creation; runtime plain-path guard remains mandatory.'
    }
    if($junction){
        try{
            $policy.sdkRoot=$linkRoot
            Assert-Rejected {Get-CanonicalServiceHubSdkIdentity $policy $dotnet @($cache)}
        }finally{
            $policy.sdkRoot=$sdkRoot
            Remove-Item -LiteralPath $linkRoot -Force
        }
    }
    $old=[pscustomobject]@{version=1;head=$head;base=$base;status='audit-pending';adapterHash=$record.adapterHash;check='strict-audit';appId=123;startedAt=$record.startedAt}
    if(Test-RepositoryVerificationRecord $old $policy $head $base){throw 'Old pinned receipt accepted after canonical enrollment'}
    if(Test-RepositoryVerificationRecord $record $policy $base $head){throw 'Foreign candidate receipt accepted'}
    $script:checks=@{name='strict-audit';head_sha=$head;appId=123;status='completed';conclusion='success';started_at=([datetimeoffset]$record.startedAt).AddMinutes(1).ToString('o')}
    if((Get-RepositoryVerificationCiState $policy $record 'xania/ServiceHub' $head @('strict-audit')) -cne 'passed'){throw 'Exact CI gate changed'}
    $script:checks.appId=124
    if((Get-RepositoryVerificationCiState $policy $record 'xania/ServiceHub' $head @('strict-audit')) -cne 'unverified'){throw 'Wrong CI app accepted'}
    $script:checks.appId=123;$script:checks.started_at=([datetimeoffset]$record.startedAt).AddMinutes(-1).ToString('o')
    if((Get-RepositoryVerificationCiState $policy $record 'xania/ServiceHub' $head @('strict-audit')) -cne 'unverified'){throw 'Stale CI accepted'}
    [IO.File]::WriteAllText($dotnet,'different tool after verification')
    if(Test-RepositoryVerificationRecord $record $policy $head $base){throw 'Changed enrolled tool receipt accepted'}
    [IO.File]::WriteAllText($dotnet,'fixture tool')
    $script:defaultHead='f'*40
    if(Test-RepositoryVerificationRecord $record $policy $head $base){throw 'Stale default receipt accepted'}
    foreach($failure in 'offline','incompatible','workspace-failed','readonly-failed','stale-post','tool-changed','sdk-changed','wrong-audit'){
        $script:mode=$failure;$script:defaultHead='d'*40
        $count=$script:verifierCount
        Assert-Rejected {Invoke-RepositoryVerification $policy $tree $head $base}
        if($failure -cin 'offline','incompatible','workspace-failed','readonly-failed' -and $script:verifierCount -ne $count){throw 'Verifier executed despite preflight failure'}
        [IO.File]::WriteAllText($dotnet,'fixture tool')
        [IO.File]::WriteAllText($standardProps,'standard fixture props')
    }
    foreach($case in @(
        @{mode='failed-diagnostic';category='process-failed';exit=17;count=4;codes=@('CS1002','MSB4166','NETSDK1045','NU1905')},
        @{mode='failed-many-codes';category='process-failed';exit=1;count=10;codes=@('CS1000','CS1001','CS1002','CS1003','CS1004','CS1005','CS1006','CS1007')},
        @{mode='failed-no-codes';category='process-failed';exit=-1;count=0;codes=@()},
        @{mode='diagnostic-only';category='unexpected-diagnostic';exit=0;count=1;codes=@('MSB1001')},
        @{mode='malformed-output';category='invalid-envelope';exit=0;count=0;codes=@()}
    )){
        $script:mode=$case.mode;$script:defaultHead='d'*40
        $failure=$null;$returned=$null;$count=$script:verifierCount
        try{$returned=Invoke-RepositoryVerification $policy $tree $head $base}catch{$failure=$_.Exception}
        if(!$failure -or $null -ne $returned -or $script:verifierCount -ne ($count+1)){throw 'Rejected canonical execution produced a receipt or did not run'}
        $data=$failure.Data['IssuePilotCanonicalVerificationDiagnostic']
        if($data -isnot [string] -or $failure.Message -cne ('Canonical ServiceHub verification failed: '+$data) -or $failure.Message -match 'private-|forged|xCS9999|CS12345|MSB1234x'){throw 'Raw child output escaped diagnostic boundary'}
        $summary=ConvertFrom-Json $data
        if($summary.version -ne 1 -or $summary.category -cne $case.category -or $summary.exitCode -ne $case.exit -or $summary.phase -cne 'unknown' -or
            $summary.observedCodeCount -ne $case.count -or $summary.observedCodes -isnot [array] -or ($summary.observedCodes -join ',') -cne ($case.codes -join ',')){throw 'Unexpected bounded canonical diagnostic'}
    }
    $legacy=[pscustomobject]@{verificationAdapters=[pscustomobject]@{'fixture/project'=[pscustomobject]@{script=(Join-Path $fixtureRoot 'pinned.ps1');sha256='a'*64;requiredCheck='strict-audit';checkAppId=123}}}
    $pinned=Get-RepositoryVerification $legacy 'fixture/project'
    if($pinned.sha256 -cne ('a'*64) -or (Test-CanonicalServiceHubPolicy $pinned)){throw 'Legacy policy changed'}
    Assert-Rejected {Get-RepositoryVerification ([pscustomobject]@{canonicalVerificationAdapters=[pscustomobject]@{'fixture/project'=$enrollment}}) 'fixture/project'}
    Write-Host 'Canonical ServiceHub verifier routing, protected source, exact audit/CI receipt, stale and failed boundary tests passed.'
}finally{
    $resolved=[IO.Path]::GetFullPath($fixtureRoot);$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -match '^issuepilot-servicehub-verifier-[a-f0-9]{32}$'){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

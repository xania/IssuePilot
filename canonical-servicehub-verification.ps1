# Narrow opt-in for the known ServiceHub canonical default verify.ps1.
# No generic verifier source discovery or execution; pinned policy is separate.
. "$PSScriptRoot/canonical-measurement.ps1"

function Get-CanonicalServiceHubVerificationPolicy($Config,[string]$Repository) {
    $map=$Config.PSObject.Properties['canonicalVerificationAdapters']
    if(!$map -or !$map.Value){return}
    $entry=$map.Value.PSObject.Properties[$Repository]
    if(!$entry){return}
    if($Repository -ine 'xania/ServiceHub'){throw 'Unsupported canonical verification repository.'}
    $p=$entry.Value
    if($p -isnot [pscustomobject] -or @($p.PSObject.Properties).Count -ne 7 -or
        @('root','shellExecutable','gitExecutable','dotnetExecutable','sdkRoot'|Where-Object {!$p.PSObject.Properties[$_] -or $p.$_ -isnot [string] -or ![IO.Path]::IsPathFullyQualified($p.$_)}).Count -or
        !$p.PSObject.Properties['requiredCheck'] -or $p.requiredCheck -isnot [string] -or $p.requiredCheck -notmatch '^[\w .()/:-]{1,100}\z' -or
        !$p.PSObject.Properties['checkAppId'] -or ($p.checkAppId -isnot [int] -and $p.checkAppId -isnot [long]) -or $p.checkAppId -le 0){throw 'Invalid canonical ServiceHub verification enrollment.'}
    [pscustomobject]@{source='canonical-servicehub-v1';repository=$Repository.ToLowerInvariant();root=$p.root;shellExecutable=$p.shellExecutable;gitExecutable=$p.gitExecutable;dotnetExecutable=$p.dotnetExecutable;sdkRoot=$p.sdkRoot;requiredCheck=$p.requiredCheck;checkAppId=$p.checkAppId}
}
function Test-CanonicalServiceHubPolicy($Policy) {
    return [bool]($Policy -and $Policy.PSObject.Properties['source'] -and $Policy.source -ceq 'canonical-servicehub-v1')
}
function Assert-KnownServiceHubSource($Bundle) {
    # Compatibility check of this particular owner-reviewed default source.
    # It is not a generic proof for arbitrary PowerShell/DotNet scripts.
    if($Bundle.repository -cne 'xania/servicehub' -or $Bundle.entrypoint -cne 'verify.ps1' -or $Bundle.files.Count -ne 1){throw 'Unexpected canonical ServiceHub source.'}
    $tokens=$null;$errors=$null
    $ast=[System.Management.Automation.Language.Parser]::ParseFile($Bundle.script,[ref]$tokens,[ref]$errors)
    if($errors.Count -or !$ast.ParamBlock -or
        (@($ast.ParamBlock.Parameters|ForEach-Object {$_.Name.VariablePath.UserPath}) -join ',') -cne 'CandidateRoot,Head,AllowLocalNuGetAuditUnavailable'){throw 'Incompatible ServiceHub verification source parameters.'}
    $functions=@($ast.FindAll({param($n)$n -is [System.Management.Automation.Language.FunctionDefinitionAst]},$true)|ForEach-Object {$_.Name})
    if((@($functions|Sort-Object -CaseSensitive) -join ',') -cne 'Get-VerificationWarnings,Invoke-VerificationDotNet'){throw 'Unexpected ServiceHub verification functions.'}
    $allowed=@('ConvertTo-Json','ForEach-Object','Get-ChildItem','Get-Command','Invoke-RestMethod','Invoke-WebRequest','Join-Path','New-Item','Out-Null','Select-Object','Sort-Object','Start-Process','Start-Sleep','Stop-Process','Write-Host')+$functions
    foreach($command in $ast.FindAll({param($n)$n -is [System.Management.Automation.Language.CommandAst]},$true)){
        $name=$command.GetCommandName()
        if($name -cin 'git','dotnet'){
            if($command.InvocationOperator -ne 'Ampersand'){throw 'Unexpected ServiceHub tool invocation.'}
        }elseif($command.InvocationOperator -ne 'Unknown' -or !$name -or $name -cnotin $allowed){throw 'Unexpected executable dependency in ServiceHub verifier.'}
    }
    if(@($ast.FindAll({param($n)$n -is [System.Management.Automation.Language.UsingStatementAst]},$true)).Count){throw 'Unexpected imported ServiceHub dependency.'}
}
function Assert-CanonicalServiceHubSdkSelection([string]$Tree) {
    $candidate=Get-PlainAbsolutePath $Tree
    # The known verification script launches the .NET host from the candidate;
    # MSBuild can additionally choose an SDK from a project ancestor. .NET 10
    # global.json supports custom SDK paths even for the same numeric version.
    # This narrow ServiceHub opt-in allows only the owner-enrolled default SDK.
    $directory=$candidate
    while($directory){
        if(Test-Path -LiteralPath (Join-Path $directory 'global.json') -ErrorAction Stop){throw 'Canonical ServiceHub SDK selection does not allow global.json in candidate or ancestors.'}
        $directory=Split-Path -Parent $directory
    }
    if(Get-ChildItem -LiteralPath $candidate -Filter 'global.json' -Recurse -Force -ErrorAction Stop | Select-Object -First 1){
        throw 'Canonical ServiceHub SDK selection does not allow nested global.json.'
    }
    # Match the known verifier's project-selection layout; do not allow an
    # aliased project directory to escape the ordinary candidate boundary.
    foreach($pattern in 'tests/*/*.csproj','src/*/*.Web.csproj'){
        foreach($project in Get-ChildItem -Path (Join-Path $candidate $pattern) -File -ErrorAction Stop){
            $null=Get-PlainAbsolutePath $project.FullName
        }
    }
}
function Get-CanonicalServiceHubSdkIdentity($Policy,[string]$Dotnet,[string[]]$ExcludedRoots) {
    # Only the owner-enrolled SDK beside the already validated dotnet host is
    # eligible. Candidate/global environment paths cannot select an SDK root.
    $sdkRoot=Get-PlainAbsolutePath $Policy.sdkRoot
    if($sdkRoot -ine $Policy.sdkRoot -or !(Test-Path -LiteralPath $sdkRoot -PathType Container)){throw 'Invalid canonical ServiceHub SDK root.'}
    $version=Split-Path -Leaf (Split-Path -Parent $sdkRoot)
    if($version -cnotmatch '\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\z' -or
        $sdkRoot -ine (Join-Path (Split-Path -Parent $Dotnet) "sdk/$version/Sdks")){throw 'Canonical ServiceHub SDK must be inside its enrolled dotnet installation.'}
    foreach($excluded in $ExcludedRoots){
        if((Test-PathContainedIn $sdkRoot $excluded) -or (Test-PathContainedIn $excluded $sdkRoot)){throw 'Canonical ServiceHub SDK overlaps mutable root.'}
    }
    $props=@(foreach($name in 'Microsoft.NET.Sdk','Microsoft.NET.Sdk.Web'){
        $path=Get-PlainAbsolutePath (Join-Path $sdkRoot "$name/Sdk/Sdk.props")
        if(!(Test-Path -LiteralPath $path -PathType Leaf) -or !(Test-PathContainedIn $path $sdkRoot) -or
            (Get-Item -LiteralPath $path).Length -lt 1 -or (Get-Item -LiteralPath $path).Length -gt 1048576){throw 'Canonical ServiceHub SDK props unavailable.'}
        (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
    })
    # The SDK installation is owner-trusted as a whole, like dotnet.exe. These
    # identities bind its selected root and standard/Web SDK entry props; they
    # do not claim to hash every file in the complete SDK distribution.
    $pathHash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($sdkRoot.ToUpperInvariant()))).ToLowerInvariant()
    [pscustomobject]@{root=$sdkRoot;version=$version;pathHash=$pathHash;standardPropsHash=$props[0];webPropsHash=$props[1]}
}
function Assert-CanonicalServiceHubSdkIdentity($Policy,[string]$Dotnet,[string[]]$ExcludedRoots,$Expected) {
    $actual=Get-CanonicalServiceHubSdkIdentity $Policy $Dotnet $ExcludedRoots
    foreach($name in 'version','pathHash','standardPropsHash','webPropsHash'){
        if($Expected.$name -isnot [string] -or $actual.$name -cne $Expected.$name){throw 'Canonical ServiceHub SDK identity changed.'}
    }
}
function New-CanonicalServiceHubIdentity($Bundle,$Tools=$null) {
    $files=@(foreach($f in $Bundle.files){[ordered]@{path=$f.path;blob=$f.blob;sha256=$f.sha256;size=$f.size}})
    $hashes=if($Tools){[ordered]@{shellHash=$Tools.shellHash.ToLowerInvariant();gitHash=$Tools.gitHash.ToLowerInvariant();dotnetHash=$Tools.dotnetHash.ToLowerInvariant()}}else{[ordered]@{shellHash=$Bundle.tools.shellHash;gitHash=$Bundle.tools.gitHash;dotnetHash=$Bundle.tools.dotnetHash}}
    $sdk=if($Tools){$Tools.sdk}else{$Bundle.sdk}
    $sdkIdentity=[ordered]@{version=$sdk.version;pathHash=$sdk.pathHash;standardPropsHash=$sdk.standardPropsHash;webPropsHash=$sdk.webPropsHash}
    $manifest=[ordered]@{defaultBranch=$Bundle.defaultBranch;defaultHead=$Bundle.defaultHead;files=$files;tools=$hashes;sdk=$sdkIdentity}
    $manifest['manifestHash']=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $manifest -Depth 5 -Compress)))).ToLowerInvariant()
    $manifest
}
function Test-CanonicalServiceHubVerificationRecord($Record,$Policy,[string]$Head,[string]$BaseSha) {
    try{
        if(!$Record -or ($Record.version -isnot [int] -and $Record.version -isnot [long]) -or $Record.version -ne 2 -or
            $Record.source -isnot [string] -or $Record.source -cne 'canonical-servicehub-v1' -or $Record.repository -isnot [string] -or $Record.repository -cne 'xania/servicehub' -or
            $Record.head -isnot [string] -or $Record.head -cne $Head -or $Record.base -isnot [string] -or $Record.base -cne $BaseSha -or
            $Head -cnotmatch '\A[a-f0-9]{40}\z' -or $BaseSha -cnotmatch '\A[a-f0-9]{40}\z' -or
            $Record.status -isnot [string] -or $Record.status -cne 'audit-pending' -or $Record.check -isnot [string] -or $Record.check -cne $Policy.requiredCheck -or
            ($Record.appId -isnot [int] -and $Record.appId -isnot [long]) -or $Record.appId -ne $Policy.checkAppId){return $false}
        # PowerShell 7.5 converts persisted ISO dates to UTC DateTime;
        # preserve the existing exact check-start instant across JSON replay.
        if($Record.startedAt -is [datetime]){
            if($Record.startedAt.Kind -ne [DateTimeKind]::Utc){return $false}
        }elseif($Record.startedAt -is [datetimeoffset]){
            if($Record.startedAt.Offset -ne [TimeSpan]::Zero){return $false}
        }elseif($Record.startedAt -is [string] -and $Record.startedAt -cmatch '\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z'){
            $null=[datetimeoffset]::ParseExact($Record.startedAt,"yyyy-MM-dd'T'HH:mm:ss'Z'",[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::AssumeUniversal)
        }else{return $false}
        $identity=$Record.canonical
        if(!$identity -or $identity.defaultBranch -isnot [string] -or $identity.defaultHead -isnot [string] -or
            $identity.defaultHead -cnotmatch '\A[a-f0-9]{40}\z' -or $identity.files -isnot [array] -or $identity.files.Count -ne 1){return $false}
        $file=$identity.files[0]
        if($file.path -isnot [string] -or $file.path -cne 'verify.ps1' -or $file.blob -isnot [string] -or $file.blob -cnotmatch '\A[a-f0-9]{40}\z' -or
            $file.sha256 -isnot [string] -or $file.sha256 -cnotmatch '\A[a-f0-9]{64}\z' -or $Record.adapterHash -isnot [string] -or $file.sha256 -cne $Record.adapterHash -or
            ($file.size -isnot [int] -and $file.size -isnot [long]) -or $file.size -lt 1 -or $file.size -gt 262144){return $false}
        foreach($name in 'shellHash','gitHash','dotnetHash'){if($identity.tools.$name -isnot [string] -or $identity.tools.$name -cnotmatch '\A[a-f0-9]{64}\z'){return $false}}
        $sdk=$identity.sdk
        $sdkNames=if($sdk -is [System.Collections.IDictionary]){@($sdk.Keys)}else{@($sdk.PSObject.Properties.Name)}
        if($sdkNames.Count -ne 4 -or @('version','pathHash','standardPropsHash','webPropsHash'|Where-Object {$_ -cnotin $sdkNames}).Count -or
            $sdk.version -isnot [string] -or $sdk.version -cnotmatch '\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\z'){return $false}
        foreach($name in 'pathHash','standardPropsHash','webPropsHash'){if($sdk.$name -isnot [string] -or $sdk.$name -cnotmatch '\A[a-f0-9]{64}\z'){return $false}}
        if($identity.manifestHash -isnot [string] -or $identity.manifestHash -cnotmatch '\A[a-f0-9]{64}\z' -or (New-CanonicalServiceHubIdentity $identity).manifestHash -cne $identity.manifestHash){return $false}
        $null=Assert-CanonicalMeasurementTool $Policy.shellExecutable 'pwsh.exe' @($Policy.root) $identity.tools.shellHash
        $null=Assert-CanonicalMeasurementTool $Policy.gitExecutable 'git.exe' @($Policy.root) $identity.tools.gitHash
        $dotnet=Assert-CanonicalMeasurementTool $Policy.dotnetExecutable 'dotnet.exe' @($Policy.root) $identity.tools.dotnetHash
        Assert-CanonicalServiceHubSdkIdentity $Policy $dotnet @($Policy.root) $sdk
        $live=Get-CanonicalProviderDefault $Policy.repository
        return ($live.head -ceq $identity.defaultHead -and $live.branch -ceq $identity.defaultBranch)
    }catch{return $false}
}
function ConvertTo-ServiceHubLauncherLiteral([string]$Value){ "'"+$Value.Replace("'","''")+"'" }
function New-CanonicalServiceHubLauncher([string]$ScriptPath,[string]$Tree,[string]$Head,$Tools) {
    # A newly launched no-profile shell runs this trusted fixed launcher.
    # Candidate is the strict workspace CWD (build/test must write there);
    # source comes only from the protected absolute bundle path.
    $path=@((Split-Path -Parent $Tools.git),(Split-Path -Parent $Tools.dotnet),[Environment]::GetFolderPath([Environment+SpecialFolder]::System)) -join [IO.Path]::PathSeparator
    $lines=@(
        '$ErrorActionPreference=''Stop'''
        '$env:PSModulePath=[IO.Path]::Combine($PSHOME,''Modules'')'
        ('$env:PATH='+(ConvertTo-ServiceHubLauncherLiteral $path))
        'foreach($key in @([Environment]::GetEnvironmentVariables().Keys)){if([string]$key -imatch ''^GIT_''){[Environment]::SetEnvironmentVariable([string]$key,$null,''Process'')}}'
        '$env:GIT_NO_LAZY_FETCH=''1''; $env:GIT_ALLOW_PROTOCOL=''''; $env:GIT_OPTIONAL_LOCKS=''0'''
        'foreach($key in ''DOTNET_STARTUP_HOOKS'',''DOTNET_ADDITIONAL_DEPS'',''DOTNET_SHARED_STORE'',''DOTNET_HOST_PATH'',''MSBuildSDKsPath'',''MSBUILD_EXE_PATH'',''MSBuildEnableWorkloadResolver''){[Environment]::SetEnvironmentVariable($key,$null,''Process'')}'
        'foreach($key in @([Environment]::GetEnvironmentVariables().Keys)){if([string]$key -imatch ''^DOTNET_MSBUILD_SDK_RESOLVER_''){[Environment]::SetEnvironmentVariable([string]$key,$null,''Process'')}}'
        ('$env:DOTNET_ROOT='+(ConvertTo-ServiceHubLauncherLiteral (Split-Path -Parent $Tools.dotnet)))
        ('$g=Get-Command git -ErrorAction Stop; if($g.CommandType -ne ''Application'' -or $g.Source -ine '+(ConvertTo-ServiceHubLauncherLiteral $Tools.git)+'){throw ''Unexpected Git tool resolution.''}')
        ('$d=Get-Command dotnet -ErrorAction Stop; if($d.CommandType -ne ''Application'' -or $d.Source -ine '+(ConvertTo-ServiceHubLauncherLiteral $Tools.dotnet)+'){throw ''Unexpected dotnet tool resolution.''}')
        ('$env:MSBuildSDKsPath='+(ConvertTo-ServiceHubLauncherLiteral $Tools.sdk.root))
        ('$sdkVersion=@(& dotnet --version); if($LASTEXITCODE -ne 0 -or $sdkVersion.Count -ne 1 -or $sdkVersion[0] -cne '+(ConvertTo-ServiceHubLauncherLiteral $Tools.sdk.version)+'){throw ''Unexpected enrolled dotnet SDK version.''}')
        ('& '+(ConvertTo-ServiceHubLauncherLiteral $ScriptPath)+' -CandidateRoot '+(ConvertTo-ServiceHubLauncherLiteral $Tree)+' -Head '+(ConvertTo-ServiceHubLauncherLiteral $Head))
    )
    $lines -join [Environment]::NewLine
}
function Assert-CanonicalServiceHubRunInputs($Bundle,$Tools,$Policy,[string]$Tree,$Config,$Authorization,[string]$Head,[string[]]$ExcludedRoots) {
    $null=Assert-CanonicalProviderBundle $Bundle $ExcludedRoots
    $toolRoots=@($ExcludedRoots)+@($Bundle.directory,$Policy.root)
    $null=Assert-CanonicalMeasurementTool $Tools.shell 'pwsh.exe' $toolRoots $Tools.shellHash
    $null=Assert-CanonicalMeasurementTool $Tools.git 'git.exe' $toolRoots $Tools.gitHash
    $null=Assert-CanonicalMeasurementTool $Tools.dotnet 'dotnet.exe' $toolRoots $Tools.dotnetHash
    Assert-CanonicalServiceHubSdkIdentity $Policy $Tools.dotnet $toolRoots $Tools.sdk
    Assert-CanonicalServiceHubSdkSelection $Tree
    Assert-CanonicalMeasurementCandidate $Tree $Config $Authorization $Head
}
function New-CanonicalServiceHubFailure($Capture,[ValidateSet('process-failed','unexpected-diagnostic','invalid-envelope')][string]$Category) {
    # Child output may contain candidate-controlled text. Retain only bounded,
    # observed compiler/package code tokens, never output text or inferred phase.
    $codes=[string[]]@()
    if($Category -cne 'invalid-envelope'){
        $codes=@(@(foreach($stream in @($Capture.Output,$Capture.Diagnostic)){
            if($stream -is [string] -and $stream.Length -le 16384){
                foreach($match in [regex]::Matches($stream,'(?<![A-Za-z0-9_])(?:MSB|NU|CS|NETSDK)[0-9]{4}(?![A-Za-z0-9_])')){$match.Value}
            }
        }) | Sort-Object -CaseSensitive -Unique)
    }
    $exitCode=if($Capture.ExitCode -is [int]){$Capture.ExitCode}else{$null}
    $summary=[ordered]@{version=1;category=$Category;exitCode=$exitCode;phase='unknown';observedCodeCount=@($codes).Count;observedCodes=@($codes|Select-Object -First 8)}
    $json=ConvertTo-Json -InputObject $summary -Compress
    $failure=[InvalidOperationException]::new("Canonical ServiceHub verification failed: $json")
    $failure.Data['IssuePilotCanonicalVerificationDiagnostic']=$json
    return $failure
}
function Invoke-CanonicalServiceHubVerification($Policy,[string]$Tree,[string]$Head,[string]$BaseSha,$Config,[string]$ProviderName,[string[]]$ExcludedRoots) {
    if(!$IsWindows -or (Get-ConfiguredWindowsSandbox $Config) -cne 'mxc' -or $BaseSha -cnotmatch '\A[a-f0-9]{40}\z'){throw 'Canonical ServiceHub verification requires strict Windows MXC and exact base.'}
    Assert-CanonicalServiceHubSdkSelection $Tree
    $excluded=@($Tree)+@($ExcludedRoots)
    $bundle=New-CanonicalProviderBundle $Policy.repository 'verify.ps1' @() $Tree $Head $Policy.root $excluded
    Assert-KnownServiceHubSource $bundle
    $toolRoots=@($excluded)+@($bundle.directory,$Policy.root)
    $shell=Assert-CanonicalMeasurementTool $Policy.shellExecutable 'pwsh.exe' $toolRoots
    $git=Assert-CanonicalMeasurementTool $Policy.gitExecutable 'git.exe' $toolRoots
    $dotnet=Assert-CanonicalMeasurementTool $Policy.dotnetExecutable 'dotnet.exe' $toolRoots
    $sdk=Get-CanonicalServiceHubSdkIdentity $Policy $dotnet $toolRoots
    $tools=[pscustomobject]@{shell=$shell;git=$git;dotnet=$dotnet;sdk=$sdk;shellHash=(Get-FileHash -LiteralPath $shell -Algorithm SHA256).Hash;gitHash=(Get-FileHash -LiteralPath $git -Algorithm SHA256).Hash;dotnetHash=(Get-FileHash -LiteralPath $dotnet -Algorithm SHA256).Hash}
    $authorization=New-AgentCheckoutAuthorization $Tree $Head
    Assert-CanonicalMeasurementBoundary $bundle $Tree $Config $ProviderName $shell $excluded $authorization $Head
    Assert-CanonicalServiceHubRunInputs $bundle $tools $Policy $Tree $Config $authorization $Head $excluded
    $launcher=New-CanonicalServiceHubLauncher $bundle.script $Tree $Head $tools
    $arguments=@('sandbox','--permission-profile',':workspace','--include-managed-config')+@(Get-WindowsSandboxArguments $ProviderName)
    if($ProviderName -ceq 'Codex' -and $Config.codex.profile){$arguments+=@('-p',$Config.codex.profile)}
    $arguments+=@('-C',$Tree,'--',$shell,'-NoProfile','-NonInteractive','-Command',$launcher)
    Test-Cancellation
    $startedAt=[datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    try{
        $capture=Invoke-SandboxProbeProcess $ProviderName $arguments -TimeoutSeconds 1200 -MaxOutputCharacters 16384 -CheckCancellation {Test-Cancellation} -BeforeStart {
            Test-Cancellation
            Assert-CanonicalServiceHubRunInputs $bundle $tools $Policy $Tree $Config $authorization $Head $excluded
        }
        Test-Cancellation
        # Preserve the envelope's original mandatory nonzero/stderr rejection.
        # The exception is diagnostic evidence, never a verification receipt.
        if($capture.ExitCode -ne 0){throw (New-CanonicalServiceHubFailure $capture 'process-failed')}
        if($capture.Diagnostic.Trim()){throw (New-CanonicalServiceHubFailure $capture 'unexpected-diagnostic')}
        try{
            $result=ConvertFrom-RepositoryVerificationEnvelope $capture $Head
            $raw=ConvertFrom-UniquePhaseJson $capture.Output
            if($raw.version -ne 2 -or $result.status -cne 'audit-pending'){throw 'Unexpected canonical ServiceHub verification envelope.'}
        }catch{throw (New-CanonicalServiceHubFailure $capture 'invalid-envelope')}
    }finally{
        # Preserve original candidate/submodule guard, source and tool
        # integrity even after a failed child; no valid receipt on drift.
        Assert-CanonicalServiceHubRunInputs $bundle $tools $Policy $Tree $Config $authorization $Head $excluded
    }
    return @{version=2;source='canonical-servicehub-v1';repository=$Policy.repository;status=$result.status;warnings=$result.warnings;warningsDropped=$result.warningsDropped;head=$Head;base=$BaseSha;adapterHash=$bundle.sha256;check=$Policy.requiredCheck;appId=$Policy.checkAppId;startedAt=$startedAt;canonical=(New-CanonicalServiceHubIdentity $bundle $tools)}
}

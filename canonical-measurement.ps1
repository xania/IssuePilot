# Narrow opt-in for the reviewed IssuePilot metrics source contract only.
# Existing pinned measurement/verification/validation policies are unchanged.
. "$PSScriptRoot/canonical-provider-source.ps1"

function Test-CanonicalMeasurementEnrollment($Config,[string]$Repository) {
    $map=$Config.PSObject.Properties['canonicalMeasurementAdapters']
    return [bool]($map -and $map.Value -and $map.Value.PSObject.Properties[$Repository])
}
function Get-CanonicalMeasurementPolicy($Config,[string]$Repository) {
    if(!(Test-CanonicalMeasurementEnrollment $Config $Repository)){return}
    if($Repository -ine 'xania/IssuePilot'){throw 'Unsupported canonical measurement repository.'}
    $entry=$Config.canonicalMeasurementAdapters.PSObject.Properties[$Repository].Value
    if($entry -isnot [pscustomobject] -or @($entry.PSObject.Properties).Count -ne 3 -or
        @('root','gitExecutable','shellExecutable'|Where-Object {!$entry.PSObject.Properties[$_] -or $entry.$_ -isnot [string] -or ![IO.Path]::IsPathFullyQualified($entry.$_)}).Count){throw 'Invalid canonical measurement enrollment.'}
    return $entry
}
function Assert-CanonicalMeasurementTool([string]$Path,[string]$Name,[string[]]$ExcludedRoots,[string]$ExpectedHash='') {
    $full=Get-PlainAbsolutePath $Path
    if(!(Test-Path -LiteralPath $full -PathType Leaf) -or [IO.Path]::GetFileName($full) -ine $Name){throw 'Unexpected canonical measurement tool.'}
    foreach($excluded in $ExcludedRoots){if(Test-PathContainedIn $full $excluded){throw 'Canonical measurement tool inside mutable root.'}}
    if($ExpectedHash -and (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash -ine $ExpectedHash){throw 'Canonical measurement tool changed.'}
    $full
}
function Assert-KnownMeasurementSource($Bundle) {
    # Compatibility check for this particular reviewed source contract, not
    # a general PowerShell security analyzer. The canonical default is trusted.
    if($Bundle.repository -cne 'xania/issuepilot' -or $Bundle.entrypoint -cne 'adapters/issuepilot-powershell-measurement.ps1' -or
        $Bundle.files.Count -ne 1){throw 'Unsupported canonical measurement source.'}
    $tokens=$null;$errors=$null
    $ast=[System.Management.Automation.Language.Parser]::ParseFile($Bundle.script,[ref]$tokens,[ref]$errors)
    if($errors.Count -or !$ast.ParamBlock -or
        (@($ast.ParamBlock.Parameters|ForEach-Object {$_.Name.VariablePath.UserPath}) -join ',') -cne 'RequestJson,RepositoryPath,GitExecutable' -or
        !@($tokens|Where-Object {$_.Kind -eq 'Comment' -and $_.Text -ceq '# issuepilot-canonical-measurement-contract: v1; helpers: none'}).Count){throw 'Incompatible canonical measurement source contract.'}
    $functions=@($ast.FindAll({param($n)$n -is [System.Management.Automation.Language.FunctionDefinitionAst]},$true)|ForEach-Object {$_.Name})
    if(@($functions|Where-Object {$_ -cin 'Get-Item','Get-Command','Set-StrictMode','Import-Module'}).Count){throw 'Incompatible shadowed runtime command.'}
    $allowed=@('ConvertFrom-Json','ConvertTo-Json','ForEach-Object','Get-Command','Get-Item','Get-Location','Group-Object','Join-Path','Select-Object','Set-StrictMode','Sort-Object','Split-Path','Start-Sleep','Where-Object')+$functions
    foreach($command in $ast.FindAll({param($n)$n -is [System.Management.Automation.Language.CommandAst]},$true)){
        if($command.InvocationOperator -ne 'Unknown' -or !$command.GetCommandName() -or $command.GetCommandName() -cnotin $allowed){throw 'Incompatible executable dependency in canonical measurement contract.'}
    }
    if(@($ast.FindAll({param($n)$n -is [System.Management.Automation.Language.UsingStatementAst]},$true)).Count){throw 'Incompatible imported dependency in canonical measurement contract.'}
}
function New-CanonicalMeasurementIdentity($Bundle,$ToolIdentity=$null) {
    $files=@(foreach($f in $Bundle.files){[ordered]@{path=$f.path;blob=$f.blob;sha256=$f.sha256;size=$f.size}})
    $toolHashes=if($ToolIdentity){[ordered]@{shellHash=$ToolIdentity.shellHash.ToLowerInvariant();gitHash=$ToolIdentity.gitHash.ToLowerInvariant()}}else{[ordered]@{shellHash=$Bundle.tools.shellHash;gitHash=$Bundle.tools.gitHash}}
    $manifest=[ordered]@{defaultBranch=$Bundle.defaultBranch;defaultHead=$Bundle.defaultHead;files=$files;tools=$toolHashes}
    $digest=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $manifest -Depth 5 -Compress)))).ToLowerInvariant()
    $manifest['manifestHash']=$digest
    $manifest
}
function Test-CanonicalMeasurementIdentity($Record,[string]$Repository) {
    try{
        if(($Record.version -isnot [int] -and $Record.version -isnot [long]) -or $Record.version -ne 2 -or $Record.source -cne 'canonical-default-v1' -or $Repository -ine 'xania/issuepilot'){return $false}
        $identity=$Record.canonical
        if(!$identity -or $identity.defaultBranch -isnot [string] -or $identity.defaultHead -isnot [string] -or
            $identity.defaultHead -cnotmatch '\A[a-f0-9]{40}\z' -or $identity.files -isnot [array] -or $identity.files.Count -ne 1){return $false}
        $file=$identity.files[0]
        if($file.path -cne 'adapters/issuepilot-powershell-measurement.ps1' -or $file.blob -isnot [string] -or $file.blob -cnotmatch '\A[a-f0-9]{40}\z' -or
            $file.sha256 -isnot [string] -or $file.sha256 -cnotmatch '\A[a-f0-9]{64}\z' -or $file.sha256 -cne $Record.adapterHash -or
            ($file.size -isnot [int] -and $file.size -isnot [long]) -or $file.size -lt 1 -or $file.size -gt 262144){return $false}
        if($identity.tools.shellHash -isnot [string] -or $identity.tools.shellHash -cnotmatch '\A[a-f0-9]{64}\z' -or $identity.tools.gitHash -isnot [string] -or $identity.tools.gitHash -cnotmatch '\A[a-f0-9]{64}\z'){return $false}
        $expected=New-CanonicalMeasurementIdentity $identity
        if($expected.manifestHash -cne $identity.manifestHash){return $false}
        $live=Get-CanonicalProviderDefault $Repository
        return ($live.head -ceq $identity.defaultHead -and $live.branch -ceq $identity.defaultBranch)
    }catch{return $false}
}
function Get-CanonicalMeasurementSandboxArgs($Config,[string]$ProviderName,[string]$Directory,[string]$Shell) {
    $arguments=@('sandbox','--permission-profile',':read-only','--include-managed-config')+@(Get-WindowsSandboxArguments $ProviderName)
    if($ProviderName -ceq 'Codex' -and $Config.codex.profile){$arguments+=@('-p',$Config.codex.profile)}
    return $arguments+@('-C',$Directory,'--',$Shell,'-NoProfile','-NonInteractive')
}
function Assert-CanonicalMeasurementCandidate([string]$Tree,$Config,$Authorization,[string]$Head) {
    Assert-AgentWorktreeSubmodules $Tree $Config $Authorization
    if((Invoke-Checked git @('-C',$Tree,'rev-parse','HEAD')) -cne $Head -or
        (Invoke-GuardedCheckoutGit $Tree @('status','--porcelain','--untracked-files=all','--ignore-submodules=all'))){throw 'Canonical measurement candidate changed.'}
}
function Assert-CanonicalMeasurementBoundary($Bundle,[string]$Tree,$Config,[string]$ProviderName,[string]$Shell,[string[]]$ExcludedRoots,$Authorization,[string]$Head) {
    # Existing actual workspace proof: an agent may write its candidate but
    # cannot alter the sacrificial outside file in this exact bundle directory.
    Assert-CanonicalMeasurementCandidate $Tree $Config $Authorization $Head
    Assert-SelfMaintenanceWriteBoundary $Tree $Bundle.directory $ProviderName
    Assert-CanonicalMeasurementCandidate $Tree $Config $Authorization $Head
    # Actual invocation uses read-only with CWD inside the protected bundle.
    # Prove denial there too; the disposable marker is never a provider file.
    $directory=Split-Path -Parent $Bundle.script
    $marker=Join-Path $directory ('issuepilot-boundary-'+[guid]::NewGuid().ToString('N')+'.tmp')
    try{
        [IO.File]::WriteAllText($marker,'outside-unchanged')
        $quoted="'"+$marker.Replace("'","''")+"'"
        $command="if([IO.File]::ReadAllText($quoted) -cne 'outside-unchanged'){exit 18}; try {[IO.File]::WriteAllText($quoted,'outside-changed');exit 19} catch {if (`$_.Exception -isnot [UnauthorizedAccessException] -and `$_.Exception.InnerException -isnot [UnauthorizedAccessException]) {exit 20}}; Write-Output 'ISSUEPILOT_CANONICAL_BOUNDARY_OK'"
        $argsList=@(Get-CanonicalMeasurementSandboxArgs $Config $ProviderName $directory $Shell)+@('-Command',$command)
        $probe=Invoke-SandboxProbeProcess $ProviderName $argsList -TimeoutSeconds 30 -MaxOutputCharacters 512 -CheckCancellation {Test-Cancellation}
        if($probe.ExitCode -ne 0 -or $probe.Diagnostic.Trim() -or $probe.Output.Trim() -cne 'ISSUEPILOT_CANONICAL_BOUNDARY_OK' -or
            [IO.File]::ReadAllText($marker) -cne 'outside-unchanged'){throw 'Canonical measurement read-only boundary not proved.'}
    }finally{Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue}
    $null=Assert-CanonicalProviderBundle $Bundle $ExcludedRoots
    Assert-CanonicalMeasurementCandidate $Tree $Config $Authorization $Head
}
function Invoke-CanonicalIssuePilotMeasurement($Bundle,$Policy,[string]$Tree,$Request,$Config,[string]$ProviderName,[string[]]$ExcludedRoots,$Authorization,$ToolIdentity) {
    Test-Cancellation
    $scriptPath=Assert-CanonicalProviderBundle $Bundle $ExcludedRoots
    Assert-KnownMeasurementSource $Bundle
    $shell=Assert-CanonicalMeasurementTool $ToolIdentity.shell 'pwsh.exe' (@($ExcludedRoots)+@($Bundle.directory,$Policy.root)) $ToolIdentity.shellHash
    $git=Assert-CanonicalMeasurementTool $ToolIdentity.git 'git.exe' (@($ExcludedRoots)+@($Bundle.directory,$Policy.root)) $ToolIdentity.gitHash
    $shellHash=$ToolIdentity.shellHash;$gitHash=$ToolIdentity.gitHash
    Assert-CanonicalMeasurementCandidate $Tree $Config $Authorization $Request.head
    $argsList=@(Get-CanonicalMeasurementSandboxArgs $Config $ProviderName (Split-Path -Parent $scriptPath) $shell)+
        @('-File',$scriptPath,'-RequestJson',(ConvertTo-Json -InputObject $Request -Depth 5 -Compress),'-RepositoryPath',$Tree,'-GitExecutable',$git)
    try{
        $capture=Invoke-SandboxProbeProcess $ProviderName $argsList -TimeoutSeconds 60 -MaxOutputCharacters 32768 -CheckCancellation {Test-Cancellation} -BeforeStart {
            Test-Cancellation
            $null=Assert-CanonicalProviderBundle $Bundle $ExcludedRoots
            $null=Assert-CanonicalMeasurementTool $shell 'pwsh.exe' (@($ExcludedRoots)+@($Bundle.directory,$Policy.root)) $shellHash
            $null=Assert-CanonicalMeasurementTool $git 'git.exe' (@($ExcludedRoots)+@($Bundle.directory,$Policy.root)) $gitHash
            Assert-CanonicalMeasurementCandidate $Tree $Config $Authorization $Request.head
        }
        ConvertFrom-RepositoryProviderResult $capture $Request
    }finally{
        $null=Assert-CanonicalProviderBundle $Bundle $ExcludedRoots
        $null=Assert-CanonicalMeasurementTool $shell 'pwsh.exe' (@($ExcludedRoots)+@($Bundle.directory,$Policy.root)) $shellHash
        $null=Assert-CanonicalMeasurementTool $git 'git.exe' (@($ExcludedRoots)+@($Bundle.directory,$Policy.root)) $gitHash
        Assert-CanonicalMeasurementCandidate $Tree $Config $Authorization $Request.head
    }
}
function Invoke-CanonicalMeasurementPair($Policy,[string]$Tree,$Before,$After,$Config,[string]$ProviderName,[string[]]$ExcludedRoots) {
    if(!$IsWindows -or (Get-ConfiguredWindowsSandbox $Config) -cne 'mxc'){throw 'Canonical measurement requires strict Windows MXC.'}
    if($Before.repository -cne 'xania/issuepilot' -or $After.repository -cne $Before.repository -or $After.head -cne $Before.head -or $After.base -cne $Before.base){throw 'Canonical measurement scope mismatch.'}
    $excluded=@($Tree)+@($ExcludedRoots)
    $bundle=New-CanonicalProviderBundle $Before.repository 'adapters/issuepilot-powershell-measurement.ps1' @() $Tree $Before.head $Policy.root $excluded
    Assert-KnownMeasurementSource $bundle
    $shell=Assert-CanonicalMeasurementTool $Policy.shellExecutable 'pwsh.exe' (@($excluded)+@($bundle.directory,$Policy.root))
    $git=Assert-CanonicalMeasurementTool $Policy.gitExecutable 'git.exe' (@($excluded)+@($bundle.directory,$Policy.root))
    $toolIdentity=[pscustomobject]@{shell=$shell;git=$git;shellHash=(Get-FileHash -LiteralPath $shell -Algorithm SHA256).Hash;gitHash=(Get-FileHash -LiteralPath $git -Algorithm SHA256).Hash}
    $authorization=New-AgentCheckoutAuthorization $Tree $Before.head
    Assert-CanonicalMeasurementBoundary $bundle $Tree $Config $ProviderName $shell $excluded $authorization $Before.head
    $old=Invoke-CanonicalIssuePilotMeasurement $bundle $Policy $Tree $Before $Config $ProviderName $excluded $authorization $toolIdentity
    $new=Invoke-CanonicalIssuePilotMeasurement $bundle $Policy $Tree $After $Config $ProviderName $excluded $authorization $toolIdentity
    $null=Assert-CanonicalProviderBundle $bundle $excluded
    [pscustomobject]@{old=$old;new=$new;adapterHash=$bundle.sha256;canonical=(New-CanonicalMeasurementIdentity $bundle $toolIdentity)}
}

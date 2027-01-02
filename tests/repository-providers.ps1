$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../repository-providers.ps1"
. "$PSScriptRoot/../verification.ps1"
. "$PSScriptRoot/../workspace.ps1"
$root=(New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-providers-'+[guid]::NewGuid().ToString('N')))).FullName
function Assert-Rejected([scriptblock]$Action){$caught=$false;try{& $Action|Out-Null}catch{$caught=$true};if(!$caught){throw 'Expected provider rejection'}}
function Invoke-Checked($File,$ArgsList){$result=@(& $File @ArgsList);if($LASTEXITCODE){throw 'Fixture Git failed'};return ($result -join [Environment]::NewLine)}
function Invoke-GuardedCheckoutGit($Tree,$ArgsList){Invoke-Checked git (@('-C',$Tree)+$ArgsList)}
function Get-ConfiguredWindowsSandbox($Config){'mxc'}
function New-AgentCheckoutAuthorization($Tree,$Head){[pscustomobject]@{Tree=$Tree;Head=$Head}}
function Assert-AgentWorktreeSubmodules($Tree,$Config,$Authorization){if((Invoke-Checked git @('-C',$Tree,'rev-parse','HEAD')) -cne $Authorization.Head){throw 'Candidate mismatch'}}
function Get-WindowsSandboxArguments($Provider){@()}
function Get-LocalAgentShell{(Get-Process -Id $PID).Path}
function Test-Cancellation {}
# Only the native sandbox process boundary is mocked; actual registered fixtures execute
# in their candidate Git worktree and use the public protocol. No model calls.
function Invoke-SandboxProbeProcess($Provider,$Arguments,[int]$TimeoutSeconds,[int]$MaxOutputCharacters,[scriptblock]$CheckCancellation,[scriptblock]$BeforeStart){
    if($TimeoutSeconds -ne 60 -or $MaxOutputCharacters -ne 32768 -or ':read-only' -cnotin $Arguments){throw 'Provider runtime or sandbox weakened'}
    & $BeforeStart
    if($fixtureMode -eq 'timeout'){throw 'MXC command timed out.'}
    if($fixtureMode -eq 'oversized'){return [pscustomobject]@{ExitCode=0;Diagnostic='';Output=('x'*32769)}}
    $index=[Array]::IndexOf($Arguments,'-C');$dir=$Arguments[$index+1]
    $file=$Arguments[-3];$requestJson=$Arguments[-1]
    Push-Location -LiteralPath $dir
    try{
        $result=& $file -RequestJson $requestJson
        return [pscustomobject]@{ExitCode=0;Diagnostic='';Output=($result -join [Environment]::NewLine)}
    }finally{Pop-Location}
}
try{
    $tree=Join-Path $root 'candidate'
    $null=Invoke-Checked git @('init','-q','-b','main',$tree)
    $null=Invoke-Checked git @('-C',$tree,'config','user.name','Fixture')
    $null=Invoke-Checked git @('-C',$tree,'config','user.email','fixture@example.invalid')
    @('method Existing: if','method Deleted: while')|Set-Content "$tree/logic.txt"
    @('module A','module B','A->B')|Set-Content "$tree/graph.txt"
    $null=Invoke-Checked git @('-C',$tree,'add','.')
    $null=Invoke-Checked git @('-C',$tree,'commit','-qm','base')
    $base=Invoke-Checked git @('-C',$tree,'rev-parse','HEAD')
    @('method Existing: if && while case','method New: if while case')|Set-Content "$tree/logic.txt"
    @('module A','module B','module C','A->B','A->C','B->A')|Set-Content "$tree/graph.txt"
    $null=Invoke-Checked git @('-C',$tree,'add','.')
    $null=Invoke-Checked git @('-C',$tree,'commit','-qm','head')
    $head=Invoke-Checked git @('-C',$tree,'rev-parse','HEAD')
    foreach($name in 'branches','edges'){
        $path=(Copy-Item -LiteralPath "$PSScriptRoot/fixtures/measurement-$name.ps1" -Destination "$root/$name.ps1" -PassThru).FullName
        $cfg=[pscustomobject]@{codex=[pscustomobject]@{profile=$null};measurementAdapters=[pscustomobject]@{"fixture/$name"=[pscustomobject]@{script=$path;sha256=(Get-FileHash $path).Hash.ToLowerInvariant()}}}
        $fixtureMode=''
        if(!$IsWindows){
            # Parser and comparison run on any CI platform; native sandbox is Windows only.
            $paths=@('logic.txt','graph.txt')
            $results=@(foreach($revision in $base,$head){
                $request=New-RepositoryProviderRequest "fixture/$name" $base $head $revision $paths 'measure' 'final'
                Push-Location -LiteralPath $tree
                try{$output=& $path -RequestJson ($request|ConvertTo-Json -Compress -Depth 5)}finally{Pop-Location}
                ConvertFrom-RepositoryProviderResult ([pscustomobject]@{ExitCode=0;Diagnostic='';Output=$output}) $request
            })
            $evidence=@{status='measured';comparisons=@(Compare-RepositoryMeasurements $results[0] $results[1])}
        }else{$evidence=Get-RepositoryMeasurementEvidence $cfg "fixture/$name" $tree $base $head 'Codex' @()}
        if($evidence.status -cne 'measured'){throw "Fixture provider did not measure: $name $($evidence.reason)"}
        if($name -eq 'branches'){
            $existing=@($evidence.comparisons|Where-Object subject -ceq 'Existing')[0]
            $newMetric=@($evidence.comparisons|Where-Object subject -ceq 'New')[0]
            $deletedMetric=@($evidence.comparisons|Where-Object subject -ceq 'Deleted')[0]
            if($newMetric.state -cne 'new' -or $null -ne $newMetric.baseValue -or $newMetric.headValue -ne 4 -or !$newMetric.warning -or $null -ne $newMetric.delta){throw 'New metric must not access missing base or invent a zero delta'}
            if($deletedMetric.state -cne 'deleted' -or $deletedMetric.baseValue -ne 2 -or $null -ne $deletedMetric.headValue -or $deletedMetric.warning -or $null -ne $deletedMetric.delta){throw 'Deleted metric must not access missing head or invent a zero delta'}
            if($existing.delta -ne 3 -or !$existing.warning -or @($evidence.comparisons|Where-Object state -ceq 'new').Count -ne 1 -or @($evidence.comparisons|Where-Object state -ceq 'deleted').Count -ne 1){throw 'Incorrect complexity deltas'}
        }else{
            $cycles=@($evidence.comparisons|Where-Object id -ceq 'fixture-two-node-cycles')[0]
            $modules=@($evidence.comparisons|Where-Object id -ceq 'fixture-modules')[0]
            if($cycles.delta -ne 1 -or !$cycles.warning -or $modules.delta -ne 1 -or @($evidence.comparisons|Where-Object {$_.id -ceq 'fixture-edge' -and $_.state -ceq 'new'}).Count -ne 2){throw 'Incorrect graph comparison'}
        }
        foreach($failure in 'timeout','oversized'){
            $fixtureMode=$failure
            $unknown=Get-RepositoryMeasurementEvidence $cfg "fixture/$name" $tree $base $head 'Codex' @()
            if($unknown.status -cne 'not-measured' -or $unknown.comparisons.Count){throw 'Provider failure fabricated measurement'}
        }
    }
    $missing=Get-RepositoryMeasurementEvidence ([pscustomobject]@{}) 'fixture/missing' $tree $base $head 'Codex' @()
    if($missing.status -cne 'not-measured' -or $missing.reason -cne 'no-provider'){throw 'Missing provider not advisory unknown'}
    $bad=[pscustomobject]@{validationAdapters=[pscustomobject]@{'fixture/invalid'='invalid'}}
    if(Get-RepositoryProviderPolicy $bad 'fixture/unrelated' 'validationAdapters'){throw 'Unrelated provider leaks'}
    Assert-Rejected {Get-RepositoryProviderPolicy $bad 'fixture/invalid' 'validationAdapters'}
    Assert-Rejected {New-RepositoryProviderRequest 'fixture/invalid' $base $head $head @('../escape') 'measure' 'final'}

    $validator=(Copy-Item -LiteralPath "$PSScriptRoot/fixtures/validation-provider.ps1" -Destination "$root/validator.ps1" -PassThru).FullName
    $validationCfg=[pscustomobject]@{codex=[pscustomobject]@{profile=$null};validationAdapters=[pscustomobject]@{'fixture/validator'=[pscustomobject]@{script=$validator;sha256=(Get-FileHash $validator).Hash.ToLowerInvariant();phases=@('before-agent','before-publish')}}}
    Invoke-RepositoryValidationPhase $validationCfg 'fixture/unrelated' $tree $base $head 'before-publish' 'Codex' @()
    if($IsWindows){
        $fixtureMode=''
        Invoke-RepositoryValidationPhase $validationCfg 'fixture/validator' $tree $base $head 'before-agent' 'Codex' @()
        Assert-Rejected {Invoke-RepositoryValidationPhase $validationCfg 'fixture/validator' $tree $base $head 'before-publish' 'Codex' @()}
        # A changed trusted-copy hash is a mandatory hold, not a silent no-op.
        Add-Content -LiteralPath $validator '# changed'
        Assert-Rejected {Invoke-RepositoryValidationPhase $validationCfg 'fixture/validator' $tree $base $head 'before-agent' 'Codex' @()}
    }
    # The actual ordinary wrapper must not touch unrelated or IssuePilot
    # configuration, and must fail before a model on bad registration.
    $ordinaryBad=[pscustomobject]@{validationAdapters=[pscustomobject]@{'fixture/invalid'='invalid';'xania/IssuePilot'='invalid'}}
    Assert-OrdinaryRepositoryValidatorRegistration $ordinaryBad 'fixture/unrelated' @($tree)
    Assert-OrdinaryRepositoryValidatorRegistration $ordinaryBad 'xania/IssuePilot' @($tree)
    Invoke-OrdinaryRepositoryValidationPhase $ordinaryBad 'fixture/unrelated' $tree $base $head 'before-agent' 'Codex' @($tree)
    Invoke-OrdinaryRepositoryValidationPhase $ordinaryBad 'xania/IssuePilot' $tree $base $head 'before-publish' 'Codex' @($tree)
    Assert-Rejected {Assert-OrdinaryRepositoryValidatorRegistration $ordinaryBad 'fixture/invalid' @($tree)}
    if($IsWindows){
        $validator=(Copy-Item -LiteralPath "$PSScriptRoot/fixtures/validation-provider.ps1" -Destination "$root/ordinary-validator.ps1" -PassThru).FullName
        $ordinary=[pscustomobject]@{codex=[pscustomobject]@{profile=$null};validationAdapters=[pscustomobject]@{'fixture/ordinary'=[pscustomobject]@{script=$validator;sha256=(Get-FileHash $validator).Hash.ToLowerInvariant();phases=@('before-agent','before-publish')}}}
        Assert-OrdinaryRepositoryValidatorRegistration $ordinary 'fixture/ordinary' @($tree)
        Assert-Rejected {Assert-OrdinaryRepositoryValidatorRegistration $ordinary 'fixture/ordinary' @($root)}
        Invoke-OrdinaryRepositoryValidationPhase $ordinary 'fixture/ordinary' $tree $base $head 'before-agent' 'Codex' @($tree)
        $held=$false
        try{Invoke-OrdinaryRepositoryValidationPhase $ordinary 'fixture/ordinary' $tree $base $head 'before-publish' 'Codex' @($tree)}catch{$held=Test-SelfMaintenanceIsolationError $_}
        if(!$held){throw 'Ordinary validator denial lacks terminal technical hold classification'}
        $passValidator=Join-Path $root 'ordinary-pass-validator.ps1'
        $providerText=[IO.File]::ReadAllText("$PSScriptRoot/fixtures/validation-provider.ps1")
        $providerText.Replace('$status=if($r.phase -ceq ''before-publish''){''hold''}else{''pass''}','$status=''pass''')|Set-Content -LiteralPath $passValidator
        $ordinary.validationAdapters.'fixture/ordinary'=[pscustomobject]@{script=$passValidator;sha256=(Get-FileHash $passValidator).Hash.ToLowerInvariant();phases=@('before-agent','before-publish')}
        Assert-OrdinaryRepositoryValidatorRegistration $ordinary 'fixture/ordinary' @($tree)
        Invoke-OrdinaryRepositoryValidationPhase $ordinary 'fixture/ordinary' $tree $base $head 'before-publish' 'Codex' @($tree)
        $ordinary.validationAdapters.'fixture/ordinary'=[pscustomobject]@{script=$validator;sha256=(Get-FileHash $validator).Hash.ToLowerInvariant();phases=@('before-agent','before-publish')}
        Add-Content -LiteralPath $validator '# tampered'
        Assert-Rejected {Assert-OrdinaryRepositoryValidatorRegistration $ordinary 'fixture/ordinary' @($tree)}
    }
    # Actual worker call sites are ordered before checkout/model/publication;
    # do not run worker startup or any protected self-maintenance operation.
    $worker=[IO.File]::ReadAllText((Join-Path "$PSScriptRoot/.." 'worker.ps1'))
    $registration=$worker.IndexOf('Assert-OrdinaryRepositoryValidatorRegistration $cfg $repo')
    $checkout=$worker.IndexOf('$local=Sync-Repository')
    $beforeAgent=$worker.IndexOf("Invoke-OrdinaryRepositoryValidationPhase "+'$cfg $repo $worktree $baseSha $implementationStartHead'+" 'before-agent'")
    $model=$worker.IndexOf('. "$PSScriptRoot/implementation.ps1"')
    $beforePublish=$worker.IndexOf("Invoke-OrdinaryRepositoryValidationPhase "+'$cfg $repo $worktree $baseSha $verifiedHead'+" 'before-publish'")
    $publish=$worker.IndexOf('Publish-VerifiedImplementation $worktree')
    if($registration -lt 0 -or $checkout -lt $registration -or $beforeAgent -lt $checkout -or $model -lt $beforeAgent -or $beforePublish -lt $model -or $publish -lt $beforePublish){throw 'Ordinary worker validator phases are not ordered'}
    'PASS: ordinary validator registration/phase routing, unrelated no-op, tamper/hold classification and worker source ordering.'
    $reportPath=Join-Path $root "fixture!missing!1.measurement-$head.json"
    $missing|ConvertTo-Json -Depth 8|Set-Content -LiteralPath $reportPath
    $report=@(Get-RepositoryMeasurementReport $root)
    if($report.Count -ne 1 -or $report[0].notMeasured -ne 1 -or $report[0].measured -ne 0 -or $report[0].measurements -ne 0){throw 'Incorrect read-only report'}
    $ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../common.ps1",[ref]$null,[ref]$null)
    $fn=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Read-BoundedSandboxOutput'},$true)
    . ([scriptblock]::Create($fn.Extent.Text))
    foreach($limit in 128,2048){
        $psi=[Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        $psi.CreateNoWindow=$true;$psi.UseShellExecute=$false
        $psi.RedirectStandardOutput=$psi.RedirectStandardError=$true
        foreach($argument in '-NoProfile','-NonInteractive','-Command',"Write-Output ('x'*1000)"){$psi.ArgumentList.Add($argument)}
        $proc=[Diagnostics.Process]::Start($psi)
        try{
            if($limit -eq 128){Assert-Rejected {Read-BoundedSandboxOutput $proc $limit 5 {}}}
            else{$bounded=Read-BoundedSandboxOutput $proc $limit 5 {};if($bounded.Output.Trim().Length -ne 1000 -or $bounded.ExitCode -ne 0){throw 'Bounded stream reader failure'}}
        }finally{if(!$proc.HasExited){$proc.Kill($true);$null=$proc.WaitForExit(5000)};$proc.Dispose()}
    }

    $localScript=Copy-Item -LiteralPath "$PSScriptRoot/fixtures/measurement-branches.ps1" -Destination "$tree/evil.ps1" -PassThru
    $untrusted=[pscustomobject]@{script=$localScript.FullName;sha256=(Get-FileHash $localScript.FullName).Hash.ToLowerInvariant()}
    Assert-Rejected {Assert-TrustedVerificationScript $untrusted @($tree)}
    'PASS: two independent repository-owned providers, exact base/head metric delta, new/deleted symbols, edges/cycles/modules, unknown, trust, output bounds and malformed registration.'
}finally{
    $resolved=[IO.Path]::GetFullPath($root);$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -match '^issuepilot-providers-[a-f0-9]{32}$'){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

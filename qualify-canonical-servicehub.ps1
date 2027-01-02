#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Reference,
    [Parameter(Mandatory)][ValidatePattern('\A[a-f0-9]{40}\z')][string]$Head,
    [Parameter(Mandatory)][ValidatePattern('\A[a-f0-9]{40}\z')][string]$Base,
    [Parameter(Mandatory)][string]$ProviderRoot,
    [Parameter(Mandatory)][string]$ShellExecutable,
    [Parameter(Mandatory)][string]$GitExecutable,
    [Parameter(Mandatory)][string]$DotnetExecutable,
    [Parameter(Mandatory)][string]$SdkRoot
)
# Operator only: invoke from the trusted installed IssuePilot default branch.
# No arbitrary commands, configuration path overrides, workflow or receipt writes.
$ErrorActionPreference='Stop'
$qualificationHelpersLoaded=$false
try{
    $ConfigPath=Join-Path $PSScriptRoot 'implement.local.json'
    $Provider='Codex'
    . "$PSScriptRoot/common.ps1"
    . "$PSScriptRoot/workspace.ps1"
    . "$PSScriptRoot/verification.ps1"
    . "$PSScriptRoot/cancellation.ps1"
    . "$PSScriptRoot/canonical-qualification.ps1"
    $qualificationHelpersLoaded=$true
    if(!$IsWindows -or $windowsSandbox -cne 'mxc' -or $selectedProvider -cne 'Codex' -or 'xania' -cnotin @($cfg.owners)){
        throw 'Canonical qualification requires the trusted Codex MXC configuration.'
    }
    $referencePath=Get-PlainAbsolutePath $Reference
    $installed=Get-PlainAbsolutePath $PSScriptRoot
    $liveRoots=@($root,$state,$locks,$installed)
    foreach($live in $liveRoots){
        if((Test-PathContainedIn $referencePath $live) -or (Test-PathContainedIn $live $referencePath)){throw 'Qualification reference overlaps live dispatcher roots.'}
    }
    $providerPath=Get-PlainAbsolutePath $ProviderRoot
    $parent=Join-Path ([Environment]::GetFolderPath('UserProfile')) 'IssuePilot-qualifications'
    $context=New-CanonicalQualificationRun $parent (@($liveRoots)+@($referencePath,$providerPath,$ShellExecutable,$GitExecutable,$DotnetExecutable,$SdkRoot))
    $cancel=$context.cancel
    $script:LogFile=$context.log
    # Common imports do not initialize a dispatcher lock directory. Only the
    # operator's isolated context is used below; the actual configuration file
    # and the live global lock/ledger directory are never written.
    $state=$context.state;$root=$context.root;$locks=$context.locks
    $usagePauseFile=Join-Path $locks 'codex-usage-pause.json'
    $cfg.stateDirectory=$state;$cfg.cloneRoot=$root
    Write-Host "Qualification run: $($context.run)"
    Write-Host "To cancel, create: $cancel"
    Test-Cancellation
    $installation=Get-CanonicalProviderDefault 'xania/IssuePilot'
    if((Invoke-GuardedCheckoutGit $installed @('rev-parse','HEAD')) -cne $installation.head -or
        (Invoke-GuardedCheckoutGit $installed @('status','--porcelain','--untracked-files=no'))){throw 'Installed dispatcher is not the clean canonical default.'}
    $existing=Get-RepositoryVerification $cfg 'xania/ServiceHub'
    if(!$existing -or (Test-CanonicalServiceHubPolicy $existing)){throw 'Qualification requires the existing pinned CI binding before canonical enrollment.'}
    $enrollment=[pscustomobject]@{root=$providerPath;shellExecutable=$ShellExecutable;gitExecutable=$GitExecutable;dotnetExecutable=$DotnetExecutable;sdkRoot=$SdkRoot;
        requiredCheck=$existing.requiredCheck;checkAppId=$existing.checkAppId}
    $map=[pscustomobject]@{'xania/ServiceHub'=$enrollment}
    if($cfg.PSObject.Properties['canonicalVerificationAdapters']){$cfg.canonicalVerificationAdapters=$map}
    else{$cfg|Add-Member -NotePropertyName canonicalVerificationAdapters -NotePropertyValue $map}
    $policy=Get-CanonicalServiceHubVerificationPolicy $cfg 'xania/ServiceHub'
    $excluded=@($liveRoots)+@($context.run,$referencePath)
    $resolved=Get-Command $cfg.codex.executable -ErrorAction Stop
    if($resolved.CommandType -notin 'Application','ExternalScript'){throw 'Unexpected trusted sandbox executable.'}
    $null=Get-TrustedSandboxProbeExecutable $resolved.Source $excluded
    $null=Assert-CanonicalMeasurementTool $ShellExecutable 'pwsh.exe' $excluded
    $null=Assert-CanonicalMeasurementTool $GitExecutable 'git.exe' $excluded
    $trustedDotnet=Assert-CanonicalMeasurementTool $DotnetExecutable 'dotnet.exe' $excluded
    $null=Get-CanonicalServiceHubSdkIdentity $policy $trustedDotnet $excluded
    # The reference is owner-supplied immutable data, never a live worktree.
    # Make a transfer-only isolated clone and populate using the existing
    # guarded detached worktree routine; do not modify the original Git metadata.
    $referenceAuthorization=New-AgentCheckoutAuthorization $referencePath $Head
    Assert-CanonicalMeasurementCandidate $referencePath $cfg $referenceAuthorization $Head
    if((Get-GitHubRepository (Invoke-GuardedCheckoutGit $referencePath @('remote','get-url','origin'))) -ine 'xania/ServiceHub'){
        throw 'Qualification reference is not canonical ServiceHub.'
    }
    if((Invoke-GuardedCheckoutGit $referencePath @('cat-file','-t',$Base)) -cne 'commit'){throw 'Qualification base unavailable.'}
    $null=Invoke-GuardedCheckoutGit $referencePath @('merge-base','--is-ancestor',$Base,$Head)
    Test-Cancellation
    $clone=Join-Path $root 'ServiceHub'
    $null=Invoke-Checked git @('clone','--no-local','--no-checkout','--no-recurse-submodules','--',$referencePath,$clone)
    Assert-CanonicalMeasurementCandidate $referencePath $cfg $referenceAuthorization $Head
    $null=Invoke-GuardedCheckoutGit $clone @('remote','set-url','origin','https://github.com/xania/ServiceHub.git')
    if((Invoke-GuardedCheckoutGit $clone @('cat-file','-t',$Head)) -cne 'commit' -or (Invoke-GuardedCheckoutGit $clone @('cat-file','-t',$Base)) -cne 'commit'){throw 'Isolated qualification objects unavailable.'}
    $null=Invoke-GuardedCheckoutGit $clone @('merge-base','--is-ancestor',$Base,$Head)
    Test-Cancellation
    $worktree=Join-Path $context.run 'candidate'
    Open-GuardedDetachedWorktree $clone $worktree $Head $cfg
    Test-Cancellation
    # The operator marker/state/log are outside the candidate but inside the
    # same run root. Prove their write boundary separately from provider bundle
    # protection; a candidate cannot obtain cancellation or receipt authority.
    Assert-SelfMaintenanceWriteBoundary $worktree $context.run 'Codex'
    $null=Assert-CanonicalQualificationDirectory $context.run
    Test-Cancellation
    $record=Invoke-CanonicalServiceHubVerification $policy $worktree $Head $Base $cfg 'Codex' $excluded
    Test-Cancellation
    $null=Assert-CanonicalQualificationDirectory $context.run
    if(!(Test-RepositoryVerificationRecord $record $policy $Head $Base)){throw 'Qualification record freshness check failed.'}
    $summary=ConvertTo-CanonicalQualificationSummary $record
    Test-Cancellation
    $summary|ConvertTo-Json -Depth 5 -Compress
}catch{
    # Never print failure text, child output, configuration or full receipt.
    if($qualificationHelpersLoaded){
        ConvertTo-CanonicalQualificationFailure $_|ConvertTo-Json -Depth 5 -Compress
    }else{
        [ordered]@{version=1;status='failed';category='qualification-stopped';receiptPersisted=$false;mergeAuthorized=$false}|ConvertTo-Json -Compress
    }
    exit 1
}
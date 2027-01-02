# Owner-only local sandbox qualification helpers. No workflow/model authority.
function Assert-CanonicalQualificationDirectory([string]$Path) {
    $full=Get-PlainAbsolutePath $Path
    if(!(Test-Path -LiteralPath $full -PathType Container)){throw 'Qualification directory unavailable.'}
    $owner=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $acl=Get-Acl -LiteralPath $full -ErrorAction Stop
    if($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -cne $owner){throw 'Qualification directory is not owner-controlled.'}
    $trusted=@($owner,'S-1-5-18','S-1-5-32-544')
    $writeRights=[Security.AccessControl.FileSystemRights]::Write -bor [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    foreach($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])){
        if($rule.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
            ($rule.FileSystemRights -band $writeRights) -and $rule.IdentityReference.Value -cnotin $trusted){throw 'Qualification directory has untrusted write access.'}
    }
    $full
}
function New-CanonicalQualificationRun([string]$Parent,[string[]]$ExcludedRoots) {
    if(!$IsWindows -or ![IO.Path]::IsPathFullyQualified($Parent)){throw 'Qualification requires an absolute Windows owner directory.'}
    $parentPath=[IO.Path]::GetFullPath($Parent)
    if($parentPath -ine $Parent){throw 'Unexpected qualification directory spelling.'}
    foreach($excluded in $ExcludedRoots){
        if((Test-PathContainedIn $parentPath $excluded) -or (Test-PathContainedIn $excluded $parentPath)){throw 'Qualification directory overlaps protected or mutable root.'}
    }
    $null=Assert-CanonicalQualificationDirectory (Split-Path -Parent $parentPath)
    if(!(Test-Path -LiteralPath $parentPath)){$null=New-Item -ItemType Directory -Path $parentPath -ErrorAction Stop}
    $parentPath=Assert-CanonicalQualificationDirectory $parentPath
    $run=Join-Path $parentPath ('run-'+[guid]::NewGuid().ToString('N'))
    $null=New-Item -ItemType Directory -Path $run -ErrorAction Stop
    $run=Assert-CanonicalQualificationDirectory $run
    foreach($name in 'state','clones','locks'){
        $path=Join-Path $run $name
        $null=New-Item -ItemType Directory -Path $path -ErrorAction Stop
        $null=Assert-CanonicalQualificationDirectory $path
    }
    [pscustomobject]@{run=$run;state=(Join-Path $run 'state');root=(Join-Path $run 'clones');locks=(Join-Path $run 'locks');cancel=(Join-Path $run 'cancel');log=(Join-Path $run 'qualification.log')}
}
function ConvertTo-CanonicalQualificationSummary($Record) {
    # Not a receipt: no verification start instant, CI authorization, adapter
    # proof fields or raw warnings are emitted; only an operator display.
    [ordered]@{version=1;status='qualified';verificationStatus=$Record.status;head=$Record.head;base=$Record.base;
        defaultHead=$Record.canonical.defaultHead;blob=$Record.canonical.files[0].blob;sourceHash=$Record.canonical.files[0].sha256;
        manifestHash=$Record.canonical.manifestHash;sdkVersion=$Record.canonical.sdk.version;sdkRootHash=$Record.canonical.sdk.pathHash;
        warningCount=@($Record.warnings).Count;warningsDropped=$Record.warningsDropped;
        observedWarningCodes=@($Record.warnings|ForEach-Object code|Where-Object {$_ -cmatch '\A(?:NU190[0-4]|SH1001)\z'}|Sort-Object -CaseSensitive -Unique);
        receiptPersisted=$false;mergeAuthorized=$false}
}
function ConvertTo-CanonicalQualificationFailure($Failure) {
    $summary=[ordered]@{version=1;status='failed';category='qualification-stopped';receiptPersisted=$false;mergeAuthorized=$false}
    if($Failure.Exception.Message -ceq 'Cancellation requested.'){$summary.category='cancelled';return $summary}
    $raw=$Failure.Exception.Data['IssuePilotCanonicalVerificationDiagnostic']
    if($raw -isnot [string] -or $raw.Length -gt 1024){return $summary}
    try{
        $data=ConvertFrom-UniquePhaseJson $raw
        if($data.version -ne 1 -or $data.category -cnotin 'process-failed','unexpected-diagnostic','invalid-envelope' -or $data.phase -cne 'unknown' -or
            ($null -ne $data.exitCode -and $data.exitCode -isnot [int] -and $data.exitCode -isnot [long]) -or
            ($data.observedCodeCount -isnot [int] -and $data.observedCodeCount -isnot [long]) -or $data.observedCodeCount -lt 0 -or $data.observedCodeCount -gt 10000 -or
            $data.observedCodes -isnot [array] -or $data.observedCodes.Count -gt 8 -or $data.observedCodes.Count -gt $data.observedCodeCount -or
            @($data.observedCodes|Where-Object {$_ -isnot [string] -or $_ -cnotmatch '\A(?:MSB|NU|CS|NETSDK)[0-9]{4}\z'}).Count){return $summary}
        $summary.category=$data.category;$summary['exitCode']=$data.exitCode;$summary['phase']='unknown';$summary['observedCodeCount']=$data.observedCodeCount;$summary['observedCodes']=@($data.observedCodes)
    }catch{}
    $summary
}
#requires -Version 7.0
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if(!$IsWindows){Write-Host 'Canonical qualification fixture requires Windows.';exit 0}
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-qualification-test-'+[guid]::NewGuid().ToString('N'))
function New-OwnerControlledQualificationFixtureDirectory([string]$Path){
    # The hosted runner may have Administrators as its token default owner.
    # Inheriting the parent's DACL does not inherit its owner SID. Supply the
    # exact owner and protected DACL atomically for each disposable test dir.
    $full=[IO.Path]::GetFullPath($Path)
    $fixtureFull=[IO.Path]::GetFullPath($fixture)
    if($full -ine $fixtureFull -and !$full.StartsWith($fixtureFull+[IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase)){throw 'Fixture directory escaped its disposable root.'}
    if(Test-Path -LiteralPath $full){throw 'Fixture directory unexpectedly exists.'}
    $owner=[Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl=[Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner($owner);$acl.SetAccessRuleProtection($true,$false)
    $inherit=[Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($owner,[Security.AccessControl.FileSystemRights]::FullControl,$inherit,[Security.AccessControl.PropagationFlags]::None,[Security.AccessControl.AccessControlType]::Allow))
    $directory=[IO.DirectoryInfo]::new($full)
    [IO.FileSystemAclExtensions]::Create($directory,$acl)
    # Check the actual on-disk owner and ACL; never substitute an identity
    # or relax the production verifier to accommodate the hosted runner.
    $actual=Get-Acl -LiteralPath $full -ErrorAction Stop
    if($actual.GetOwner([Security.Principal.SecurityIdentifier]).Value -cne $owner.Value -or !$actual.AreAccessRulesProtected -or
        @($actual.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|Where-Object {$_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -cne $owner.Value}).Count){throw 'Fixture owner-only directory creation did not establish the expected identity.'}
    return $directory
}
function Assert-Rejected([scriptblock]$Work,[string]$Message){$caught=$null;try{& $Work|Out-Null}catch{$caught=$_.Exception.Message};if(!$caught -or ($Message -and $caught -cne $Message)){throw 'Expected qualification rejection.'}}
try{
    if($env:CODEX_WINDOWS_SANDBOX_PACKAGE_FAMILY){
        # Preserve strict MXC's actual inherited ACL and its denial test.
        $null=New-Item -ItemType Directory -Path $fixture
    }else{
        $null=New-OwnerControlledQualificationFixtureDirectory $fixture
    }
    $ConfigPath=Join-Path $fixture 'config.json'
    $testConfig=Get-Content "$PSScriptRoot/../implement.example.json" -Raw|ConvertFrom-Json
    $testConfig.provider='Codex';$testConfig.windowsSandbox='mxc';$testConfig.cloneRoot=Join-Path $fixture 'unused-clones';$testConfig.stateDirectory=Join-Path $fixture 'unused-state'
    $testConfig|ConvertTo-Json -Depth 8|Set-Content -LiteralPath $ConfigPath
    $Provider='Codex'
    . "$PSScriptRoot/../common.ps1"
    . "$PSScriptRoot/../workspace.ps1"
    . "$PSScriptRoot/../verification.ps1"
    . "$PSScriptRoot/../cancellation.ps1"
    . "$PSScriptRoot/../canonical-qualification.ps1"
    # Exercise the exact production ACL predicate using Windows security
    # descriptors without writing another owner's SID onto any filesystem.
    $owner=[Security.Principal.WindowsIdentity]::GetCurrent().User
    $descriptor=[Security.AccessControl.DirectorySecurity]::new()
    $descriptor.SetOwner($owner);$descriptor.SetAccessRuleProtection($true,$false)
    $descriptor.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($owner,'FullControl','Allow'))
    Assert-CanonicalQualificationAcl $descriptor $owner.Value
    foreach($trustedSid in 'S-1-5-18','S-1-5-32-544'){
        $descriptor.SetOwner([Security.Principal.SecurityIdentifier]::new($trustedSid))
        Assert-CanonicalQualificationAcl $descriptor $owner.Value -TrustedAncestor
        Assert-Rejected {Assert-CanonicalQualificationAcl $descriptor $owner.Value} 'Qualification directory is not owner-controlled.'
    }
    $untrusted=[Security.Principal.SecurityIdentifier]::new('S-1-5-21-0-0-0-65534')
    $descriptor.SetOwner($untrusted)
    Assert-Rejected {Assert-CanonicalQualificationAcl $descriptor $owner.Value -TrustedAncestor} 'Qualification ancestor has untrusted owner.'
    $descriptor.SetOwner($owner)
    $descriptor.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($untrusted,'Write','Allow'))
    Assert-Rejected {Assert-CanonicalQualificationAcl $descriptor $owner.Value -TrustedAncestor} 'Qualification directory has untrusted write access.'
    Assert-Rejected {Assert-CanonicalQualificationAcl $descriptor $owner.Value} 'Qualification directory has untrusted write access.'
    if(!$env:CODEX_WINDOWS_SANDBOX_PACKAGE_FAMILY){
        # Real disposable directory with untrusted/unmapped SID (no credentials
        # or sensitive data, no effective grant to any known principal).
        $bad=Join-Path $fixture 'untrusted-write'
        [IO.FileSystemAclExtensions]::Create([IO.DirectoryInfo]::new($bad),$descriptor)
        Assert-Rejected {New-CanonicalQualificationRun (Join-Path $bad 'qualification') @()} 'Qualification directory has untrusted write access.'
        if(Test-Path -LiteralPath (Join-Path $bad 'qualification')){throw 'Untrusted ancestor allocated qualification state.'}
        # Ordinary default owner/inherited ACL is not acceptable for a
        # pre-existing qualification root, even under a trusted ancestor.
        $inherited=Join-Path $fixture 'inherited-root'
        $null=New-Item -ItemType Directory -Path $inherited
        $rejection=$null
        try{New-CanonicalQualificationRun $inherited @()|Out-Null}catch{$rejection=$_.Exception.Message}
        if($rejection -cnotin 'Qualification directory is not owner-controlled.','Qualification directory inherits access rules.' -or @(Get-ChildItem -LiteralPath $inherited -Force).Count){throw 'Existing inherited/default-owner root was not safely rejected.'}
        Write-Host 'Fixture: actual untrusted-write and inherited/default-owner directories rejected.'
    }
    # Normal entrypoints still explicitly initialize the same lock directory.
    # The common library itself does not create the live state on qualification.
    foreach($name in 'implement.ps1','worker.ps1','register-technical-dependency.ps1'){
        $source=Get-Content (Join-Path $PSScriptRoot "../$name") -Raw
        if($source -notmatch '(?m)^Initialize-DispatcherLockDirectory\s*$'){throw 'Normal dispatcher lock initialization lost.'}
    }
    $worker=Get-Content "$PSScriptRoot/../worker.ps1" -Raw
    if(!$worker.Contains('. "$PSScriptRoot/cancellation.ps1"') -or $worker -match '(?m)^function Test-Cancellation'){throw 'Worker did not share the original cancellation function.'}
    $locks=Join-Path $fixture 'normal-lock-fixture'
    if(Test-Path -LiteralPath $locks){throw 'Unexpected pre-existing fixture locks.'}
    Initialize-DispatcherLockDirectory
    if(!(Test-Path -LiteralPath $locks -PathType Container)){throw 'Normal dispatcher lock directory was not created.'}
    $parent=Join-Path $fixture 'qualification'
    try{
        # Exercise the real production allocator, including atomic creation of
        # all owner-only directories; no New-Item creation adapter.
        $context=New-CanonicalQualificationRun $parent @($locks)
        $other=New-CanonicalQualificationRun $parent @($locks)
        foreach($path in @($parent,$context.run,$context.state,$context.root,$context.locks,$other.run,$other.state,$other.root,$other.locks)){
            $null=Assert-CanonicalQualificationDirectory $path
            $actual=Get-Acl -LiteralPath $path
            if(@($actual.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])|Where-Object {$_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -cne ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)}).Count){throw 'Production directory grants access beyond its owner.'}
        }
    }catch{
        # MXC itself adds write ACEs for its restricted identities to temporary
        # paths. The production owner-only allocator must reject them; normal
        # Windows CI must exercise the successful allocator, without this branch.
        if(!$env:CODEX_WINDOWS_SANDBOX_PACKAGE_FAMILY -or $_.Exception.Message -cne 'Qualification directory has untrusted write access.'){throw}
        if((Test-Path -LiteralPath $parent) -and @(Get-ChildItem -LiteralPath $parent -Force).Count){throw 'Failed ACL check allocated an operator run.'}
        Write-Host 'Fixture: strict MXC temp ACL rejected; normal Windows CI verifies owner-only allocation.'
        # Isolated test-only contexts for exercising the real shared cancellation
        # function/child reader after the production allocator correctly refused.
        $contexts=@(foreach($i in 1,2){
            $run=Join-Path $fixture ('child-fixture-'+$i)
            $null=New-Item -ItemType Directory -Path $run
            foreach($name in 'state','clones','locks'){$null=New-Item -ItemType Directory -Path (Join-Path $run $name)}
            [pscustomobject]@{run=$run;state=(Join-Path $run 'state');root=(Join-Path $run 'clones');locks=(Join-Path $run 'locks');cancel=(Join-Path $run 'cancel');log=(Join-Path $run 'qualification.log')}
        })
        $context=$contexts[0];$other=$contexts[1]
    }
    if($context.run -ceq $other.run -or !(Test-PathContainedIn $context.state $context.run) -or
        !(Test-PathContainedIn $context.root $context.run) -or !(Test-PathContainedIn $context.locks $context.run) -or
        !(Test-PathContainedIn $context.cancel $context.run) -or !(Test-PathContainedIn $context.log $context.run) -or
        (Test-PathContainedIn $context.run $locks)){throw 'Qualification isolation was lost.'}
    Assert-Rejected {New-CanonicalQualificationRun $parent @($fixture)} 'Qualification directory overlaps protected or mutable root.'
    $cancel=$context.cancel
    Test-Cancellation
    [IO.File]::WriteAllText($cancel,'owner cancelled')
    $script:launched=$false
    Assert-Rejected {Test-Cancellation;$script:launched=$true} 'Cancellation requested.'
    if($script:launched){throw 'Already cancelled child was launched.'}
    Remove-Item -LiteralPath $cancel -Force
    # Actual harmless child reader + actual marker writer, no model or candidate
    # work. The worker and operator use the same cancellation function.
    $shell=(Get-Process -Id $PID).Path
    $start=[Diagnostics.ProcessStartInfo]::new($shell)
    $start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.RedirectStandardOutput=$start.RedirectStandardError=$true
    foreach($arg in @('-NoProfile','-NonInteractive','-Command','Start-Sleep -Seconds 30;[Console]::Out.Write("unexpected")')){$start.ArgumentList.Add($arg)}
    $writerStart=[Diagnostics.ProcessStartInfo]::new($shell)
    $writerStart.UseShellExecute=$false;$writerStart.CreateNoWindow=$true
    $literal="'"+$cancel.Replace("'","''")+"'"
    foreach($arg in @('-NoProfile','-NonInteractive','-Command',"Start-Sleep -Milliseconds 500; [IO.File]::WriteAllText($literal,'owner cancelled')")){$writerStart.ArgumentList.Add($arg)}
    $child=[Diagnostics.Process]::Start($start);$writer=$null
    try{
        $writer=[Diagnostics.Process]::Start($writerStart)
        $capture=$null;$failure=$null
        try{$capture=Read-BoundedSandboxOutput $child 1024 10 {Test-Cancellation}}catch{$failure=$_.Exception.Message}
        if($failure -cne 'Cancellation requested.' -or $null -ne $capture -or !$child.HasExited){throw 'Real in-flight cancellation did not stop the child without a result.'}
        if(!$writer.WaitForExit(5000) -or $writer.ExitCode -ne 0){throw 'Fixture cancellation writer failed.'}
    }finally{
        foreach($proc in @($child,$writer)){if($proc){if(!$proc.HasExited){$proc.Kill($true);$null=$proc.WaitForExit(5000)};$proc.Dispose()}}
    }
    $record=[pscustomobject]@{status='audit-pending';head='a'*40;base='b'*40;startedAt='private-receipt-time';check='private-binding';appId=123;warnings=@([pscustomobject]@{code='NU1900';message='private-raw-warning'},[pscustomobject]@{code='OTHER_SECRET';message='private-warning'});warningsDropped=0;
        canonical=[pscustomobject]@{defaultHead='c'*40;files=@([pscustomobject]@{blob='d'*40;sha256='e'*64});manifestHash='f'*64;sdk=[pscustomobject]@{version='10.0.401';pathHash='a'*64}}}
    $display=ConvertTo-CanonicalQualificationSummary $record
    $json=$display|ConvertTo-Json -Depth 5 -Compress
    if($json -match 'private|OTHER_SECRET|startedAt|appId|adapterHash' -or $display.receiptPersisted -or $display.mergeAuthorized -or ($display.observedWarningCodes -join ',') -cne 'NU1900'){throw 'Qualification display leaked receipt or raw warning.'}
    $errorRecord=$null
    try{throw (New-CanonicalServiceHubFailure ([pscustomobject]@{ExitCode=1;Output='private-output';Diagnostic='private-secret MSB4236'}) 'process-failed')}catch{$errorRecord=$_}
    $display=ConvertTo-CanonicalQualificationFailure $errorRecord
    if($display.receiptPersisted -or $display.mergeAuthorized -or ($display.observedCodes -join ',') -cne 'MSB4236' -or ($display|ConvertTo-Json -Compress) -match 'private'){throw 'Qualification failure leaked raw output.'}
    $errorRecord.Exception.Data['IssuePilotCanonicalVerificationDiagnostic']='{"version":1,"category":"process-failed","exitCode":1,"phase":"unknown","observedCodeCount":1,"observedCodes":["private-secret"]}'
    if((ConvertTo-CanonicalQualificationFailure $errorRecord).category -cne 'qualification-stopped'){throw 'Untrusted diagnostic escaped qualification boundary.'}
    $operator=Get-Content "$PSScriptRoot/../qualify-canonical-servicehub.ps1" -Raw
    if($operator -match '(?m)^\s*function Test-Cancellation|\.\s+.*(?:worker|implement)\.ps1|Invoke-Codex|Invoke-Expression|Write-HybridRecord|Set-IssueStatus|Register-IssueTechnicalDependency' -or
        !$operator.Contains('. "$PSScriptRoot/cancellation.ps1"') -or !$operator.Contains('Open-GuardedDetachedWorktree') -or !$operator.Contains('Assert-SelfMaintenanceWriteBoundary $worktree $context.run') -or !$operator.Contains('Invoke-CanonicalServiceHubVerification')){throw 'Operator gained forbidden workflow authority or lost guarded verification.'}
    if(@(Get-ChildItem -LiteralPath $context.state,$context.locks -Force).Count){throw 'Qualification helper wrote workflow or receipt state.'}
    Write-Host 'PASS: isolated operator, unchanged worker cancellation, actual in-flight child termination, no receipt or raw diagnostics'
}finally{
    $resolved=[IO.Path]::GetFullPath($fixture);$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -match '^issuepilot-qualification-test-[a-f0-9]{32}$'){Remove-Item -LiteralPath $resolved -Recurse -Force}
}
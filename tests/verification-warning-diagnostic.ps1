$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../verification.ps1"
$repo='xania/ServiceHub'
$head='a'*40
$base='b'*40
$policy=[pscustomobject]@{source='canonical-servicehub-v1';repository='xania/servicehub'}
$warning=[pscustomobject]@{code='NU1900';location='src/Forms.csproj';message='Package vulnerability information could not be retrieved.'}
$other=[pscustomobject]@{code='NU1904';location='src/Forms.csproj';message='NuGet reported a critical severity package vulnerability.'}
$second=[pscustomobject]@{code='NU1900';location='src/Assignments.csproj';message=$warning.message}
$record=[pscustomobject]@{repository='xania/servicehub';head=$head;base=$base;status='audit-pending';adapterHash='c'*64;warnings=@($warning,$other,$second);warningsDropped=0}
$script:validReceipt=$true
$script:validationsLeft=-1
# Substitute only the existing receipt trust boundary; no GitHub or agents.
function Test-RepositoryVerificationRecord($Record,$Policy,[string]$Head,[string]$BaseSha) {
    if($script:validationsLeft -eq 0){return $false}
    if($script:validationsLeft -gt 0){$script:validationsLeft--}
    $script:validReceipt -and $Record.repository -ceq 'xania/servicehub' -and $Record.head -ceq $Head -and $Record.base -ceq $BaseSha
}
function Assert-Repository($Repository){if($Repository -ine $repo){throw 'Unexpected repo'}}
function Get-Key($Repository,$Number){$Repository.Replace('/','!')+"!$Number"}
function Assert-Rejected([scriptblock]$action){try{$null=& $action}catch{return};throw 'Invalid canonical receipt was not rejected'}
$fps=@(Get-VerificationWarningDiagnosticFingerprints $repo $record $policy $head $base)
if($fps.Count -ne 2 -or (Get-VerificationWarningFingerprint $repo $warning) -cnotin $fps -or (Get-VerificationWarningFingerprint $repo $other) -cin $fps){throw 'Exact NU1900 receipt scope lost'}
if(@(Get-VerificationWarningDiagnosticFingerprints $repo $record $null $head $base).Count){throw 'Missing receipt policy accepted'}
Assert-Rejected {Get-VerificationWarningDiagnosticFingerprints 'other/project' $record $policy $head $base}
Assert-Rejected {Get-VerificationWarningDiagnosticFingerprints $repo $record $policy $base $base}
Assert-Rejected {Get-VerificationWarningDiagnosticFingerprints $repo $record $policy $head $head}
$forged=[pscustomobject]@{code='NU1900';location='src/Spoof.csproj';message=$warning.message}
if((Get-VerificationWarningFingerprint $repo $forged) -cin $fps){throw 'Unrecorded location accepted'}
$record.status='passed'
Assert-Rejected {Get-VerificationWarningDiagnosticFingerprints $repo $record $policy $head $base}
$record.status='audit-pending'
$script:validReceipt=$false
Assert-Rejected {Get-VerificationWarningDiagnosticFingerprints $repo $record $policy $head $base}
$script:validReceipt=$true
$fixture=[IO.Directory]::CreateTempSubdirectory('issuepilot-diagnostic-warning-').FullName
$script:created=[Collections.Generic.List[object]]::new()
$script:comments=[Collections.Generic.List[object]]::new()
$script:receipts=@{}
$script:failReporting=$false
function Read-HybridRecord($Name){$script:receipts[$Name]}
function Write-HybridRecord($Name,$Value){$script:receipts[$Name]=[pscustomobject]$Value}
function Invoke-Checked($File,$Arguments){
    if($File -cne 'gh'){throw 'Unexpected subprocess'}
    if($Arguments[0] -eq 'api' -and $Arguments[1] -eq 'user'){if($script:failReporting){throw 'Simulated network failure'};return 'trusted-publisher'}
    if($Arguments[0] -eq 'api' -and $Arguments[1] -like 'repos/*/labels?*'){return "verification-warning`npriority-low`nimplement`nverification-diagnostic-pending"}
    if($Arguments[0] -eq 'api' -and $Arguments[1] -like 'repos/*/issues?*'){return (($script:created|ForEach-Object {$_|ConvertTo-Json -Compress -Depth 4}) -join "`n")}
    if($Arguments[0] -eq 'api' -and $Arguments[1] -like 'repos/*/issues/*/comments?*'){return (($script:comments|ForEach-Object {$_|ConvertTo-Json -Compress}) -join "`n")}
    if($Arguments[0] -eq 'api' -and $Arguments[1] -like 'repos/*/check-runs/81/annotations?*'){
        return ((@($transientWarning,$onlyCi,$ciVulnerability)|ForEach-Object {
            @{title=('IssuePilot verification warning '+$_.code);path=$_.location;message=$_.message;annotation_level='warning'}|ConvertTo-Json -Compress
        }) -join "`n")
    }
    if($Arguments[0] -eq 'issue' -and $Arguments[1] -eq 'create'){
        $labels=@(for($i=0;$i -lt $Arguments.Count;$i++){if($Arguments[$i] -eq '--label'){$Arguments[$i+1]}})
        $script:created.Add([pscustomobject]@{number=$script:created.Count+1;login='trusted-publisher';state='open';body=$Arguments[[array]::IndexOf($Arguments,'--body')+1];labels=$labels})
        return "https://github.com/$repo/issues/$($script:created.Count)"
    }
    if($Arguments[0] -eq 'issue' -and $Arguments[1] -eq 'comment'){
        $script:comments.Add([pscustomobject]@{login='trusted-publisher';body=$Arguments[[array]::IndexOf($Arguments,'--body')+1]})
        return 'ok'
    }
    throw 'Unexpected operation including paid work, label edit, or closure'
}
try{
    # A spoofed issue by a different author must not prevent the real
    # trusted warning from getting its own unresolved diagnostic issue.
    $fp=Get-VerificationWarningFingerprint $repo $warning
    $script:created.Add([pscustomobject]@{number=1;login='spoofed';state='open';body="<!-- issuepilot-verification-warning:$fp -->";labels=@('verification-warning','implement')})
    $script:receipts["verification-$head"]=$record
    Publish-PersistedVerificationWarnings $policy $repo $head $base $fixture
    $owned=@($script:created|Where-Object login -eq 'trusted-publisher')
    if($owned.Count -ne 3){throw 'Per-location reporting was lost or spoof prevented creation'}
    $pending=@($owned|Where-Object {'verification-diagnostic-pending' -in $_.labels})
    if($pending.Count -ne 2 -or @($pending|Where-Object {'implement' -in $_.labels -or 'error' -in $_.labels -or $_.state -ne 'open' -or $_.body -notmatch 'does not establish the failing advisory source'}).Count){throw 'Diagnostic warning incorrectly queued, resolved or attributed'}
    # Use the actual dispatcher classifier with isolated state and fixed
    # process/repair probes. This verifies no paid job is scheduled.
    $ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../common.ps1",[ref]$null,[ref]$null)
    $fn=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-JobKind'},$true)
    . ([scriptblock]::Create($fn.Extent.Text))
    $labels=[pscustomobject]@{technical='technical-hold';error='error';inProgress='in-progress';implement='implement';review='agent-review';human='human-review';approved='agent-approved';changes='changes-requested'}
    $locks=$fixture
    $AllowErrorTriage=$true
    function Get-TechnicalHoldLabel($Labels){$Labels.technical}
    function Get-IssueTechnicalHoldPath($LockDirectory,$Repository,$Issue){Join-Path $LockDirectory "hold-$Issue"}
    function Test-RecordedProcess($Path){$false}
    function Test-PendingErrorRepair($Key,$Repository,$Issue){$false}
    foreach($item in $pending){
        $schedulerItem=[pscustomobject]@{number=$item.number;state='open';labels=@($item.labels|ForEach-Object {[pscustomobject]@{name=$_}})}
        if(Get-JobKind $schedulerItem $repo){throw 'Diagnostic-pending work was scheduled'}
    }
    $critical=@($owned|Where-Object body -match 'Diagnostic code: NU1904')
    if($critical.Count -ne 1 -or 'implement' -notin $critical[0].labels){throw 'Vulnerability warning handling changed'}
    Publish-PersistedVerificationWarnings $policy $repo $head $base $fixture
    if($script:created.Count -ne 4 -or $script:comments.Count){throw 'Repeated receipt not idempotent'}
    $nextHead='d'*40
    $next=[pscustomobject]@{repository='xania/servicehub';head=$nextHead;base=$base;status='audit-pending';adapterHash='c'*64;warnings=@($warning);warningsDropped=0}
    $script:receipts["verification-$nextHead"]=$next
    Publish-PersistedVerificationWarnings $policy $repo $nextHead $base $fixture
    if($script:comments.Count -ne 1 -or $script:created.Count -ne 4){throw 'New candidate observation not reported on existing issue'}
    # An unbacked generic observation keeps existing workflow: no false
    # diagnostic classification from a warning code or a plausible message.
    $unbacked=[pscustomobject]@{head=$head;warnings=@($forged);warningsDropped=0}
    if(!(Publish-RepositoryVerificationWarnings $repo $unbacked $fixture)){throw 'Generic reporting failed'}
    if('implement' -notin $script:created[-1].labels -or 'verification-diagnostic-pending' -in $script:created[-1].labels){throw 'Unbacked warning classified as receipt-backed'}
    $script:validReceipt=$false
    $before=$script:created.Count
    if(Publish-RepositoryVerificationWarnings $repo $record $fixture -ReceiptPolicy $policy -ReceiptHead $head -ReceiptBase $base){throw 'Invalid receipt publication was not deferred'}
    if($script:created.Count -ne $before){throw 'Invalid receipt created an issue'}
    # Simulate initial persisted receipt validation succeeding, followed by
    # publication validation failing. No NU1900 may downgrade to implement.
    $script:validReceipt=$true
    $transientHead='e'*40
    $transientWarning=[pscustomobject]@{code='NU1900';location='src/Transient.csproj';message=$warning.message}
    $onlyCi=[pscustomobject]@{code='NU1900';location='src/CiOnly.csproj';message=$warning.message}
    $ciVulnerability=[pscustomobject]@{code='NU1904';location='src/CiVulnerability.csproj';message=$other.message}
    $transient=[pscustomobject]@{repository='xania/servicehub';head=$transientHead;base=$base;status='audit-pending';adapterHash='c'*64;warnings=@($transientWarning);warningsDropped=0}
    $script:receipts["verification-$transientHead"]=$transient
    $before=$script:created.Count
    $script:validationsLeft=1
    Publish-PersistedVerificationWarnings $policy $repo $transientHead $base $fixture
    if($script:created.Count -ne $before -or $script:receipts.ContainsKey("warnings-reported-$transientHead")){throw 'Transient validation downgraded or incorrectly acknowledged a warning'}
    # CI intake cannot safely separate matching and CI-only on invalid
    # canonical evidence. Once verified, only CI-only may be published here.
    $ci=[pscustomobject]@{state='passed';runs=@([pscustomobject]@{id=81;head_sha=$transientHead;annotationCount=3})}
    Publish-RepositoryCiWarnings $repo $ci $transientHead $fixture 'implement' -ReceiptPolicy $policy -ReceiptRecord $transient -ReceiptBase $base
    if($script:created.Count -ne $before+1 -or $script:created[-1].body -notmatch 'Diagnostic code: NU1904' -or
        $script:created[-1].body -notmatch 'src/CiVulnerability.csproj' -or 'implement' -notin $script:created[-1].labels){
        throw 'Unverified NU1900 overlap escaped or vulnerability reporting was deferred'
    }
    $before=$script:created.Count
    $script:validationsLeft=-1
    $script:failReporting=$true
    Publish-PersistedVerificationWarnings $policy $repo $transientHead $base $fixture
    $script:failReporting=$false
    Publish-RepositoryCiWarnings $repo $ci $transientHead $fixture 'implement' -ReceiptPolicy $policy -ReceiptRecord $transient -ReceiptBase $base
    if($script:created.Count -ne $before+1 -or $script:created[-1].body -notmatch 'src/CiOnly.csproj' -or 'implement' -notin $script:created[-1].labels){throw 'True CI-only warning lost or overlap entered paid queue'}
    Publish-PersistedVerificationWarnings $policy $repo $transientHead $base $fixture
    if($script:created.Count -ne $before+2 -or 'verification-diagnostic-pending' -notin $script:created[-1].labels){throw 'Retry did not create missing diagnostic warning'}
    Publish-RepositoryCiWarnings $repo $ci $transientHead $fixture 'implement' -ReceiptPolicy $policy -ReceiptRecord $transient -ReceiptBase $base
    if($script:created.Count -ne $before+2){throw 'Duplicate CI publication after successful receipt retry'}
    Write-Host 'PASS: exact receipt, location, actor, candidate; unresolved diagnostic queue without paid labels; ordinary findings and unbacked behavior unchanged'
}finally{
    $resolved=[IO.Path]::GetFullPath($fixture)
    if([IO.Path]::GetFileName($resolved) -like 'issuepilot-diagnostic-warning-*' -and $resolved.StartsWith([IO.Path]::GetTempPath(),[StringComparison]::OrdinalIgnoreCase)){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../verification.ps1"
. "$PSScriptRoot/../adapters/nuget-audit.ps1"

function Assert-Rejected([scriptblock]$Action) {
    try { $null=& $Action } catch { return }
    throw 'Invalid repository verification evidence was accepted.'
}

$head='a'*40
$base='b'*40
$outage=[pscustomobject]@{code='NU1900';severity='error';category='advisory-source-unavailable'}
$warning=[pscustomobject]@{code='NU1900';severity='warning';category='advisory-source-unavailable'}
$strict=Get-NuGetRestoreDisposition ([pscustomobject]@{complete=$true;exitCode=1;diagnostics=@($outage)})
$retry=Get-NuGetRestoreDisposition ([pscustomobject]@{complete=$true;exitCode=0;diagnostics=@($warning)}) -LocalRetry
if ($strict -cne 'retry-eligible' -or $retry -cne 'audit-pending') { throw 'Advisory outage did not permit the local retry.' }
$result=New-NuGetVerificationResult $head $strict $retry $true $true
$capture=[pscustomobject]@{ExitCode=0;Diagnostic='';Output=($result | ConvertTo-Json -Compress)}
if ((ConvertFrom-RepositoryVerification $capture $head) -cne 'audit-pending') { throw 'Draft verification did not retain pending audit.' }
Assert-AuditPendingDraft ([pscustomobject]@{isDraft=$true})
Assert-Rejected { Assert-AuditPendingDraft ([pscustomobject]@{isDraft=$false}) }
Assert-Rejected { Assert-AuditPendingDraft ([pscustomobject]@{}) }
Assert-Rejected { ConvertFrom-RepositoryVerification $capture $base }
Assert-Rejected { New-NuGetVerificationResult $head 'failed' $retry $true $true }
Assert-Rejected { New-NuGetVerificationResult $head $strict $retry $true $false }
foreach ($output in @('unstructured', '{"version":1,"status":"passed"}', ($capture.Output + '{}'))) {
    Assert-Rejected { ConvertFrom-RepositoryVerification ([pscustomobject]@{ExitCode=0;Diagnostic='';Output=$output}) $head }
}
foreach ($code in 'NU1901','NU1902','NU1903','NU1904','NU1101','NU1905','MSB4181') {
    $diagnostics=@($warning,[pscustomobject]@{code=$code;severity='warning';category='other'})
    if ((Get-NuGetRestoreDisposition ([pscustomobject]@{complete=$true;exitCode=0;diagnostics=$diagnostics}) -LocalRetry) -cne 'failed') {
        throw "Unexpected warning passed the NU1900 exception: $code"
    }
}
foreach ($category in 'permission-denied','unexpected-output') {
    $diagnostic=[pscustomobject]@{code='NU1900';severity='error';category=$category}
    if ((Get-NuGetRestoreDisposition ([pscustomobject]@{complete=$true;exitCode=1;diagnostics=@($diagnostic)})) -cne 'failed') {
        throw "Unrelated diagnostic was accepted: $category"
    }
}
if ((Get-NuGetRestoreDisposition ([pscustomobject]@{complete=$false;exitCode=0;diagnostics=@()})) -cne 'failed' -or
    (Get-NuGetRestoreDisposition ([pscustomobject]@{complete=$true;exitCode=0;diagnostics=@()})) -cne 'passed') {
    throw 'Strict restore did not distinguish healthy and incomplete evidence.'
}

if (Get-RepositoryVerification ([pscustomobject]@{}) 'fixture/project') { throw 'Legacy repository received an adapter.' }
$workspaceAst=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../workspace.ps1",[ref]$null,[ref]$null)
$definition=$workspaceAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-PathContainedIn'},$true)
. ([scriptblock]::Create($definition.Extent.Text))
$unsafe=[IO.Path]::GetFullPath("$PSScriptRoot/../worker.ps1")
Assert-Rejected { Assert-TrustedVerificationScript ([pscustomobject]@{script=$unsafe}) @((Split-Path $unsafe)) }

# Simulate strict exact-head CI from a protected producer, independently of
# the local result and without launching any worker or making GitHub calls.
$policy=[pscustomobject]@{requiredCheck='strict-audit';checkAppId=123;sha256='f'*64}
$record=[pscustomobject]@{version=1;head=$head;base=$base;status='audit-pending';check='strict-audit';appId=123;adapterHash='f'*64;startedAt='2026-12-30T12:00:00Z'}
if (!(Test-RepositoryVerificationRecord $record $policy $head $base) -or
    (Test-RepositoryVerificationRecord $record $policy $base $base)) { throw 'Local evidence was not scoped to the candidate.' }
function Invoke-Checked($File,$Arguments) {
    if ($File -cne 'gh' -or $Arguments[1] -notlike "repos/fixture/project/commits/$head/check-runs?*") { throw 'CI lookup used an unexpected ref.' }
    return $checkCapture | ConvertTo-Json -Compress
}
foreach ($fixture in @(
    @{sha=$head;app=123;conclusion='failure';started='2026-12-30T12:01:00Z';required='strict-audit';expected='unverified'},
    @{sha=$head;app=123;conclusion='success';started='2026-12-30T11:59:00Z';required='strict-audit';expected='unverified'},
    @{sha=$base;app=123;conclusion='success';started='2026-12-30T12:01:00Z';required='strict-audit';expected='unverified'},
    @{sha=$head;app=321;conclusion='success';started='2026-12-30T12:01:00Z';required='strict-audit';expected='unverified'},
    @{sha=$head;app=123;conclusion='success';started='2026-12-30T12:01:00Z';required='unrelated';expected='unverified'},
    @{sha=$head;app=123;conclusion='success';started='2026-12-30T12:01:00Z';required='strict-audit';expected='passed'}
)) {
    $checkCapture=@{name='strict-audit';head_sha=$fixture.sha;appId=$fixture.app;status='completed';conclusion=$fixture.conclusion;started_at=$fixture.started}
    if ((Get-RepositoryVerificationCiState $policy $record 'fixture/project' $head @($fixture.required)) -cne $fixture.expected) {
        throw 'Strict CI evidence gate returned an unexpected decision.'
    }
}

. "$PSScriptRoot/../hybrid-review.ps1"
$repo='fixture/project'
$pr=[pscustomobject]@{url='https://github.com/fixture/project/pull/1'}
$verificationPolicy=$policy
function Get-HybridPR { return $pr }
function Test-HybridPR($Pull,$Sha,$BaseSha) { return ($Pull -eq $pr -and $Sha -ceq $head -and $BaseSha -ceq $base) }
function Get-HybridCheckState($Url,[switch]$Required) { return [pscustomobject]@{State='passed';Names=@('strict-audit')} }
function Get-ExactCommitCiState { return 'passed' }
function Read-HybridRecord($Suffix) { if ($Suffix -ceq "verification-$head") { return $record } }

$checkCapture.conclusion='failure'
if ((Get-ExactReviewChecks $head $base).State -ceq 'passed') { throw 'Pending local audit passed the merge gate.' }
$checkCapture.conclusion='success'
if ((Get-ExactReviewChecks $head $base).State -cne 'passed' -or $record.status -cne 'audit-pending') {
    throw 'Fresh strict CI did not resolve the gate using the preserved local result.'
}
Write-Host 'Repository verification fixtures passed.'

# Version 2 is generic; malformed data cannot turn into an issue or verification.
$warning=[pscustomobject]@{code='CS1030';message='An explicit compiler warning directive was reported.';location='tests/WarningFixture.cs'}
$envelope=[pscustomobject]@{version=2;head=$head;status='audit-pending';warnings=@($warning);warningsDropped=0}
$capture=[pscustomobject]@{ExitCode=0;Diagnostic='';Output=($envelope|ConvertTo-Json -Depth 5 -Compress)}
$parsed=ConvertFrom-RepositoryVerificationEnvelope $capture $head
if ($parsed.status -ne 'audit-pending' -or $parsed.warnings.Count -ne 1 -or $parsed.warnings[0].location -ne $warning.location) {throw 'Version 2 warning lost.'}
$invalid=[pscustomobject]@{version=2;head=$head;status='audit-pending';warnings=@([pscustomobject]@{code='CS1030';message='Unsafe warning';location='../secrets.txt'});warningsDropped=0}
Assert-Rejected {ConvertFrom-RepositoryVerificationEnvelope ([pscustomobject]@{ExitCode=0;Diagnostic='';Output=($invalid|ConvertTo-Json -Depth 5 -Compress)}) $head}
$invalid=[pscustomobject]@{version=2;head=$head;status='audit-pending';warnings=@([pscustomobject]@{code='CS1030';message='Unsafe';location='C:/secrets.txt'});warningsDropped=0}
Assert-Rejected {ConvertFrom-RepositoryVerificationEnvelope ([pscustomobject]@{ExitCode=0;Diagnostic='';Output=($invalid|ConvertTo-Json -Depth 5 -Compress)}) $head}
Assert-Rejected {ConvertFrom-RepositoryVerificationEnvelope ([pscustomobject]@{ExitCode=1;Diagnostic='';Output=$capture.Output}) $head}

# GitHub returns both push and pull_request jobs with the required check name.
$checkCapture=@{name='strict-audit';head_sha=$head;appId=123;status='completed';conclusion='success';started_at='2026-12-30T12:01:00Z'}
function Invoke-Checked($File,$Arguments) {
    if ($File -cne 'gh' -or $Arguments[1] -notlike "repos/fixture/project/commits/$head/check-runs?*") { throw 'Unexpected CI lookup.' }
    return (($checkCapture | ConvertTo-Json -Compress),(@{name='strict-audit';head_sha=$head;appId=123;status='completed';conclusion=$secondConclusion;started_at='2026-12-30T12:01:10Z'} | ConvertTo-Json -Compress)) -join [Environment]::NewLine
}
$secondConclusion='success'
if ((Get-RepositoryVerificationCiState $policy $record 'fixture/project' $head @('strict-audit')) -cne 'passed') { throw 'Two exact green CI runs incorrectly blocked.' }
$secondConclusion='failure'
if ((Get-RepositoryVerificationCiState $policy $record 'fixture/project' $head @('strict-audit')) -ceq 'passed') { throw 'One failed same-name CI run was ignored.' }

# Use a temporary file-backed GitHub mock; no real issues or labels are created.
$fixtureDirectory=[IO.Directory]::CreateTempSubdirectory('issuepilot-warning-fixture-').FullName
function Assert-Repository([string]$Name) {
    if ($Name -notmatch '^fixture/(project|other)$') { throw 'Wrong repository.' }
}
function Get-Key($Name,$Number) { return $Name.Replace('/','!')+"!$Number" }
function Invoke-Checked($File,$Arguments) {
    if ($File -cne 'gh') { throw 'Unexpected program.' }
    if($Arguments[0] -ceq 'api' -and $Arguments[1] -ceq 'user') { return 'fixture' }
    if($Arguments[0] -ceq 'api' -and $Arguments[1] -match '^repos/(fixture/(?:project|other))/labels\?') { return "verification-warning"+[Environment]::NewLine+"priority-low"+[Environment]::NewLine+"implement" }
    if($Arguments[0] -ceq 'api' -and $Arguments[1] -match '^repos/(fixture/(?:project|other))/issues\?') {
        $name=$Matches[1].Replace('/','!')
        $file=Join-Path $fixtureDirectory "$name.issues"
        if(Test-Path -LiteralPath $file){return Get-Content -LiteralPath $file -Raw}
        return ''
    }
    if($Arguments[0] -ceq 'api' -and $Arguments[1] -match '^repos/(fixture/(?:project|other))/issues/\d+/comments\?'){
        $name=$Matches[1].Replace('/','!')
        $file=Join-Path $fixtureDirectory "$name.comments"
        if(Test-Path -LiteralPath $file){return Get-Content -LiteralPath $file -Raw}
        return ''
    }
    if($Arguments[0] -ceq 'issue' -and $Arguments[1] -in 'create','comment'){
        $r=$Arguments[[Array]::IndexOf($Arguments,'-R')+1]; Assert-Repository $r
        $b=$Arguments[[Array]::IndexOf($Arguments,'--body')+1]
        $name=$r.Replace('/','!')
        if($Arguments[1] -ceq 'create'){
            if('priority-low' -notin $Arguments -or 'implement' -notin $Arguments -or 'verification-warning' -notin $Arguments){throw 'Missing warning labels.'}
            $file=Join-Path $fixtureDirectory "$name.issues"
            @{number=42;login='fixture';state='open';body=$b}|ConvertTo-Json -Compress|Add-Content -LiteralPath $file
        }else{
            $file=Join-Path $fixtureDirectory "$name.comments"
            @{login='fixture';body=$b}|ConvertTo-Json -Compress|Add-Content -LiteralPath $file
        }
        return 'https://github.com/fixture/project/issues/42'
    }
    throw 'Unexpected GitHub operation.'
}
$record=[pscustomobject]@{head=$head;warnings=@($warning,$warning);warningsDropped=0}
if (!(Publish-RepositoryVerificationWarnings 'fixture/project' $record $fixtureDirectory)) { throw 'First warning report failed.' }
if (!(Publish-RepositoryVerificationWarnings 'fixture/project' $record $fixtureDirectory)) { throw 'Repeated warning report failed.' }
if (@(Get-Content -LiteralPath (Join-Path $fixtureDirectory 'fixture!project.issues')).Count -ne 1) { throw 'Duplicate warning issue.' }
$newRecord=[pscustomobject]@{head=$base;warnings=@($warning);warningsDropped=0}
if (!(Publish-RepositoryVerificationWarnings 'fixture/project' $newRecord $fixtureDirectory) -or
    !(Publish-RepositoryVerificationWarnings 'fixture/project' $newRecord $fixtureDirectory)) {throw 'Repeat occurrence reporting failed.'}
if (@(Get-Content -LiteralPath (Join-Path $fixtureDirectory 'fixture!project.comments')).Count -ne 1) {throw 'Repeated warning comment.'}
if (!(Publish-RepositoryVerificationWarnings 'fixture/other' $record $fixtureDirectory)) {throw 'Other repository report failed.'}
if (@(Get-Content -LiteralPath (Join-Path $fixtureDirectory 'fixture!other.issues')).Count -ne 1) {throw 'Cross-repository deduplication error.'}
Write-Host 'PASS: warning envelope validation, same-name check evidence, one issue per warning, one observation per head, isolated repository routing.'

# Existing repositories and other low-priority labels keep the old ordering.
$commonAst=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../common.ps1",[ref]$null,[ref]$null)
$priorityAst=$commonAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-JobPriority'},$true)
. ([scriptblock]::Create($priorityAst.Extent.Text))
if ((Get-JobPriority 'implement' @('priority-low')) -ne 1 -or
    (Get-JobPriority 'implement' @('priority-low','verification-warning')) -ne 2 -or
    (Get-JobPriority 'review' @('priority-low','verification-warning')) -ne 0) {
    throw 'Verification warnings affected unrelated priority or review ordering.'
}
Write-Host 'PASS: only explicit warning implementations have reduced priority.'

# CI-only warnings use the same generic publisher, without interpreting
# annotation text as instructions or relaxing the exact-commit CI gate.
$ciHead='a'*40
$ciOther='b'*40
$ciRuns=@(
    [pscustomobject]@{id=81;head_sha=$ciHead;annotationCount=5},
    [pscustomobject]@{id=82;head_sha=$ciOther;annotationCount=1},
    [pscustomobject]@{id='bad';head_sha=$ciHead;annotationCount=1},
    [pscustomobject]@{id=83;head_sha=$ciHead;annotationCount=0}
)
$ciEvidence=[pscustomobject]@{state='passed';runs=$ciRuns}
$ciFixture=@{requests=0;published=$null}
function Invoke-Checked($File,$Arguments) {
    if ($File -cne 'gh' -or $Arguments[1] -cne 'repos/fixture/project/check-runs/81/annotations?per_page=100') {throw 'Unexpected annotation request.'}
    $ciFixture.requests++
    @(
        @{title='IssuePilot verification warning NU1904';annotation_level='warning';path='tests/test.csproj';message='Critical package vulnerability.'},
        @{title='IssuePilot verification warning NU1904';annotation_level='warning';path='tests/test.csproj';message='Critical package vulnerability.'},
        @{title='IssuePilot verification warning NU1900';annotation_level='failure';path='tests/test.csproj';message='Not a warning.'},
        @{title='IssuePilot verification warning NU1900';annotation_level='warning';path='../private.txt';message='Unsafe path.'},
        @{title='Unrelated warning';annotation_level='warning';path='tests/test.csproj';message='Ignore me.'}
    ) | ForEach-Object {$_ | ConvertTo-Json -Compress}
}
# The actual native wrapper returns a newline-delimited string.
$fixtureDefinition=(Get-Command Invoke-Checked).ScriptBlock
function Invoke-Checked($File,$Arguments) { (& $fixtureDefinition $File $Arguments) -join [Environment]::NewLine }
function Publish-RepositoryVerificationWarnings($Repository,$Record,$LockDirectory,$ImplementationLabel) {
    if ($Repository -cne 'fixture/project' -or $Record.head -cne $ciHead -or $ImplementationLabel -cne 'implement') {throw 'Invalid warning publication scope.'}
    $ciFixture.published=$Record
    return $true
}
Publish-RepositoryCiWarnings 'fixture/project' $ciEvidence $ciHead 'fixture-locks' 'implement'
if ($ciFixture.requests -ne 1 -or $ciFixture.published.warnings.Count -ne 1 -or $ciFixture.published.warnings[0].code -cne 'NU1904') {
    throw 'Verified CI warning was not published exactly once with safe data.'
}
$ciEvidence.state='unverified'
$ciFixture.published=$null
Publish-RepositoryCiWarnings 'fixture/project' $ciEvidence $ciHead 'fixture-locks' 'implement'
if ($ciFixture.requests -ne 1 -or $ciFixture.published) {throw 'Unverified CI evidence was consumed.'}
Write-Host 'Exact CI warning intake fixtures passed.'

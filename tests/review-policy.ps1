$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../review-policy.ps1')
. (Join-Path $PSScriptRoot '../workspace.ps1')
. (Join-Path $PSScriptRoot '../knowledge.ps1')
. (Join-Path $PSScriptRoot '../hybrid-review.ps1')
. (Join-Path $PSScriptRoot '../phase-knowledge.ps1')
$commonAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../common.ps1'),[ref]$null,[ref]$null)
foreach($name in 'Read-CiReviewApproval','Test-CiReviewApproval','Test-OnlyApprovedIssue','Get-ReviewApprovalOrigin','Get-RetainableReviewApproval'){
    $definition=$commonAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    . ([scriptblock]::Create($definition.Extent.Text))
}
$codingStandards=Get-CodingStandards
foreach ($rule in (Read-CodingStandards)) {
    if (@([regex]::Matches($codingStandards, [regex]::Escape((Format-CodingStandard $rule)))).Count -ne 1) { throw "Missing or duplicated shared policy: $($rule.id)" }
}
foreach ($case in @(
    @('', 'INVALID'), @('COMPLETE', 'INVALID'), @('approved', 'INVALID'),
    @('CHANGES_REQUESTED', 'CHANGES_REQUESTED'),
    @('HUMAN_REVIEW', 'HUMAN_REVIEW'), @('APPROVED', 'HUMAN_REVIEW')
)) {
    if ((Resolve-LocalReviewVerdict $case[0]) -cne $case[1]) { throw "Unexpected local review verdict: $($case[0])" }
}
$prompt = Get-LocalReviewInstructions
if ($prompt -notmatch 'Do not execute builds, tests, package restores' -or $prompt -notmatch 'HUMAN_REVIEW') { throw 'Missing local review constraints' }
'PASS: local verdict validation and verification gate'

# Exercise the real worker review function with mocked GitHub, git and agent calls.
$worker = Join-Path $PSScriptRoot '../worker.ps1'
$tokenList = $null; $parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($worker,[ref]$tokenList,[ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors | Out-String) }
foreach($name in 'Invoke-Review','Request-TechnicalReviewRetry','Request-OwnerDecisionOrTechnicalHold'){
    $def=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    if(!$def){throw "Worker function missing: $name"}
    . ([scriptblock]::Create($def.Extent.Text))
}
# Direct invocation catch preserves the real tagged security exceptions.
foreach($source in @(@('handoff.ps1','Test-HandoffVerificationError'),@('merge-conflict.ps1','Test-ImplementationIntegrationError'))){
    $guardAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "../$($source[0])"),[ref]$null,[ref]$null)
    $guard=$guardAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $source[1]},$true)
    if(!$guard){throw "Guard classifier missing: $($source[1])"}
    . ([scriptblock]::Create($guard.Extent.Text))
}
$root = Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-review-policy-' + [guid]::NewGuid().ToString('N'))
$root = (New-Item -ItemType Directory -Path $root).FullName
function Test-Cancellation {}
function Prepare-WorktreeSubmodules($Tree,$Config,$Head) {
    if ($Head -cne 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb') { throw 'Review prepared a different commit' }
}
function Open-GuardedDetachedWorktree($Checkout,$Path,$Head,$Config) {
    if ($Head -cne 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb') {throw 'Review requested a different commit'}
    Prepare-WorktreeSubmodules $Path $Config $Head
}
function Invoke-GuardedCheckoutGit($Path,$Arguments) { Invoke-Checked git (@('-C',$Path)+$Arguments) }
function Assert-SubmoduleGitConfig {}
function Get-SubmodulePins {return}
function Assert-SubmoduleTopology {}
function New-AgentCheckoutAuthorization($Tree,$Head) {return [pscustomobject]@{Tree=$Tree;Head=$Head;MergeHead=''}}
function Test-UsagePauseError($ErrorRecord) { return $false }
function Set-ClosedPRStatus($Pull) { throw 'Unexpected closed PR' }
function Request-Human($Message) { $script:status = 'human-review'; $script:reason = $Message }
function Request-TechnicalHold($Code,$Message) { $script:status = 'technical-hold'; $script:reason = $Message }
function Set-IssueStatus($Label,$Color) { $script:status = $Label }
function Get-Issue($Number){return @{state='open';labels=@(@{name='agent-review'})}}
function Write-HybridRecord($Suffix,$Record) {
    $Record | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $locks "$key.$Suffix.json")
}
function Get-HybridPR { $script:latest }
function Get-LiveBranchCommit($Repository,$Branch) {
    if($Repository -cne 'fixture/project'){throw 'Incorrect direct review repository'}
    if($Branch -ceq 'main'){return $script:liveBase}
    if($Branch -ceq 'readypilot/issue-36'){return $script:liveHead}
    throw 'Incorrect direct review target branch'
}
function Get-ExactReviewChecks($Sha,$Base,[switch]$ReadOnly,[switch]$IncludeRunRecords) {
    if(!$ReadOnly -or !$IncludeRunRecords -or $Sha -cne 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' -or $Base -cne 'cccccccccccccccccccccccccccccccccccccccc'){throw 'Incorrect direct CI snapshot'}
    @{State='pending';Required='pending';All='pending';Runs=@()}
}
function Get-ExactReviewRunLinks($Repository,$Sha) {
    if($Repository -cne 'fixture/project' -or $Sha -cne 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'){throw 'Incorrect direct review evidence lookup'}
    if($pr.isCrossRepository){return}
    return 'https://github.com/fixture/project/actions/runs/123/job/456'
}
function Invoke-Checked($File,$Arguments) {
    if ($File -eq 'git') {
        if ('ls-remote' -in $Arguments) {
            if(($Arguments[-5..-1] -join '|') -cne 'ls-remote|--exit-code|--refs|https://github.com/fixture/project.git|refs/pull/1/head'){throw 'Fork checked a ref outside the target repository'}
            return "$($script:liveHead)$([char]9)refs/pull/1/head"
        }
        if ('rev-parse' -in $Arguments) { return 'cccccccccccccccccccccccccccccccccccccccc' }
        if ('merge-base' -in $Arguments) { return 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' }
        if ('--name-status' -in $Arguments) { return 'M src/File.cs' }
        if ('worktree' -in $Arguments -and 'remove' -in $Arguments) { if ($script:case -eq 'GUARD') {throw 'Guard failure cleanup attempted'}; if ($script:failCleanup) {throw 'Mock git worktree remove error'} }
        return
    }
    if ($File -eq 'gh' -and 'comment' -in $Arguments) {
        $script:posted = $Arguments[-1]
        return
    }
    throw 'Unexpected mocked operation'
}
function Invoke-Codex($Settings,$PromptText,$Sandbox,$OutputFile) {
    if($script:case -ceq 'APPROVED' -and $pr.isCrossRepository -eq $false -and
        ($PromptText -notmatch [regex]::Escape('https://github.com/fixture/project/actions/runs/123/job/456') -or
            $PromptText -notmatch 'Exact head: b{40}\. Base: c{40}\.' -or
            $PromptText -notmatch 'CI required checks: pending\. All checks: pending\.')){
        throw 'Direct worker review completed without exact-head evidence'
    }
    if($pr.isCrossRepository -and ($PromptText -notmatch 'Exact head: b{40}\. Base: c{40}\.' -or
        $PromptText -notmatch 'result links unavailable' -or $PromptText -match '/actions/runs/')){
        throw 'Fork review included unverified evidence or missed the exact snapshot'
    }
    if (@([regex]::Matches($PromptText, [regex]::Escape((Get-CodingStandards)))).Count -ne 1) { throw 'Shared coding standard missing or duplicated in review prompt' }
    if ($Sandbox -ne 'read-only') { throw 'Review sandbox changed' }
    if ($selectedProvider -ne 'Codex') { throw 'Review did not select paid Codex' }
    if ($script:case -eq 'TIMEOUT') { throw [TimeoutException]::new('Mock timeout') }
    if ($script:case -eq 'FAIL') { throw 'Actual review failed' }
    if ($script:case -eq 'GUARD') {
        $failure=[InvalidOperationException]::new('Guard fixture')
        $failure.Data['issuepilot-submodule-infrastructure']=$true
        throw $failure
    }
    if ($script:case -eq 'MISSING') { return }
    [IO.File]::WriteAllText($OutputFile,$script:case)
}
$pr = @{number=1;url='https://example.invalid/pr/1';headRefOid='bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';baseRefName='main';headRefName='readypilot/issue-36';isCrossRepository=$false;baseRefOid='cccccccccccccccccccccccccccccccccccccccc';state='OPEN'}
$branch='readypilot/issue-36'
$script:liveHead=$pr.headRefOid
$script:latest=$pr.Clone()
$script:liveBase='cccccccccccccccccccccccccccccccccccccccc'
$n = 36
$repo='fixture/project'
$issue = @{title='Fixture';body='Tests required'}
$cfg = @{codex=@{review=@{}}}
$AllowPaidReview=$true; $AllowHybridReview=$false
$labels = @{human='human-review';approved='agent-approved';changes='changes-requested';review='agent-review';error='error';implement='implement';inProgress='in-progress'}
$executionTask=$null
$local=$root
$locks=(New-Item -ItemType Directory (Join-Path $root 'locks')).FullName
$key='fixture'
$cancel=Join-Path $root 'cancel'
$script:LogFile=Join-Path $root 'run.log'
try {
    $script:failCleanup=$false
    foreach ($c in @(
        @{provider='Ollama';response='MISSING';expected='error'},
        @{provider='Ollama';response='TIMEOUT';expected='error'},
        @{provider='Ollama';response='COMPLETE';expected='error'},
        @{provider='Ollama';response='CHANGES_REQUESTED';expected='changes-requested'},
        @{provider='Ollama';response='APPROVED';expected='agent-approved'},
        @{provider='Codex';response='APPROVED';expected='agent-approved'},
        @{provider='Codex';response='HUMAN_REVIEW';expected='technical-hold'}
    )) {
        $selectedProvider=$c.provider; $script:case=$c.response
        $runDir=Join-Path $root ([guid]::NewGuid().ToString('N'))
        $null=New-Item -ItemType Directory -Path $runDir
        $script:status='';$script:reason='';$script:posted=''
        $reviewOutput=@(Invoke-Review 3>&1)
        if ($script:status -ne $c.expected) { throw "Wrong review disposition for $($c.provider) / $($c.response): $script:status" }
        if ($c.provider -eq 'Ollama' -and $c.response -eq 'APPROVED' -and $script:posted -notmatch '^APPROVED') { throw 'Cloud verdict not published' }
        if ($c.response -in 'MISSING','TIMEOUT','COMPLETE' -and (($reviewOutput -join ' ') -notmatch 'Existing draft' -or $script:posted -or $script:reason)) { throw 'Technical review failure did not preserve draft without public output or human request' }
    }
    # Independent direct review: optional diagnostics never weaken a blocking verdict.
    $repo='fixture/project'; $labels.implement='implement'
    function Record-IndependentReviewFollowups($Review,$Repository,$Issue,$Pull,$Head,$Directory,$Label) {
        if($Repository -cne 'fixture/project' -or $Issue -ne 36 -or $Pull -ne 1 -or $Head -cne 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' -or $Review.warnings.Count -ne 1){throw 'Incorrect direct review follow-up handoff'}
        $script:directFollowups++
    }
    foreach($v in 'APPROVED','CHANGES_REQUESTED','HUMAN_REVIEW') {
        $selectedProvider='Codex';$script:directFollowups=0;$script:status=''
        $script:case="$v`nConcrete review evidence.`nFOLLOW_UPS_JSON: [{`"code`":`"NAMING`",`"location`":`"src/File.cs`",`"message`":`"Clarify names.`"}]"
        $runDir=Join-Path $root ([guid]::NewGuid().ToString('N'));$null=New-Item -ItemType Directory -Path $runDir
        Invoke-Review
        $expected=@{APPROVED='agent-approved';CHANGES_REQUESTED='changes-requested';HUMAN_REVIEW='technical-hold'}[$v]
        if($script:status -cne $expected -or $script:directFollowups -ne 1){throw "Direct optional follow-up changed $v disposition"}
    }
    $script:case="APPROVED`nFOLLOW_UPS_JSON: [{`"code`":`"CRITICAL`",`"location`":`"src/File.cs`",`"message`":`"Security defect.`"}]"
    $script:directFollowups=0;$script:status='';$script:posted='';$script:reason='';$runDir=Join-Path $root ([guid]::NewGuid().ToString('N'));$null=New-Item -ItemType Directory -Path $runDir
    $malformedOutput=@(Invoke-Review 3>&1)
    if($script:status -cne 'error' -or $script:directFollowups -or $script:posted -or $script:reason -or ($malformedOutput -join ' ') -notmatch 'malformed finding evidence'){throw 'Invalid critical optional finding did not fail closed technically'}
    $script:case="HUMAN_REVIEW`nPublic question.`nPHASE_FINDINGS_JSON: [`n{""description"":""private payload""}`n]"
    $script:posted='';$script:reason='';$malformedOutput=@(Invoke-Review 3>&1)
    if($script:status -cne 'error' -or $script:posted -or $script:reason -or ($malformedOutput -join ' ') -match 'private payload'){throw 'Multiline private data escaped direct review'}
    $approved=Read-CiReviewApproval $key
    if(!(Test-CiReviewApproval $approved $script:latest)){throw 'Direct review did not record the exact target base'}
    foreach($changed in 'baseRefOid','headRefOid'){
        $script:latest=$pr.Clone()
        $script:latest[$changed]='advanced'
        if($changed -ceq 'baseRefOid'){$script:liveBase='advanced';$script:liveHead=$pr.headRefOid}else{$script:liveBase=$pr.baseRefOid;$script:liveHead='advanced'}
        $script:case='APPROVED';$script:posted=''
        Invoke-Review
        if($script:status -cne 'agent-review' -or $script:posted -or (Test-CiReviewApproval (Read-CiReviewApproval $key) $script:latest)){
            throw "Direct approval survived a change to $changed"
        }
    }
    $script:latest=$pr.Clone()
    $script:liveHead=$pr.headRefOid
    $script:liveBase='advanced'
    $script:posted='';Invoke-Review
    if($script:status -cne 'agent-review' -or $script:posted){throw 'Direct review trusted base metadata over the live branch'}
    $script:liveBase='cccccccccccccccccccccccccccccccccccccccc'
    # A linked fork can be reviewed through the target pull ref even when its
    # branch does not exist in the target. It must never pass the merge gate.
    $savedPR=$pr
    $savedHybrid=$AllowHybridReview
    $pr=$savedPR.Clone()
    $pr.url='https://github.com/fixture/project/pull/1'
    $pr.headRefName='foreign-branch'
    $pr.isCrossRepository=$true
    $script:latest=$pr.Clone()
    $AllowHybridReview=$true
    $script:liveHead=$pr.headRefOid
    $script:case='APPROVED';$script:posted='';$script:status=''
    $runDir=Join-Path $root ([guid]::NewGuid().ToString('N'));$null=New-Item -ItemType Directory -Path $runDir
    Invoke-Review
    if($script:status -cne 'agent-approved' -or $script:posted -notmatch '^APPROVED' -or
        !(Test-CiReviewApproval (Read-CiReviewApproval $key) $script:latest) -or
        (Test-HybridPR $script:latest $pr.headRefOid $pr.baseRefOid)){
        throw 'Verified fork failed independent review or became automatically mergeable'
    }
    $script:liveHead='advanced'
    $script:case='FAIL';$script:posted='';$script:status=''
    Invoke-Review
    if($script:status -cne 'technical-hold' -or $script:posted -or $script:reason -notmatch 'pull ref could not be verified'){
        throw 'Unverified fork was not rejected before independent review'
    }
    $script:liveHead=$pr.headRefOid
    $script:case='APPROVED';$script:posted='';$script:status=''
    & {
        # Ref lookup succeeds before checkout and during the CI snapshot, but
        # the live target ref moves while review runs. Never publish approval.
        $forkHeads=@($pr.headRefOid,$pr.headRefOid,('d'*40)).GetEnumerator()
        $invokeFixture=Get-Command Invoke-Checked
        function Invoke-Checked($File,$Arguments) {
            if($File -ceq 'git' -and 'ls-remote' -in $Arguments){
                if(!$forkHeads.MoveNext()){throw 'Unexpected extra fork ref lookup'}
                return "$($forkHeads.Current)$([char]9)refs/pull/1/head"
            }
            & $invokeFixture $File $Arguments
        }
        Invoke-Review
    }
    if($script:status -cne 'agent-review' -or $script:posted){throw 'Moved fork pull ref reached approval'}
    $pr=$savedPR
    $script:latest=$pr.Clone()
    $AllowHybridReview=$savedHybrid
    $script:liveHead=$pr.headRefOid
    # Missing base identity, whether from a deserialized object or a fixture map, must fail before an agent runs.
    $savedPR=$pr
    $missing=$pr.Clone();$missing.Remove('baseRefOid')
    foreach($pr in @($missing,[pscustomobject]$missing)) {
        $script:case='FAIL';$script:posted='';$script:status=''
        Invoke-Review
        if($script:status -cne 'technical-hold' -or $script:posted -or $script:reason -notmatch 'base identity unavailable'){throw 'Missing base identity did not fail closed'}
    }
    $pr=$savedPR
    $script:failCleanup=$true
    $selectedProvider='Codex'; $script:case='APPROVED'; $script:status=''
    $runDir=Join-Path $root ([guid]::NewGuid().ToString('N')); $null=New-Item -ItemType Directory -Path $runDir
    Invoke-Review
    if ($script:status -ne 'agent-approved') { throw 'Successful review outcome lost during cleanup' }
    $script:case='FAIL'; $script:status=''
    $runDir=Join-Path $root ([guid]::NewGuid().ToString('N')); $null=New-Item -ItemType Directory -Path $runDir
    $script:posted='';$script:reason='';$reviewFailure=@(Invoke-Review 3>&1)
    if($script:status -cne 'error' -or $script:posted -or $script:reason -or ($reviewFailure -join ' ') -notmatch 'Cloud review could not complete' -or (Get-Content -LiteralPath $script:LogFile -Raw) -notmatch 'Actual review failed'){throw 'Cleanup masked genuine technical review failure'}
    $executionTask=@{phase='review'}
    $script:case='FAIL';$script:status='agent-review';$script:posted='';$script:reason=''
    $runDir=Join-Path $root ([guid]::NewGuid().ToString('N'));$null=New-Item -ItemType Directory -Path $runDir
    Invoke-Review
    if($script:status -cne 'agent-review' -or $script:posted -or $script:reason -or !(Test-Path -LiteralPath (Join-Path $runDir 'technical-interruption'))){throw 'Ledger-enabled failure did not produce private technical retry marker'}
    $executionTask=$null
    $script:case='GUARD'; $script:failCleanup=$false; $retained=$false
    $runDir=Join-Path $root ([guid]::NewGuid().ToString('N')); $null=New-Item -ItemType Directory -Path $runDir
    $retained=& {
        function Remove-WorktreeSafely {throw 'Guard failure cleanup attempted'}
        try { Invoke-Review;return $false } catch { return (Test-SubmoduleInfrastructureError $_) }
    }
    if(!$retained) {throw 'Tagged launch failure was swallowed during review'}
    'PASS: real review function, seven mocked dispositions including hard-rule human review, cleanup outcome isolation, sandbox retained'
} finally {
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    $resolved=[IO.Path]::GetFullPath($root)
    if ($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and ([IO.Path]::GetFileName($resolved) -match '^issuepilot-review-policy-[a-f0-9]{32}$')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}

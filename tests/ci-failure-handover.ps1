$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../ci-failure-handover.ps1"
$root=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-ci-failure-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory $root
$repo='fixture/project';$sha='a'*40;$base='b'*40;$n=1;$runDir=$root;$script:LogFile=Join-Path $root 'run.log'
$pr=[pscustomobject]@{number=9;url='https://github.com/fixture/project/pull/9';isCrossRepository=$false;headRefOid=$sha;baseRefOid=$base}
$cfg=[pscustomobject]@{executionStatePilot=$true;baseBranch="main"};$labels=[pscustomobject]@{approved='agent-approved';implement='implement'}
$script:case='code';$script:queued=0;$script:held=0;$script:stale=0;$script:record=$null;$script:prior=$null;$script:failLabel=$false;$script:labelUpdates=0;$script:issueLabel='agent-approved'
$check=[pscustomobject]@{name='build';head_sha=$sha;status='completed';conclusion='failure';id=11;suite=12;app=15368;details_url='https://github.com/fixture/project/actions/runs/13/job/14'}
function Get-ExactReviewRunLinks($Repository,$Sha,$Runs){$Runs[0].details_url}
function Get-ExactCommitCheckRuns($Repository,$Sha){if($script:case -ceq 'rerun'){$changed=$check.PSObject.Copy();$changed.id=99;$changed}else{$check}}
function Invoke-Checked($File,$ArgsList){
    if($File -cne 'gh'){throw 'Unexpected fixture call'}
    switch -Wildcard ($ArgsList[1]){
        '*/actions/runs/13' { if($script:case -ceq 'missing-run'){throw 'Missing run'}; @{id=13;head_sha=$sha;run_attempt=1;repository=$repo;head_repository=$repo;suite=12;path='.github/workflows/ci.yml'}|ConvertTo-Json -Compress }
        '*/actions/jobs/14' { @{id=14;run_id=13;run_attempt=1;head_sha=$sha;status='completed';conclusion=$check.conclusion;steps=@(@{number=4;status='completed';conclusion='failure'})}|ConvertTo-Json -Depth 5 -Compress }
        '*/check-runs/11/annotations?per_page=20' {
            if($ArgsList[-1] -notmatch 'capture' -or $ArgsList[-1] -match 'message:.message'){throw 'Raw annotation forwarded'}
            $path=if($script:case -ceq 'malicious'){'../escape.cs'}else{'src/Example.cs'}
            $code=if($script:case -ceq 'unknown'){$null}elseif($script:case -ceq 'changed-evidence'){'CS1503'}else{'CS1002'}
            ConvertTo-Json -InputObject @(@{level='failure';path=$path;line=3;code=$code}) -Compress
        }
        '*/contents/src/Example.cs?ref=*' {
            if($script:case -ceq 'missing-file'){throw 'No such tracked file'}
            @{type='file';path='src/Example.cs';sha=('c'*40)}|ConvertTo-Json -Compress
        }
        default{throw 'Unexpected endpoint'}
    }
}
foreach($name in 'Get-ReviewRunIdentity','Set-ReviewCiFailure'){
    $ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../hybrid-review.ps1",[ref]$null,[ref]$null)
    $definition=$ast.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name},$true)
    . ([scriptblock]::Create($definition.Extent.Text))
}
foreach($name in 'Get-LocalErrorRepairId','Get-LocalErrorRepairDisposition'){
    $ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../handoff.ps1",[ref]$null,[ref]$null)
    $definition=$ast.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name},$true)
    . ([scriptblock]::Create($definition.Extent.Text))
}
$ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../error-triage.ps1",[ref]$null,[ref]$null)
$definition=$ast.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Get-ErrorRepairPrompt'},$true)
. ([scriptblock]::Create($definition.Extent.Text))
$script:claimCalls=0
function Claim-LocalErrorRepair($Record,$CurrentPR,[switch]$Resume){
    $script:claimCalls++;$Record.state='claimed';$Record.text
}
function Assert-Repository($Repository){if($Repository -cne $repo){throw 'Wrong fixture repository'}}
function Get-ExactReviewChecks($Sha,$BaseSha,[switch]$ReadOnly,[switch]$IncludeRunRecords){if($script:case -ceq 'network'){throw 'Network unavailable'};[pscustomobject]@{State=$(if($script:case -ceq 'stale'){'stale'}elseif($script:case -ceq 'passed'){'passed'}else{'failed'});Runs=@($check);Current=$pr}}
function Get-HybridPR{$pr}
function Get-OpenPR($Repository,$Issue){$pr}
function Test-ReviewCheckSnapshot($Current,$Sha,$BaseSha,[switch]$ReadOnly){if($ReadOnly){$Current.headRefOid -ceq $Sha -and $Current.baseRefOid -ceq $BaseSha}else{$true}}
function Requeue-StaleReview($Current,$Sha,$BaseSha){$script:stale++}
function Set-RunStage($Stage){}
function Write-HybridRecord($Suffix,$Record){if($Suffix -ceq 'ci-failure'){$script:record=$Record}elseif($Suffix -ceq 'error-repair'){$script:prior=$Record}}
function Read-HybridRecord($Suffix){if($Suffix -ceq 'error-repair'){$script:prior}}
function Get-Issue($Number){[pscustomobject]@{state='open';labels=@([pscustomobject]@{name=$script:issueLabel})}}
function Test-OnlyApprovedIssue($Item,$Labels){$Item.state -ieq 'open' -and @($Item.labels.name).Count -eq 1 -and $Item.labels[0].name -ceq $Labels.approved}
function Publish-LocalErrorRepair($Sha,$Base,$Pull,$Text){
    if($Text -notmatch 'CS1002 src/Example.cs:3' -or $Text -notmatch 'not attributed to this step' -or $Sha -cne $sha -or $Base -cne $base){throw 'Unexpected repair evidence'}
    $script:queued++
    $script:prior=[pscustomobject]@{version=1;transport='local-error-v1';state='pending';repository=$repo;issue=$n;pr=$Pull;sha=$Sha;base=$Base;round=1;text=$Text;id=(Get-LocalErrorRepairId $repo $n $Pull $Sha $Base 1 $Text)}
}
function Set-IssueStatus($Label,$Color){
    if($Label -cne 'implement'){throw 'Unexpected status'}
    if($script:failLabel){$script:failLabel=$false;throw 'Synthetic label transition interruption'}
    $script:labelUpdates++;$script:issueLabel=$Label
}
function Request-TechnicalHold($Code,$Reason){$script:held++}
try{
    $script:failLabel=$true
    Set-ReviewCiFailure $sha $base
    if(!$script:prior -or $script:queued -ne 1 -or $script:labelUpdates -ne 0 -or $script:issueLabel -cne 'agent-approved' -or $script:record.classification -cne 'code' -or $script:record.head -cne $sha -or $script:record.base -cne $base -or !$script:record.fingerprint -or $script:record.diagnosticSource -cne 'check-run-annotation'){throw 'Concrete CI repair not retained before interrupted label transition'}
    $pendingId=$script:prior.id
    Set-ReviewCiFailure $sha $base
    if($script:queued -ne 1 -or $script:labelUpdates -ne 1 -or $script:prior.id -cne $pendingId -or $script:held){throw 'Exact pending handoff did not reconcile idempotently'}
    Set-ReviewCiFailure $sha $base
    if($script:queued -ne 1 -or $script:labelUpdates -ne 1){throw 'Repeated failure republished or relabelled repair'}
    $script:issueLabel='agent-approved'
    $pr.baseRefOid='d'*40
    Set-ReviewCiFailure $sha $base
    if($script:queued -ne 1 -or $script:held -ne 1 -or $script:prior.id -cne $pendingId){throw 'Changed base requeued or lost pending handoff'}
    $pr.baseRefOid=$base
    $pr.headRefOid='e'*40
    Set-ReviewCiFailure $sha $base
    if($script:queued -ne 1 -or $script:held -ne 2 -or $script:prior.id -cne $pendingId){throw 'Changed head requeued or lost pending handoff'}
    $pr.headRefOid=$sha
    $script:case='changed-evidence'
    Set-ReviewCiFailure $sha $base
    if($script:queued -ne 1 -or $script:held -ne 3 -or $script:prior.id -cne $pendingId){throw 'Changed evidence requeued or lost pending handoff'}
    $saved=$script:prior.PSObject.Copy()
    $script:case='code'
    $script:prior=$saved.PSObject.Copy()
    if(!(Confirm-CiRepairAdmission $script:prior $null) -or $script:prior.state -cne 'pending'){throw 'Exact unchanged evidence did not admit the repair'}
    foreach($admissionCase in 'passed','changed-evidence','rerun','missing-run','network','unknown'){
        $script:case=$admissionCase
        $script:prior=$saved.PSObject.Copy()
        $heldBefore=$script:held
        if(Confirm-CiRepairAdmission $script:prior $null){throw "Obsolete $admissionCase repair admitted"}
        if($script:prior.state -cne 'blocked' -or $script:prior.id -cne $pendingId -or $script:held -ne ($heldBefore+1)){throw "Obsolete $admissionCase receipt lost or not held"}
    }
    # Exercise real prompt path, not just the classifier. A new CI result
    # between earlier admission and handoff claim must not call Claim.
    $script:case='passed'
    $script:prior=$saved.PSObject.Copy()
    $denied=$false
    try{Get-ErrorRepairPrompt|Out-Null}catch{if($_.Exception.Message -notmatch 'CI repair evidence changed'){throw};$denied=$true}
    if(!$denied -or $script:claimCalls){throw 'Obsolete prompt reached claim'}
    $script:case='code'
    $script:prior=$saved.PSObject.Copy()
    if((Get-ErrorRepairPrompt) -notmatch 'CS1002 src/Example.cs:3' -or $script:claimCalls -ne 1){throw 'Current prompt did not claim exact repair'}
    $script:case='code'
    $script:prior=$saved.PSObject.Copy()
    $script:prior.state='claimed'
    if(!(Confirm-CiRepairAdmission $script:prior $null)){throw 'Current claimed receipt rejected before model admission'}
    $script:case='passed'
    if(Confirm-CiRepairAdmission $script:prior $null){throw 'CI success after claim did not stop model admission'}
    if((Get-CiRepairAdmission ([pscustomobject]@{text='Ordinary local repair'}) $null) -cne 'ordinary'){throw 'Ordinary repair changed'}
    $script:prior=$null
    foreach($case in 'unknown','malicious','missing-file','rerun'){
        $script:case=$case;Set-ReviewCiFailure $sha $base
        if($script:record.classification -cne 'unknown' -or $script:record.resumeCondition -cne 'changed-exact-check-snapshot-or-trusted-technical-diagnosis' -or !$script:record.checkFingerprint -or $script:queued -ne 1){throw "Unsafe $case classification"}
    }
    $script:case='infra';$check.conclusion='startup_failure'
    Set-ReviewCiFailure $sha $base
    if($script:record.classification -cne 'infrastructure' -or $script:queued -ne 1){throw 'Startup infrastructure was not retained without paid repair'}
    $script:case='stale';Set-ReviewCiFailure $sha $base
    if($script:stale -ne 1){throw 'Stale base/head not delegated to existing reconciliation'}
    'PASS: deterministic exact CI failure evidence and real routing handler; bounded repair, unknown, infrastructure, stale, rerun and replay.'
}finally{
    $resolved=[IO.Path]::GetFullPath($root);$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if(!$resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($resolved) -cnotmatch '^issuepilot-ci-failure-[a-f0-9]{32}$'){throw 'Unsafe fixture cleanup'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
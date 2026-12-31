$ErrorActionPreference='Stop'
. "$PSScriptRoot/../ci-plan.ps1"
$all=@(Get-CiRegressionGroups)
function Assert-Plan($Paths,$Labels,$Trusted,$Expected) {
    $plan=Get-CiRegressionPlan $Paths $Labels $Trusted
    if (($plan.groups -join ',') -cne ($Expected -join ',')) {throw "Unexpected CI plan: $($plan.groups -join ',')"}
}
Assert-Plan @('README.md') @() $true $all
Assert-Plan @('README.md') @('ci:targeted') $true @('syntax')
Assert-Plan @('tests/parallel-review.ps1') @('ci:targeted') $true @('parallel-review')
Assert-Plan @('tests/parallel-review.ps1') @('ci:integration') $true @('integration','parallel-review')
Assert-Plan @('tests/review-policy.ps1') @('ci:targeted') $true @('remaining')
Assert-Plan @('tests/review-policy.ps1','worker.ps1') @('ci:targeted') $true $all
Assert-Plan @('.github/workflows/ci.yml') @('ci:targeted') $true $all
Assert-Plan @('ci-plan.ps1') @('ci:targeted') $true $all
Assert-Plan @('README.md') @('ci:targeted','ci:full-regression') $true $all
Assert-Plan @('README.md') @('ci:targeted','ci:unknown') $true $all
Assert-Plan @('README.md') @('ci:targeted') $false $all
Assert-Plan @() @('ci:targeted') $true $all
Assert-Plan @('knowledge.ps1','tests/knowledge.ps1') @('ci:targeted') $true @('remaining')
Assert-Plan @('error-triage.ps1','knowledge.ps1') @('ci:targeted') $true @('integration','remaining')
Assert-Plan @('tests/unknown.ps1') @('ci:targeted') $true $all
Assert-Plan @('tests/Integration.ps1') @('ci:targeted') $true $all
Write-Host 'Conditional CI selection fixtures passed.'

. "$PSScriptRoot/../ci-labels.ps1"
$proposal=@(Read-CiGroupRequest ('COMPLETE'+[Environment]::NewLine+'CI_GROUPS_JSON: ["parallel-review"]'))
if (($proposal -join ',') -cne 'parallel-review' -or ((ConvertTo-CiLabels $proposal) -join ',') -cne 'ci:targeted,ci:parallel-review') {throw 'Proposal not parsed'}
foreach($bad in @('CI_GROUPS_JSON: ["../bad"]','CI_GROUPS_JSON: ["integration","integration"]','CI_GROUPS_JSON: {"group":"integration"}')){
    $rejected=$false
    try {$null=Read-CiGroupRequest $bad} catch {$rejected=$true}
    if(!$rejected){throw 'Malformed proposal accepted'}
}
function Assert-Repository($Repository){if($Repository -cne 'xania/IssuePilot'){throw 'Unexpected repository'}}
$sha='a'*40
$after='2026-12-31T12:00:00Z'
$fixture=@{runTime='2026-12-31T12:01:00Z'}
function Invoke-Checked($File,$Arguments){
    if($Arguments[1] -like '*/issues/7/events*'){return (@{event='labeled';label='ci:merge-conflict';created_at=$after}|ConvertTo-Json -Compress)}
    if($Arguments[1] -like "*/commits/$sha/check-runs*"){
        return (@('Plan CI','Regression (merge-conflict)','build')|ForEach-Object {
            @{name=$_;head_sha=$sha;status='completed';conclusion='success';started_at=$fixture.runTime;app='github-actions'}|ConvertTo-Json -Compress
        }) -join [Environment]::NewLine
    }
    throw 'Unexpected GitHub lookup'
}
$names=@('Plan CI','Regression (merge-conflict)','build')
if((Get-CiSelectionFreshness 'xania/IssuePilot' 7 $sha @('ci:merge-conflict') $names) -cne 'passed'){throw 'Fresh expanded CI not accepted'}
$fixture.runTime='2026-12-31T11:59:00Z'
if((Get-CiSelectionFreshness 'xania/IssuePilot' 7 $sha @('ci:merge-conflict') $names) -ceq 'passed'){throw 'Stale CI accepted'}
$fixture.runTime='2026-12-31T12:01:00Z'
if((Get-CiSelectionFreshness 'xania/IssuePilot' 7 $sha @('ci:full-regression') $names) -ceq 'passed'){throw 'Missing groups accepted'}
if((Get-CiSelectionFreshness 'xania/IssuePilot' 7 $sha @() $names) -ceq 'passed'){throw 'Removing target labels incorrectly allowed a narrow run'}
Write-Host 'CI proposal and exact-label freshness fixtures passed.'

# Trusted reviewer expansion is additive, exact-head and at most one rerun.
$repo='xania/IssuePilot'
$pr=[pscustomobject]@{number=7;url='https://github.com/xania/IssuePilot/pull/7'}
$base='b'*40
$pull=[pscustomobject]@{number=7;url=$pr.url;headRefOid=$sha;baseRefOid=$base;labels=@([pscustomobject]@{name='ci:targeted'})}
$ops=[Collections.Generic.List[string]]::new()
$store=@{record=$null;runStatus='in_progress'}
function Get-HybridPR {return $pull}
function Test-HybridPR($Current,$Head,$Base){return ($Current.headRefOid -ceq $Head -and $Current.baseRefOid -ceq $Base)}
function Write-HybridRecord($Suffix,$Record){if($Suffix -cne 'ci-expansion'){throw 'Wrong record'};$store.record=($Record|ConvertTo-Json -Depth 6|ConvertFrom-Json)}
function Invoke-Checked($File,$Arguments){
    $ops.Add(($Arguments -join ' '))
    if($Arguments[0] -ceq 'api' -and $Arguments[1] -like '*/labels*'){return 'ci:targeted'}
    if($Arguments[0] -ceq 'label'){return 'created'}
    if($Arguments[0] -ceq 'pr' -and $Arguments[1] -ceq 'edit'){
        $pull.labels+=@([pscustomobject]@{name='ci:merge-conflict'})
        return 'updated'
    }
    if($Arguments[0] -ceq 'api' -and $Arguments[1] -like '*/actions/workflows/ci.yml/runs*'){
        return (@{id=999;head_sha=$sha;status=$store.runStatus;run_attempt=1;pulls=@(7);created_at='2026-12-31T12:00:00Z'}|ConvertTo-Json -Compress)
    }
    if($Arguments[0] -ceq 'run' -and $Arguments[1] -ceq 'rerun'){return 'rerun'}
    throw 'Unexpected mutation or lookup'
}
Request-CiExpansion @('merge-conflict') $sha $base
if(!$store.record -or $store.record.phase -cne 'awaiting-rerun' -or 'ci:merge-conflict' -cnotin @($pull.labels.name)){throw 'Expansion request not persisted and added'}
if((Advance-CiExpansion $store.record $pull $sha $base) -cne 'pending' -or @($ops|Where-Object {$_ -like 'run rerun*'}).Count){throw 'Running CI was rerun'}
$store.runStatus='completed'
if((Advance-CiExpansion $store.record $pull $sha $base) -cne 'pending' -or $store.record.phase -cne 'rerun-requested'){throw 'Completed run not requested'}
if((Advance-CiExpansion $store.record $pull $sha $base) -cne 'requested' -or @($ops|Where-Object {$_ -like 'run rerun*'}).Count -ne 1){throw 'Duplicate rerun'}
$before=$ops.Count
try{Request-CiExpansion @('integration') ('c'*40) $base}catch{}
if($ops.Count -ne $before){throw 'Stale head expansion wrote remote metadata'}
$pull.labels=@()
$before=$ops.Count
Request-CiExpansion @('integration') $sha $base
if($ops.Count -ne $before -or $pull.labels.Count){throw 'Review narrowed an implicit full-regression PR'}
Write-Host 'Additive reviewer rerun fixtures passed.'

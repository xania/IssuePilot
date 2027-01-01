# Synthetic independent review records and file-backed retry logic; no model or GitHub calls.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../review-policy.ps1"
. "$PSScriptRoot/../verification.ps1"
. "$PSScriptRoot/../review-followups.ps1"
function Assert-True($Condition,[string]$Message){if(!$Condition){throw $Message}}
function Assert-Rejected([scriptblock]$Block){$rejected=$false;try{& $Block|Out-Null}catch{$rejected=$true};Assert-True $rejected 'Malformed review unexpectedly accepted.'}
$line='FOLLOW_UPS_JSON: [{"code":"COMPOSITION","location":"src/File.cs","message":"Separate the optional formatter from the producer."}]'
$good=ConvertFrom-IndependentReviewReport ("APPROVED
Independent code approval.
"+$line)
Assert-True ($good.verdict -ceq 'APPROVED' -and $good.warnings.Count -eq 1) 'Optional finding blocked approval.'
$mixed=ConvertFrom-IndependentReviewReport ("CHANGES_REQUESTED
Fix the actual defect.
"+$line)
Assert-True ($mixed.verdict -ceq 'CHANGES_REQUESTED' -and $mixed.body -ceq 'Fix the actual defect.' -and $mixed.warnings.Count -eq 1) 'Blocking defect or separate handoff lost.'
Assert-True ((ConvertFrom-IndependentReviewReport ("HUMAN_REVIEW
Hard rule violation.
"+$line)).verdict -ceq 'HUMAN_REVIEW') 'Hard-rule verdict changed.'
Assert-Rejected {ConvertFrom-IndependentReviewReport ("APPROVED
"+($line.Replace('FOLLOW_UPS_JSON','follow_ups_json').Replace('COMPOSITION','CRITICAL')))}
Assert-Rejected {ConvertFrom-IndependentReviewReport ("APPROVED
"+($line.Replace('COMPOSITION','CRITICAL')))}
Assert-Rejected {ConvertFrom-IndependentReviewReport ("APPROVED
"+($line.Replace('src/File.cs','../secrets.txt')))}
Assert-Rejected {ConvertFrom-IndependentReviewReport ("APPROVED
"+$line+"
"+$line)}
Assert-Rejected {ConvertFrom-IndependentReviewReport "APPROVED
FOLLOW_UPS_JSON: {}"}
Assert-Rejected {ConvertFrom-IndependentReviewReport ("APPROVED
"+$line+"
Unexpected text")}
Assert-True ((ConvertFrom-IndependentReviewReport 'APPROVED').warnings.Count -eq 0) 'Legacy verdict invalid.'
$fixture=[IO.Directory]::CreateTempSubdirectory('issuepilot-review-followup-fixture-').FullName
$head='a'*40
$script:actualHead=$head
$script:issues=@()
$script:dependencies=@('999')
$script:failDependency=$true
$script:advanceOnList=$false
$script:advanceOnCreate=$false
$script:failMove=$false
$script:comments=0
function Assert-Repository([string]$Name){if($Name -cne 'fixture/project'){throw 'Unexpected fixture repo'}}
function Get-Key($Name,$Number){$Name.ToLowerInvariant().Replace('/','!')+"!$Number"}
$script:initialWriteFailures=0
function Set-Content([string]$LiteralPath,$Value,$ErrorAction){
    if($script:initialWriteFailures -gt 0 -and $LiteralPath -match '\.recovery\.'){
        $script:initialWriteFailures--
        throw [IO.IOException]::new('Simulated transient staging write failure.')
    }
    Microsoft.PowerShell.Management\Set-Content -LiteralPath $LiteralPath -Value $Value -ErrorAction $ErrorAction
}
function Move-StateFileWithRetry($From,$To){if($script:failMove){$script:failMove=$false;throw 'Simulated local promotion failure'};[IO.File]::Move($From,$To,$true)}
function Invoke-Checked($File,$Arguments){
    if($File -cne 'gh'){throw 'Unexpected command'}
    if($Arguments[0] -ceq 'pr' -and $Arguments[1] -ceq 'view'){
        return @{number=2;url='https://github.com/fixture/project/pull/2';headRefOid=$script:actualHead;state='OPEN';isCrossRepository=$false}|ConvertTo-Json -Compress
    }
    if($Arguments[0] -ceq 'api'){
        switch -Wildcard ($Arguments[1]){
            'user' {return 'fixture'}
            'repos/fixture/project/labels?*' {return "review-followup
review-followup-pending
priority-low
implement"}
            'repos/fixture/project/issues[?]*' {if($script:advanceOnList){$script:actualHead='c'*40};return (@($script:issues|ForEach-Object {$_|ConvertTo-Json -Compress}) -join "
")}
            'repos/fixture/project/issues/1' {return '123'}
            'repos/fixture/project/issues/42/dependencies/blocked_by' {return ($script:dependencies -join "
")}
            'repos/fixture/project/issues/42/comments?*' {return ''}
            '--method' {
                Assert-True ($Arguments[2] -ceq 'POST' -and $Arguments[3] -ceq 'repos/fixture/project/issues/42/dependencies/blocked_by' -and 'issue_id=123' -in $Arguments) 'Wrong dependency.'
                if($script:failDependency){throw 'Simulated transient API failure'}
                $script:dependencies=@('999','123');return '{}'
            }
        }
    }
    if($Arguments[0] -ceq 'issue'){
        switch($Arguments[1]){
            'create' {
                Assert-True ('review-followup' -in $Arguments -and 'priority-low' -in $Arguments -and 'review-followup-pending' -in $Arguments -and 'implement' -notin $Arguments) 'Premature eligibility.'
                $body=$Arguments[[Array]::IndexOf($Arguments,'--body')+1]
                Assert-True ($body -match 'PR #2' -and $body -match 'Depends on\r?\n#1' -and $body.Contains($head)) 'Source identity missing.'
                $script:issues+= [pscustomobject]@{number=42;body=$body;state='open';login='fixture';labels=@('review-followup','priority-low','review-followup-pending')}
                if($script:advanceOnCreate){$script:actualHead='e'*40}
                return 'https://github.com/fixture/project/issues/42'
            }
            'edit' {
                Assert-True ('123' -in $script:dependencies -and '--remove-label' -in $Arguments -and 'review-followup-pending' -in $Arguments -and 'implement' -in $Arguments) 'Enabled before actual dependency.'
                $script:issues[0].labels=@('review-followup','priority-low','implement')
                return
            }
            'comment' {$script:comments++;return}
        }
    }
    throw "Unexpected fixture operation: $($Arguments -join ' ')"
}
try {
    $script:advanceOnList=$true
    $race=Save-IndependentReviewFollowups 'fixture/project' 1 2 $head $good.warnings $fixture
    Publish-ReviewFollowupRecord $race 'fixture/project' $fixture 'implement'
    Assert-True ($script:issues.Count -eq 0) 'Head advanced inside publisher but created a stale follow-up.'
    Publish-ReviewFollowupRecord $race 'fixture/project' $fixture 'implement'
    Assert-True ((Get-Content $race -Raw|ConvertFrom-Json).state -ceq 'superseded') 'Superseded report not marked.'
    $script:actualHead=$head;$script:advanceOnList=$false
    $script:initialWriteFailures=1
    $script:failMove=$true
    $path=Save-IndependentReviewFollowups 'fixture/project' 1 2 $head $good.warnings $fixture
    Assert-True ($script:initialWriteFailures -eq 0) 'Initial staging failure was not retried.'
    Assert-True ($path -match '\.recovery\.' -and (Test-Path -LiteralPath $path)) 'Atomic promotion failure lost recoverable record.'
    Publish-ReviewFollowupRecord $path 'fixture/project' $fixture 'implement'
    Assert-True ($script:issues.Count -eq 1 -and 'implement' -notin $script:issues[0].labels -and (Get-Content $path -Raw|ConvertFrom-Json).state -eq 'pending') 'Failed dependency did not preserve pending record or blocked label.'
    $script:failDependency=$false
    Publish-PendingReviewFollowups 'fixture/project' $fixture 'implement'
    Assert-True ($script:issues.Count -eq 1 -and 'implement' -in $script:issues[0].labels -and (Get-Content $path -Raw|ConvertFrom-Json).state -eq 'published') 'Retry duplicated or did not enable the followup.'
    Publish-PendingReviewFollowups 'fixture/project' $fixture 'implement'
    Assert-True ($script:issues.Count -eq 1 -and $script:comments -eq 0) 'Repeated scan duplicated report.'
    $stale=Save-IndependentReviewFollowups 'fixture/project' 1 2 ('b'*40) $good.warnings $fixture
    Publish-ReviewFollowupRecord $stale 'fixture/project' $fixture 'implement'
    Assert-True ((Get-Content $stale -Raw|ConvertFrom-Json).state -eq 'superseded' -and $script:issues.Count -eq 1) 'Stale review published a follow-up.'
    $script:issues=@();$script:dependencies=@('999');$head='d'*40;$script:actualHead=$head;$script:advanceOnCreate=$true
    $releaseRace=Save-IndependentReviewFollowups 'fixture/project' 1 2 $head $good.warnings $fixture
    Publish-ReviewFollowupRecord $releaseRace 'fixture/project' $fixture 'implement'
    Assert-True ($script:issues.Count -eq 1 -and 'implement' -notin $script:issues[0].labels) 'A concurrent head change released a stale follow-up.'
    Publish-ReviewFollowupRecord $releaseRace 'fixture/project' $fixture 'implement'
    Assert-True ((Get-Content $releaseRace -Raw|ConvertFrom-Json).state -ceq 'superseded') 'Release race did not retain superseded evidence.'
    $ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../common.ps1",[ref]$null,[ref]$null)
    $definition=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-IssuePriority'},$true)
    . ([scriptblock]::Create($definition.Extent.Text))
    Assert-True ((Get-IssuePriority @('review-followup','priority-low')) -eq 'low' -and (Get-IssuePriority @('review-followup')) -eq 'normal') 'Wrong follow-up scheduling priority.'
    'PASS: mixed blocking/nonblocking verdict, strict structured findings, durable retry, one deduplicated issue, real dependency before implementation eligibility, stale head and priority.'
} finally {
    $resolved=[IO.Path]::GetFullPath($fixture)
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -like 'issuepilot-review-followup-fixture-*'){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

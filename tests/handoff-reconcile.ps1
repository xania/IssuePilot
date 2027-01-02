. (Join-Path $PSScriptRoot '../technical-hold.ps1')
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../handoff.ps1')
. (Join-Path $PSScriptRoot '../hybrid-review.ps1')
. (Join-Path $PSScriptRoot '../error-triage.ps1')
$common=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../common.ps1'),[ref]$null,[ref]$null)
foreach($name in 'Get-Key','Test-PendingErrorRepair','Get-JobKind','Move-StateFileWithRetry'){
    $f=$common.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    . ([scriptblock]::Create($f.Extent.Text))
}
$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
$root=(New-Item -ItemType Directory -Path (Join-Path $temp ('issuepilot-reconcile-'+[guid]::NewGuid().ToString('N')))).FullName
$repo='fixture/project';$n=5;$key=Get-Key $repo $n;$locks=$root;$runDir=$root
$oldSha='a'*40;$newSha='b'*40
$labels=@{implement='implement';inProgress='in-progress';review='agent-review';human='human-review';error='error';approved='agent-approved';changes='agent-changes'}
$pr=[pscustomobject]@{number=11;headRefOid=$newSha}
$script:comments=@{}
$script:claimedHandoffs=@()
function Get-OpenPR($Repository,$IssueNumber){return $pr}
function Test-RecordedProcess {return $false}
function Test-ManagedIntegrationCandidate {return $false}
function Invoke-Checked($File,$Arguments){
    if($File -eq 'git' -and $Arguments[-1] -ceq 'HEAD'){return $newSha}
    if($File -ne 'gh' -or $Arguments[0] -ne 'api'){throw 'Unexpected fixture operation'}
    if($Arguments[1] -eq 'user'){return 'fixture'}
    if($Arguments[1] -match '/issues/5/comments$'){return (($script:comments.Values|ForEach-Object {$_|ConvertTo-Json -Compress}) -join [Environment]::NewLine)}
    if($Arguments[1] -match '/issues/comments/(\d+)$'){return ($script:comments[[long]$Matches[1]]|ConvertTo-Json -Compress)}
    if($Arguments[1] -eq '--method' -and $Arguments[2] -eq 'PATCH'){
        $id=[long]($Arguments[3]-split '/')[-1]
        $script:comments[$id].body=(Get-Content -LiteralPath $Arguments[5] -Raw|ConvertFrom-Json).body
        return ($script:comments[$id]|ConvertTo-Json -Compress)
    }
    throw 'Unexpected fixture call'
}
function New-FixtureComment($Id,$Kind,$Sha,$Pull,$State,$Actor='fixture',$Issue=5){
    [pscustomobject]@{id=[long]$Id;login=$Actor;body="<!-- issuepilot-handoff:v1 target=local-implementation kind=$Kind issue=$Issue sha=$Sha pr=$Pull round=1 state=$State -->"+[Environment]::NewLine+"Fixture $Id"}
}
function Assert-True($Value,$Message){if(!$Value){throw $Message}}
try {
    $script:comments[1L]=New-FixtureComment 1 'error-repair' $oldSha 11 'blocked'
    $script:comments[2L]=New-FixtureComment 2 'review-correction' $newSha 11 'pending'
    $script:comments[3L]=New-FixtureComment 3 'review-correction' $oldSha 11 'pending'
    $script:comments[4L]=New-FixtureComment 4 'review-correction' $newSha 11 'pending' 'forged'
    Write-HybridRecord 'error-repair' @{state='pending';sha=$oldSha;pr=11;round=1;commentId=1}
    Write-HybridRecord 'correction' @{sha=$newSha;pr=11;round=1;commentId=2}
    $item=[pscustomobject]@{state='open';number=$n;labels=@([pscustomobject]@{name='implement'})}
    $before=Get-Content -LiteralPath (Get-HybridRecordPath 'error-repair') -Raw
    Assert-True ((Get-JobKind $item $repo) -ceq 'implement') 'Stale error repair won over verified correction'
    Assert-True ((Get-Content -LiteralPath (Get-HybridRecordPath 'error-repair') -Raw) -ceq $before) 'Queue mutated a record'
    Assert-True (Reconcile-PendingHandoffs) 'Fresh correction reconciliation failed'
    $record=Read-HybridRecord 'error-repair'
    Assert-True ($record.state -ceq 'blocked' -and $record.sha -ceq $oldSha -and $record.commentId -eq 1) 'Old handoff evidence was lost'
    $kind='implement'
    $prompt=Get-LocalCorrectionPrompt (Get-LocalCorrectionHandoff)
    Assert-True ($prompt -match 'Fixture 2' -and $prompt -notmatch 'Fixture [134]' -and $script:claimedHandoffs.Count -eq 1) 'Incorrect correction claims'
    Assert-True ($script:comments[3L].body -match 'state=pending' -and $script:comments[4L].body -match 'state=pending') 'Unrelated handoffs mutated'
    $kind='recover'
    $script:claimedHandoffs=@()
    $prompt=Get-LocalCorrectionPrompt (Get-LocalCorrectionHandoff)
    Assert-True ($prompt -match 'Fixture 2' -and $script:claimedHandoffs.Count -eq 1) 'Legitimate exact-head recovery failed'
    Complete-AgentHandoffs 'done'
    Assert-True ($script:comments[2L].body -match 'state=done') 'Completion status lost'
    foreach($case in 'wrong-actor','wrong-issue','wrong-pr','missing'){
        $script:comments[5L]=switch($case){
            'wrong-actor' {New-FixtureComment 5 'error-repair' $newSha 11 'pending' 'forged'}
            'wrong-issue' {New-FixtureComment 5 'error-repair' $newSha 11 'pending' 'fixture' 6}
            'wrong-pr' {New-FixtureComment 5 'error-repair' $newSha 12 'pending'}
            'missing' {New-FixtureComment 6 'error-repair' $newSha 11 'pending'}
        }
        Write-HybridRecord 'error-repair' @{state='pending';sha=$newSha;pr=11;round=1;commentId=5}
        Assert-True (!(Reconcile-PendingHandoffs)) "Untrusted $case accepted"
        Assert-True ((Read-HybridRecord 'error-repair').state -eq 'blocked') "Untrusted $case not retained as blocked"
    }
    $pr=$null;$worktree=$root
    Write-HybridRecord 'error-repair' @{state='pending';sha=$oldSha;pr=0;round=1;commentId=1}
    $rejected=$false
    try {Get-ErrorRepairPrompt|Out-Null}catch{if($_.Exception.Message -notmatch 'candidate head'){throw};$rejected=$true}
    Assert-True $rejected 'No-PR stale candidate head accepted'
    'PASS: stale ServiceHub handoff reproduction, exact current correction, locked reconciliation, spoofed comments and no-PR candidate identity'
} finally {
    $resolved=[IO.Path]::GetFullPath($root)
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -match '^issuepilot-reconcile-[a-f0-9]{32}$'){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

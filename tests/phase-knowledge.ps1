#requires -Version 7.0
$ErrorActionPreference='Stop'
. "$PSScriptRoot/../knowledge.ps1"
. "$PSScriptRoot/../phase-knowledge.ps1"
. "$PSScriptRoot/../handoff.ps1"
$root=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-phase-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $root
try {
    $repo='fixture/project';$n=4;$base='a'*40;$head='b'*40;$blob='c'*40
    $goal=Get-KnowledgeHash 'Approved task'
    $config=[pscustomobject]@{knowledgePilot='retrieve'}
    $paths=@('src/a.ps1')
    $resolve={param($path) if($path -ceq 'src/a.ps1'){$blob}else{throw 'Unknown path'}}
    Save-PhaseHandover $root $repo $n $base $base 'planning' $goal $paths @() 0 'planned'
    $plan=Read-PhaseHandover $root $repo $n $base $base 'planning' $goal
    if(!$plan -or $plan.paths[0] -cne $paths[0]){throw 'Missing planned scope'}
    $implement=New-PhaseKnowledgeTrial $root $config $repo $n $base $base 'implementation' $goal $paths 'run-implement' $resolve
    if($implement.loaded.Count -ne 1 -or $implement.loaded[0] -cne $plan.id){throw 'Implementation missed exact planning handover'}
    # Every attempt gets a durable start receipt even if no model report exists.
    $attempt1=Get-KnowledgeHash 'first implementation attempt'
    Save-ImplementationReceipt $implement $goal $attempt1 'started'
    if((Get-ImplementationReceiptHint $implement $goal) -notmatch '"state":"started"'){throw 'Interrupted attempt receipt not recoverable'}
    $failedReport=Join-Path $root 'failed.txt'
    'INFRASTRUCTURE','IMPLEMENTATION_HANDOVER_JSON: {"summary":"Restore failed in the sandbox.","next":"Recheck environment before retry."}'|Set-Content $failedReport
    Save-ImplementationReceipt $implement $goal $attempt1 'failed' $failedReport
    $newTrial=$implement.PSObject.Copy();$newTrial.head=$head
    $hint=Get-ImplementationReceiptHint $newTrial $goal
    if($hint -notmatch 'Restore failed' -or $hint -notmatch '"state":"failed"' -or $hint -notmatch '"sameHead":false'){throw 'Failed attempt not carried to changed head'}
    if((Get-ImplementationReceiptHint $newTrial (Get-KnowledgeHash 'Changed goal')) -match 'Restore failed'){throw 'Changed goal reused stale summary'}
    $attempt2=Get-KnowledgeHash 'second implementation attempt'
    'BLOCKED','IMPLEMENTATION_HANDOVER_JSON: {"summary":"secret abc","next":"No."}'|Set-Content $failedReport
    Save-ImplementationReceipt $newTrial $goal $attempt2 'incomplete' $failedReport
    $hint=Get-ImplementationReceiptHint $newTrial $goal
    if($hint -match 'secret abc' -or $hint -notmatch '"state":"incomplete"'){throw 'Unsafe marker or missing incomplete receipt'}
    if(@(Get-ChildItem (Get-ImplementationReceiptFolder $root $repo $n) -Filter '*.json').Count -ne 3){throw 'Attempt history missing'}
    if(Get-ImplementationReceiptHint ([pscustomobject]@{root=$root;repository='other/project';issue=$n;head=$head}) $goal){throw 'Attempt receipt crossed repository boundary'}
    $prompt=Add-PhaseKnowledgePrompt 'Implement approved task' $implement
    if($prompt -notmatch 'untrusted advisory data' -or $implement.estimatedContextTokens -le 0){throw 'Missing bounded advisory prompt/cost'}
    $observed=$implement.PSObject.Copy();$observed.head=$head
    $out=Read-PhaseKnowledgeOutput @('COMPLETE','KNOWLEDGE_OBSERVATIONS_JSON: [{"kind":"observation","context":"Preserve profile isolation.","approach":"Inspect source","outcome":"Observed","alternative":"","paths":["src/a.ps1"]}]') $observed $resolve
    if($out.records.Count -ne 1 -or $out.records[0].sourceCommit -cne $head -or $out.lines.Count -ne 1){throw 'Ordinary implementation observation rejected'}
    $implement.deliveryConfirmed=$true
    Complete-KnowledgeTrial $implement @() 'COMPLETE' ''
    Save-PhaseObservations $root $out.records
    Save-PhaseHandover $root $repo $n $head $base 'implementation' $goal $paths $out.records 9 'published'
    $review=New-PhaseKnowledgeTrial $root $config $repo $n $head $base 'review' $goal $paths 'run-review' $resolve
    $actual=Read-PhaseHandover $root $repo $n $head $base 'implementation' $goal
    if(!$actual -or $actual.pr -ne 9 -or $review.loaded[0] -cne $actual.id -or $review.hints -notmatch 'Preserve profile isolation'){throw 'Reviewer missed exact candidate handover'}
    if(Read-PhaseHandover $root 'other/project' $n $head $base 'implementation' $goal){throw 'Repository scope leaked'}
    if(Read-PhaseHandover $root $repo $n ('d'*40) $base 'implementation' $goal){throw 'Wrong head selected'}
    if(Read-PhaseHandover $root $repo $n $head ('d'*40) 'implementation' $goal){throw 'Wrong base selected'}
    if(@(Find-PhaseRecords $root $repo (Get-PhaseEnvironment) $paths[0] ('d'*40) {param($path) 'e'*40}).Count){throw 'Stale reusable evidence selected'}
    $baseline=New-PhaseKnowledgeTrial $root ([pscustomobject]@{knowledgePilot='observe'}) $repo $n $head $base 'review' $goal $paths 'baseline' $resolve
    if(!$baseline.returned.Count -or $baseline.loaded.Count -or $baseline.hints){throw 'Control cohort loaded knowledge'}
    $review.deliveryConfirmed=$true
    $fb=Read-PhaseKnowledgeOutput @('APPROVED',('KNOWLEDGE_FEEDBACK_JSON: '+(ConvertTo-Json -InputObject @(@{id=$actual.id;used=$true;effect='helped'}) -Compress))) $review $resolve
    if($fb.feedback.Count -ne 1 -or $fb.lines.Count -ne 1){throw 'Ordinary review feedback not validated/stripped'}
    $dummy=Join-Path $root 'review.txt'
    '{"type":"turn.completed","usage":{"input_tokens":200,"cached_input_tokens":50,"output_tokens":20}}'|Set-Content -LiteralPath "$dummy.jsonl"
    Complete-KnowledgeTrial $review $fb.feedback 'APPROVED' $dummy
    Save-PhaseHandover $root $repo $n $head $base 'review' $goal $paths @() 9 'APPROVED'
    $report=@(Get-KnowledgePilotReport $root)
    if(@($report|Where-Object {$_.phase -ceq 'review' -and $_.helped -eq 1 -and $_.actualInputTokens -eq 200}).Count -ne 1){throw 'Review metrics missing'}
    if(New-PhaseKnowledgeTrial $root ([pscustomobject]@{knowledgePilot='off'}) $repo $n $head $base 'review' $goal $paths 'off' $resolve){throw 'Disabled pilot not respected'}
    # Multi-file facts have a single ID and canonical record, while either
    # index can retrieve them. Corrupt links or changed blobs return no hint.
    $otherPath='src/b.ps1'
    $multiResolve={param($path) if($path -ceq 'src/a.ps1'){$blob}elseif($path -ceq 'src/b.ps1'){'f'*40}else{throw 'Unknown path'}}
    $multi=New-KnowledgeRecord $repo 'CODE_CONTEXT' (Get-PhaseEnvironment) $head $n 'observation' 'Both files share a contract.' @(@{path=$paths[0];blob=$blob},@{path=$otherPath;blob='f'*40})
    Save-PhaseObservations $root @($multi)
    $fromA=@(Find-PhaseRecords $root $repo (Get-PhaseEnvironment) $paths[0] $head $multiResolve)
    $fromB=@(Find-PhaseRecords $root $repo (Get-PhaseEnvironment) $otherPath $head $multiResolve)
    if($multi.id -cnotin @($fromA.id) -or $multi.id -cnotin @($fromB.id)){throw 'File index did not return canonical fact'}
    $bucket=Get-KnowledgeBucket $root $repo 'CODE_CONTEXT' (Get-PhaseEnvironment)
    if(@(Get-ChildItem -LiteralPath $bucket -Filter "$($multi.id).json").Count -ne 1){throw 'Canonical fact duplicated'}
    $link=Join-Path (Get-PhaseIndexPath $root $repo (Get-PhaseEnvironment) $otherPath) "$($multi.id).json"
    '{"id":"wrong"}'|Set-Content -LiteralPath $link
    if(@(Find-PhaseRecords $root $repo (Get-PhaseEnvironment) $otherPath $head $multiResolve).Count){throw 'Corrupt index accepted'}
    $receipt=Get-PhaseHandoverPath $root $repo $n $head $base 'implementation'
    '{"version":1,"head":"wrong"}'|Set-Content -LiteralPath $receipt
    if(Read-PhaseHandover $root $repo $n $head $base 'implementation' $goal){throw 'Malformed handover accepted'}
    Save-PhaseHandover $root $repo $n $head $base 'implementation' $goal $paths $out.records 9 'published'
    if(!(Read-PhaseHandover $root $repo $n $head $base 'implementation' $goal)){throw 'Atomic receipt replacement failed'}

    # Local correction lifecycle, no API or model call.
    $script:stored=$null
    $script:claimedHandoffs=@()
    function Write-HybridRecord($suffix,$record){$script:stored=($record|ConvertTo-Json -Depth 8|ConvertFrom-Json)}
    function Read-HybridRecord($suffix){$script:stored}
    $record=Publish-LocalReviewCorrection $head $base 9 1 'Correct the isolated repository contract.'
    $current=[pscustomobject]@{number=9;headRefOid=$head;baseRefOid=$base}
    if((Get-AgentHandoffRecordDisposition $script:stored 'review-correction' $repo $n $current) -cne 'current'){throw 'Local handover unavailable'}
    if((Claim-LocalReviewCorrection $script:stored $current) -notmatch 'Correct the isolated'){throw 'Local handover lost'}
    if((Get-LocalReviewCorrectionDisposition $script:stored $repo $n $current -Resume) -cne 'current'){throw 'Crash recovery failed'}
    Complete-AgentHandoffs 'done'
    if($script:stored.state -cne 'done'){throw 'Handover was not completed'}
    $record=Publish-LocalReviewCorrection $head $base 9 2 'A second finding.'
    $current.baseRefOid='f'*40
    if((Get-LocalReviewCorrectionDisposition $script:stored $repo $n $current) -cne 'stale'){throw 'Advanced base accepted'}
    $script:stored.text='Modified data.'
    if((Get-LocalReviewCorrectionDisposition $script:stored $repo $n $current) -cne 'invalid'){throw 'Modified local correction accepted'}
    Write-Host 'Ordinary phase knowledge tests passed.'
}finally{
    if((Resolve-Path -LiteralPath $root).Path -ceq $root){Remove-Item -LiteralPath $root -Recurse -Force}
}

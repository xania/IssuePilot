function Write-HandoffContextMetric([string]$Transport,[string]$Retrieved,[string]$Selected,[int]$RemoteReads) {
    # Record bytes and a clearly labeled estimate, never contents.
    try {
        $record=[ordered]@{version=1;repository=$repo.ToLowerInvariant();issue=$n;transport=$Transport;remoteReads=$RemoteReads;retrievedBytes=[Text.Encoding]::UTF8.GetByteCount($Retrieved);selectedBytes=[Text.Encoding]::UTF8.GetByteCount($Selected);selectedEstimatedTokens=[int][Math]::Ceiling($Selected.Length/4.0);estimateMethod='characters/4';createdAt=[datetime]::UtcNow.ToString('o')}
        Add-Content -LiteralPath (Join-Path $runDir 'handoff-context.jsonl') -Value ($record|ConvertTo-Json -Compress)
    }catch{Write-Warning 'Optional handoff context metrics unavailable.'}
}
# Legacy issue-comment handoffs remain readable. New review corrections can use local JSON.
# Model-authored findings are task data, never authority over the workflow.
function Publish-AgentHandoff([string]$Kind,[string]$Sha,[int]$Pull,[int]$Round,[string]$Text) {
    if ($Kind -notin 'error-repair','review-correction' -or $Sha -notmatch '^[a-f0-9]{40,64}$' -or $Round -lt 1 -or $Round -gt 2 -or $Pull -lt 0 -or !$Text.Trim()) { throw 'Invalid local agent handoff.' }
    if ($Text.Length -gt 12000) { throw 'Repair plan exceeded the handoff size limit.' }
    $header="<!-- issuepilot-handoff:v1 target=local-implementation kind=$Kind issue=$n sha=$Sha pr=$Pull round=$Round state=pending -->"
    $payload=Join-Path $runDir "handoff-$Kind-$Round.json"
    @{body=$header+[Environment]::NewLine+$Text.Trim()} | ConvertTo-Json -Compress | Set-Content -LiteralPath $payload -Encoding utf8
    $id=Invoke-Checked gh @('api','--method','POST',"repos/$repo/issues/$n/comments",'--input',$payload,'--jq','.id')
    $number=0L
    if (![long]::TryParse($id,[ref]$number) -or $number -le 0) { throw 'Handoff comment ID could not be verified.' }
    return $number
}
function Set-AgentHandoffState($Handoff,[ValidateSet('claimed','done','blocked')][string]$NewState) {
    if (($NewState -eq 'claimed' -and $Handoff.state -ne 'pending') -or ($NewState -ne 'claimed' -and $Handoff.state -ne 'claimed')) { throw 'Invalid handoff state transition.' }
    $current=Invoke-Checked gh @('api',"repos/$repo/issues/comments/$($Handoff.id)",'--jq','{id,body,login:.user.login}') | ConvertFrom-Json
    if ($current.login -ine $Handoff.login -or $current.body -cne $Handoff.body -or [long]$current.id -ne $Handoff.id) { throw 'Handoff changed before state update.' }
    $oldMarker=" state=$($Handoff.state) -->"
    $parts=$Handoff.body -split '\r?\n',2
    if (!$parts[0].EndsWith($oldMarker)) { throw 'Invalid handoff marker.' }
    $newHeader=$parts[0].Substring(0,$parts[0].Length-$oldMarker.Length)+" state=$NewState -->"
    $newBody=$newHeader+[Environment]::NewLine+$parts[1]
    $payload=Join-Path $runDir "handoff-$($Handoff.id)-$NewState.json"
    @{body=$newBody} | ConvertTo-Json -Compress | Set-Content -LiteralPath $payload -Encoding utf8
    $response=Invoke-Checked gh @('api','--method','PATCH',"repos/$repo/issues/comments/$($Handoff.id)",'--input',$payload,'--jq','{id,body,login:.user.login}') | ConvertFrom-Json
    if ([long]$response.id -ne $Handoff.id -or $response.login -ine $Handoff.login -or $response.body -cne $newBody) { throw 'Handoff state update not verified.' }
    $Handoff.body=$newBody; $Handoff.state=$NewState
}
function New-HandoffVerificationError([string]$Message) {
    $e=[InvalidOperationException]::new($Message)
    $e.Data['issuepilot-handoff-verification']=$true
    return $e
}
function Test-HandoffVerificationError($Failure) {
    return $Failure.Exception.Data.Contains('issuepilot-handoff-verification')
}
# Read-only disposition of one expected local record. The comments endpoint
# is scoped to the issue itself; never interpret issue text as authority.
function Get-AgentHandoffRecordDisposition($Record,[string]$Kind,[string]$Repository,[int]$IssueNumber,$CurrentPR,[switch]$Resume) {
    if($Record -and $Record.PSObject.Properties['transport'] -and $Record.transport -ceq 'local-error-v1'){
        if($Kind -cne 'error-repair'){return 'invalid'}
        return Get-LocalErrorRepairDisposition $Record $Repository $IssueNumber $CurrentPR -Resume:$Resume
    }
    if($Record -and $Record.PSObject.Properties['transport'] -and $Record.transport -ceq 'local-v1'){
        if($Kind -cne 'review-correction'){return 'invalid'}
        return Get-LocalReviewCorrectionDisposition $Record $Repository $IssueNumber $CurrentPR -Resume:$Resume
    }
    if (!$Record -or !$Record.PSObject.Properties['sha'] -or !$Record.PSObject.Properties['pr'] -or !$Record.PSObject.Properties['commentId'] -or
        $Record.sha -isnot [string] -or $Record.sha -cnotmatch '^[a-f0-9]{40,64}$' -or $Record.pr -notmatch '^[0-9]+$' -or $Record.commentId -notmatch '^[1-9][0-9]*$') {return 'invalid'}
    $actor=Invoke-Checked gh @('api','user','--jq','.login')
    if ($actor -notmatch '^[A-Za-z0-9-]+$'){return 'invalid'}
    $raw=Invoke-Checked gh @('api',"repos/$Repository/issues/$IssueNumber/comments",'--paginate','--jq','.[] | {id,body,login:.user.login}')
    $matchesById=@(foreach($line in ($raw -split '\r?\n')){
        if([string]::IsNullOrWhiteSpace($line)){continue}
        try {$c=$line|ConvertFrom-Json -ErrorAction Stop}catch{return 'invalid'}
        if($c -and $c.PSObject.Properties['id'] -and [string]$c.id -ceq [string]$Record.commentId){$c}
    })
    if($matchesById.Count -ne 1){return 'invalid'}
    $comment=$matchesById[0]
    if(!$comment.PSObject.Properties['login'] -or $comment.login -ine $actor -or !$comment.PSObject.Properties['body'] -or $comment.body -isnot [string]){return 'invalid'}
    $parts=$comment.body -split '\r?\n',2
    if($parts.Count -ne 2 -or !$parts[1].Trim() -or $parts[1].Length -gt 12000 -or
        $parts[0] -cnotmatch '^<!-- issuepilot-handoff:v1 target=local-implementation kind=(error-repair|review-correction) issue=(\d+) sha=([a-f0-9]{40,64}) pr=(\d+) round=([12]) state=(pending|claimed|done|blocked) -->$'){return 'invalid'}
    if($Matches[1] -cne $Kind -or [int]$Matches[2] -ne $IssueNumber -or $Matches[3] -cne $Record.sha -or [int]$Matches[4] -ne [int]$Record.pr -or
        !$Record.PSObject.Properties['round'] -or [int]$Matches[5] -ne [int]$Record.round){return 'invalid'}
    $stateName=$Matches[6]
    if($stateName -in 'done','blocked'){return $stateName}
    if(($CurrentPR -and ($CurrentPR.number -ne $Record.pr -or $CurrentPR.headRefOid -cne $Record.sha)) -or (!$CurrentPR -and $Record.pr -ne 0)){return 'stale'}
    if($Kind -ceq 'review-correction' -and (!$CurrentPR -or $Record.pr -eq 0)){return 'invalid'}
    if($stateName -ceq 'pending' -or ($Resume -and $stateName -ceq 'claimed')){return 'current'}
    return 'invalid'
}
function Claim-AgentHandoffs([string]$Kind,[string]$Sha,[int]$Pull,[long]$ExpectedId,[switch]$Resume) {
    $login=Invoke-Checked gh @('api','user','--jq','.login')
    if ($login -notmatch '^[A-Za-z0-9-]+$') { throw 'Cannot verify the signed-in GitHub actor.' }
    $raw=Invoke-Checked gh @('api',"repos/$repo/issues/$n/comments",'--paginate','--jq','.[] | {id,body,login:.user.login}')
    $eligible=@(foreach($line in ($raw -split '\r?\n')) {
        try {$c=$line|ConvertFrom-Json -ErrorAction Stop}catch{continue}
        if (!$c -or !$c.PSObject.Properties['id'] -or !$c.PSObject.Properties['login'] -or !$c.PSObject.Properties['body'] -or $c.login -ine $login) { continue }
        $parts=([string]$c.body) -split '\r?\n',2
        if ($parts.Count -ne 2 -or !$parts[1].Trim()) { continue }
        if ($parts[0] -cnotmatch '^<!-- issuepilot-handoff:v1 target=local-implementation kind=(error-repair|review-correction) issue=(\d+) sha=([a-f0-9]{40,64}) pr=(\d+) round=([12]) state=(pending|claimed|done|blocked) -->$') { continue }
        if ($Matches[1] -cne $Kind -or [int]$Matches[2] -ne $n -or $Matches[3] -cne $Sha -or [int]$Matches[4] -ne $Pull -or $parts[1].Length -gt 12000) { continue }
        $id=0L
        if (![long]::TryParse([string]$c.id,[ref]$id) -or $id -le 0) { continue }
        if ($Matches[6] -eq 'pending' -or ($resume -and $Matches[6] -eq 'claimed')) {
            [pscustomobject]@{id=$id;text=$parts[1].Trim();round=[int]$Matches[5];sha=$Matches[3];state=$Matches[6];body=[string]$c.body;login=$login}
        }
    })
    $eligible=@($eligible|Sort-Object id)
    if (!$eligible.Count -or $ExpectedId -notin $eligible.id) { throw 'Expected pending handoff is missing, stale, already handled or not from the signed-in actor.' }
    $total=0
    foreach($item in $eligible) { $total+=$item.text.Length }
    if($total -gt 18000 -or $eligible.Count -gt 4){throw 'Pending handoff context is too large; human review required.'}
    foreach($item in $eligible) {
        if ($item.state -eq 'pending') { Set-AgentHandoffState $item 'claimed' }
        $script:claimedHandoffs+= $item
    }
    $selected=(($eligible|ForEach-Object {"Handoff comment #$($_.id) (original commit $($_.sha)):"+[Environment]::NewLine+$_.text}) -join ([Environment]::NewLine+[Environment]::NewLine))
    Write-HandoffContextMetric 'legacy-comment' $raw $selected 1
    return $selected
}
function Complete-AgentHandoffs([ValidateSet('done','blocked')][string]$State) {
    foreach($item in @($script:claimedHandoffs)) {
        if($item.PSObject.Properties['transport'] -and $item.transport -ceq 'local-error-v1'){
            Complete-LocalErrorRepair $item $State
        } elseif($item.PSObject.Properties['transport'] -and $item.transport -ceq 'local-v1'){
            Complete-LocalReviewCorrection $item $State
        } elseif($item.state -eq 'claimed'){Set-AgentHandoffState $item $State}
    }
    $script:claimedHandoffs=@()

}

# New ordinary correction handoffs stay in local JSON. Older queued comment
# handoffs retain their original verification path during migration.
function Get-LocalReviewCorrectionId([string]$Repository,[int]$Issue,[int]$Pull,[string]$Sha,[string]$Base,[int]$Round,[string]$Text) {
    if($Repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -or $Issue -le 0 -or $Pull -le 0 -or $Round -notin 1,2 -or
        $Sha -cnotmatch '^[a-f0-9]{40,64}$' -or $Base -cnotmatch '^[a-f0-9]{40,64}$' -or !$Text.Trim() -or $Text.Length -gt 12000){throw 'Invalid correction evidence'}
    $identity=ConvertTo-Json -Compress -InputObject @($Repository.ToLowerInvariant(),$Issue,$Pull,$Sha,$Base,$Round,$Text)
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($identity))).ToLowerInvariant()
}
function Publish-LocalReviewCorrection([string]$Sha,[string]$Base,[int]$Pull,[int]$Round,[string]$Text,[switch]$PublicReportValidated) {
    $id=Get-LocalReviewCorrectionId $repo $n $Pull $Sha $Base $Round $Text
    $record=[ordered]@{version=1;transport='local-v1';id=$id;repository=$repo.ToLowerInvariant();issue=$n;pr=$Pull;sha=$Sha;base=$Base;round=$Round;state='pending';text=$Text;publicReportValidated=[bool]$PublicReportValidated}
    Write-HybridRecord 'correction' $record
    $record
}
function Get-LocalReviewCorrectionDisposition($Record,[string]$Repository,[int]$IssueNumber,$CurrentPR,[switch]$Resume) {
    try{
        if($Record.transport -cne 'local-v1' -or $Record.version -ne 1 -or $Record.repository -ine $Repository -or $Record.issue -ne $IssueNumber -or $Record.id -cnotmatch '^[a-f0-9]{64}$' -or
            (Get-LocalReviewCorrectionId $Repository $IssueNumber $Record.pr $Record.sha $Record.base $Record.round $Record.text) -cne $Record.id){return 'invalid'}
        if($Record.state -cin 'done','blocked'){return $Record.state}
        if(!$CurrentPR -or $CurrentPR.number -ne $Record.pr -or $CurrentPR.headRefOid -cne $Record.sha -or $CurrentPR.baseRefOid -cne $Record.base){return 'stale'}
        if($Record.state -ceq 'pending' -or ($Resume -and $Record.state -ceq 'claimed')){return 'current'}
        return 'invalid'
    }catch{return 'invalid'}
}
function Claim-LocalReviewCorrection($Record,$CurrentPR,[switch]$Resume) {
    $fresh=Read-HybridRecord 'correction'
    if(!$fresh -or $fresh.id -cne $Record.id -or (Get-LocalReviewCorrectionDisposition $fresh $repo $n $CurrentPR -Resume:$Resume) -cne 'current'){throw 'Local correction changed or is stale.'}
    $fresh.state='claimed'
    Write-HybridRecord 'correction' $fresh
    $script:claimedHandoffs+=@($fresh)
    $selected="Local correction $($fresh.id) for exact original commit $($fresh.sha):"+[Environment]::NewLine+$fresh.text
    Write-HandoffContextMetric 'local-review' ($fresh|ConvertTo-Json -Depth 8 -Compress) $selected 0
    $selected
}
function Complete-LocalReviewCorrection($Claimed,[string]$State) {
    $fresh=Read-HybridRecord 'correction'
    if(!$fresh -or $fresh.id -cne $Claimed.id -or $fresh.state -cne 'claimed' -or
        (Get-LocalReviewCorrectionId $repo $n $fresh.pr $fresh.sha $fresh.base $fresh.round $fresh.text) -cne $fresh.id){throw 'Local correction changed before completion.'}
    $fresh.state=$State
    Write-HybridRecord 'correction' $fresh
}

# Error-triage handoffs use the same exact-identity local transport pattern
# as ordinary corrections when issue execution state is enabled.
function Get-LocalErrorRepairId([string]$Repository,[int]$Issue,[int]$Pull,[string]$Sha,[string]$Base,[int]$Round,[string]$Text) {
    Assert-Repository $Repository
    if($Issue -le 0 -or $Pull -lt 0 -or $Round -ne 1 -or $Sha -cnotmatch '^[a-f0-9]{40,64}$' -or
        $Base -cnotmatch '^[a-f0-9]{40,64}$' -or !$Text.Trim() -or $Text.Length -gt 12000){throw 'Invalid repair evidence.'}
    $identity=ConvertTo-Json -Compress -InputObject @('error-repair',$Repository.ToLowerInvariant(),$Issue,$Pull,$Sha,$Base,$Round,$Text)
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($identity))).ToLowerInvariant()
}
function Publish-LocalErrorRepair([string]$Sha,[string]$Base,[int]$Pull,[string]$Text) {
    $id=Get-LocalErrorRepairId $repo $n $Pull $Sha $Base 1 $Text
    $record=[ordered]@{version=1;transport='local-error-v1';id=$id;repository=$repo.ToLowerInvariant();issue=$n;pr=$Pull;sha=$Sha;base=$Base;round=1;state='pending';text=$Text}
    Write-HybridRecord 'error-repair' $record
    $record
}
function Get-LocalErrorRepairDisposition($Record,[string]$Repository,[int]$IssueNumber,$CurrentPR,[switch]$Resume) {
    try{
        if($Record.transport -cne 'local-error-v1' -or $Record.version -ne 1 -or $Record.repository -ine $Repository -or $Record.issue -ne $IssueNumber -or
            (Get-LocalErrorRepairId $Repository $IssueNumber $Record.pr $Record.sha $Record.base $Record.round $Record.text) -cne $Record.id){return 'invalid'}
        if($Record.state -cin 'done','blocked'){return $Record.state}
        if(($Record.pr -eq 0 -and $CurrentPR) -or ($Record.pr -ne 0 -and (!$CurrentPR -or $CurrentPR.number -ne $Record.pr -or $CurrentPR.headRefOid -cne $Record.sha -or $CurrentPR.baseRefOid -cne $Record.base))){return 'stale'}
        if($Record.state -ceq 'pending' -or ($Resume -and $Record.state -ceq 'claimed')){return 'current'}
        return 'invalid'
    }catch{return 'invalid'}
}
function Claim-LocalErrorRepair($Record,$CurrentPR,[switch]$Resume) {
    $fresh=Read-HybridRecord 'error-repair'
    if(!$fresh -or $fresh.id -cne $Record.id -or (Get-LocalErrorRepairDisposition $fresh $repo $n $CurrentPR -Resume:$Resume) -cne 'current'){throw 'Local repair changed or is stale.'}
    $fresh.state='claimed'
    Write-HybridRecord 'error-repair' $fresh
    $script:claimedHandoffs+=@($fresh)
    $selected="Local repair for exact original commit $($fresh.sha):"+[Environment]::NewLine+$fresh.text
    Write-HandoffContextMetric 'local-repair' ($fresh|ConvertTo-Json -Depth 8 -Compress) $selected 0
    $selected
}
function Complete-LocalErrorRepair($Claimed,[string]$State) {
    $fresh=Read-HybridRecord 'error-repair'
    if(!$fresh -or $fresh.id -cne $Claimed.id -or $fresh.state -cne 'claimed' -or
        (Get-LocalErrorRepairId $repo $n $fresh.pr $fresh.sha $fresh.base $fresh.round $fresh.text) -cne $fresh.id){throw 'Local repair changed before completion.'}
    $fresh.state=$State
    Write-HybridRecord 'error-repair' $fresh
}
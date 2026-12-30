# A single machine-readable, human-readable issue comment is the handoff.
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
    return (($eligible|ForEach-Object {"Handoff comment #$($_.id) (original commit $($_.sha)):"+[Environment]::NewLine+$_.text}) -join ([Environment]::NewLine+[Environment]::NewLine))
}
function Complete-AgentHandoffs([ValidateSet('done','blocked')][string]$State) {
    foreach($item in @($script:claimedHandoffs)) {
        if($item.state -eq 'claimed'){Set-AgentHandoffState $item $State}
    }
    $script:claimedHandoffs=@()

}

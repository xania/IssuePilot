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
        if ($Matches[1] -ne $Kind -or [int]$Matches[2] -ne $n -or [int]$Matches[4] -ne $Pull -or $parts[1].Length -gt 12000) { continue }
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

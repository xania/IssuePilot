$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../handoff.ps1')
$root=(New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-handoff-test-'+[guid]::NewGuid().ToString('N')))).FullName
$runDir=$root;$repo='fixture/project';$n=36;$sha='a'*40;$script:claimedHandoffs=@();$script:comments=@{};$script:seq=0L
function Invoke-Checked($File,$A){
    if($File -ne 'gh' -or $A[0] -ne 'api'){throw 'Unexpected mock call'}
    if($A[1] -eq 'user'){return 'fixture'}
    if($A[1] -eq '--method'){
        $body=(Get-Content -LiteralPath $A[5] -Raw|ConvertFrom-Json).body
        if($A[2] -eq 'POST'){
            $script:seq++
            $script:comments[$script:seq]=[pscustomobject]@{id=$script:seq;body=$body;login='fixture'}
            return [string]$script:seq
        }
        if($A[2] -eq 'PATCH'){
            $id=[long]($A[3] -split '/')[-1]
            $script:comments[$id].body=$body
            return ($script:comments[$id]|ConvertTo-Json -Compress)
        }
    }
    if($A[1] -match '/issues/comments/(\d+)$'){return ($script:comments[[long]$Matches[1]]|ConvertTo-Json -Compress)}
    if($A[1] -match '/issues/36/comments$'){return (($script:comments.Values|ForEach-Object {$_|ConvertTo-Json -Compress}) -join [Environment]::NewLine)}
    throw 'Unexpected mock API path'
}
try{
    $id1=Publish-AgentHandoff 'error-repair' $sha 44 1 'Repair A'
    $id2=Publish-AgentHandoff 'error-repair' $sha 44 1 'Repair B'
    $other=Publish-AgentHandoff 'error-repair' ('b'*40) 44 1 'Earlier commit still pending'
    $otherPR=Publish-AgentHandoff 'error-repair' $sha 45 1 'Unrelated PR'
    $spoof=Publish-AgentHandoff 'error-repair' $sha 44 1 'Untrusted author'
    $script:comments[$spoof].login='another-user'
    $kind='repair'
    $text=Claim-AgentHandoffs 'error-repair' $sha 44 $id2
    if($text -notmatch 'Repair A[\s\S]*Repair B' -or $text -match 'Untrusted|Unrelated PR|Earlier commit still pending' -or $script:claimedHandoffs.Count -ne 2){throw 'Wrong pending comment selection'}
    if($script:comments[$id1].body -notmatch 'state=claimed' -or $script:comments[$id2].body -notmatch 'state=claimed'){throw 'Claim flags missing'}
    $script:claimedHandoffs=@()
    $kind='repair-recover'
    $text=Claim-AgentHandoffs 'error-repair' $sha 44 $id2 -Resume
    if($script:claimedHandoffs.Count -ne 2){throw 'Recovery did not retrieve same-head claimed handoffs'}
    if($script:comments[$other].body -notmatch 'state=pending'){throw 'Earlier commit handoff was modified'}
    Complete-AgentHandoffs 'done'
    if($script:comments[$id1].body -notmatch 'state=done' -or $script:comments[$id2].body -notmatch 'state=done'){throw 'Done flag missing'}
    $kind='repair';$rejected=$false
    try{Claim-AgentHandoffs 'error-repair' $sha 44 $id2|Out-Null}catch{$rejected=$true}
    if(!$rejected){throw 'Completed comment selected again'}
    $id3=Publish-AgentHandoff 'error-repair' $sha 44 1 'Repair C'
    Claim-AgentHandoffs 'error-repair' $sha 44 $id3|Out-Null
    Complete-AgentHandoffs 'blocked'
    if($script:comments[$id3].body -notmatch 'state=blocked'){throw 'Blocked flag missing'}
    # Local pilot repair transport never fetches/posts detailed GitHub comments.
    function Assert-Repository($Name){if($Name -cne 'fixture/project'){throw 'Unexpected repository'}}
    function Write-HybridRecord($Suffix,$Record){$Record|ConvertTo-Json -Depth 8 -Compress|Set-Content -LiteralPath (Join-Path $root "$Suffix.json")}
    function Read-HybridRecord($Suffix){Get-Content -LiteralPath (Join-Path $root "$Suffix.json") -Raw|ConvertFrom-Json}
    $base='c'*40;$before=$script:seq
    $null=Publish-LocalErrorRepair $sha $base 44 'Bounded private repair data'
    $record=Read-HybridRecord 'error-repair'
    $current=[pscustomobject]@{number=44;headRefOid=$sha;baseRefOid=$base}
    if((Get-AgentHandoffRecordDisposition $record 'error-repair' $repo $n $current) -cne 'current'){throw 'Local repair not eligible'}
    $stale=$current.PSObject.Copy();$stale.baseRefOid='b'*40
    if((Get-AgentHandoffRecordDisposition $record 'error-repair' $repo $n $stale) -cne 'stale'){throw 'Old base accepted'}
    $forged=$record.PSObject.Copy();$forged.text='Other task'
    if((Get-AgentHandoffRecordDisposition $forged 'error-repair' $repo $n $current) -cne 'invalid'){throw 'Unbound local handoff accepted'}
    $text=Claim-LocalErrorRepair $record $current
    if($text -notmatch 'Bounded private repair data' -or $script:seq -ne $before -or $script:claimedHandoffs.Count -ne 1){throw 'Local transport leaked or lost repair data'}
    Complete-AgentHandoffs 'done'
    if((Read-HybridRecord 'error-repair').state -cne 'done' -or $script:seq -ne $before){throw 'Local repair completion not durable'}
    $null=Publish-LocalErrorRepair $sha $base 0 'Unpublished candidate repair'
    $noPr=Read-HybridRecord 'error-repair'
    if((Get-AgentHandoffRecordDisposition $noPr 'error-repair' $repo $n $null) -cne 'current' -or
       (Get-AgentHandoffRecordDisposition $noPr 'error-repair' $repo $n $current) -cne 'stale'){throw 'No-PR repair scope broken'}
    $metrics=@(Get-Content -LiteralPath (Join-Path $runDir 'handoff-context.jsonl') | ForEach-Object {$_|ConvertFrom-Json})
    if(!@($metrics|Where-Object {$_.transport -eq 'legacy-comment' -and $_.remoteReads -eq 1 -and $_.retrievedBytes -gt $_.selectedBytes}).Count -or
       !@($metrics|Where-Object {$_.transport -eq 'local-repair' -and $_.remoteReads -eq 0 -and $_.selectedBytes -gt 0}).Count){throw 'Actual handoff context measurement missing'}
    'PASS: one comment per handoff; deterministic pending filter, trusted author, informative SHA, PR scope, ordered claims, recovery, done/blocked flags'
} finally {
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    $resolved=[IO.Path]::GetFullPath($root)
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and ([IO.Path]::GetFileName($resolved) -match '^issuepilot-handoff-test-[a-f0-9]{32}$')){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

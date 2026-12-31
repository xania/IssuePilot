$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../provenance.ps1"
$owner=[pscustomobject]@{login='owner';id=42}
$base='a'*40; $pin='b'*40; $other='c'*40
function New-Evidence([string]$Sha,[int]$Author=42,[bool]$Verified=$true,[int]$Committer=42) {
    [pscustomobject]@{sha=$Sha;author=[pscustomobject]@{id=$Author;login=if($Author -eq 42){'owner'}else{'foreign'}};committer=[pscustomobject]@{id=$Committer;login=if($Committer -eq 42){'owner'}else{'web-flow'}};commit=[pscustomobject]@{verification=[pscustomobject]@{verified=$Verified;reason=if($Verified){'valid'}else{'unsigned'}}}}
}
function New-Compare($Entries,[string]$Status='ahead',[string]$MergeBase=$base,[int]$Count=-1) {
    if ($Count -lt 0) {$Count=@($Entries).Count}
    [pscustomobject]@{status=$Status;total_commits=$Count;ahead_by=$Count;base_commit=[pscustomobject]@{sha=$base};merge_base_commit=[pscustomobject]@{sha=$MergeBase};commits=@($Entries)}
}
function New-ReadMetadata($Comparison,[bool]$Moved,[bool]$DefaultChanged,[bool]$OwnerChanged) {
    # Per-verification fixture state, allocated by this call and captured only
    # by its returned provider. No globals or script-scoped mutable state.
    $state=[pscustomobject]@{RefReads=0; RepoReads=0}
    $b=$base;$p=$pin;$o=$other
    return {
        param($Endpoint)
        switch -Regex ($Endpoint) {
            '^repos/owner/module$' {
                $state.RepoReads++
                return [pscustomobject]@{id=17;full_name='owner/module';owner=[pscustomobject]@{id=if($OwnerChanged -and $state.RepoReads -gt 1){99}else{42};login='owner'};default_branch=if($DefaultChanged -and $state.RepoReads -gt 1){'main'}else{'trunk'}}
            }
            '^repos/owner/module/git/ref/heads/trunk$' {
                $state.RefReads++
                return [pscustomobject]@{ref='refs/heads/trunk';object=[pscustomobject]@{type='commit';sha=if($Moved -and $state.RefReads -gt 1){$o}else{$b}}}
            }
            "^repos/owner/module/commits/$p$" { return [pscustomobject]@{sha=$p;commit=[pscustomobject]@{tree=[pscustomobject]@{sha=('d'*40)}}} }
            '^repos/owner/module/compare/.*[?&]page=([0-9]+)$' {
                if($Comparison -is [array]) {return $Comparison[[int]$Matches[1]-1]}
                return $Comparison
            }
            default {throw "Unexpected fixture endpoint $Endpoint"}
        }
    }.GetNewClosure()
}
function New-SignatureEvidence([string]$Mode='owner') {
    return {
        param($Repository,$Sha)
        $actor=[pscustomobject]@{login='owner';databaseId=42}
        $signer=if($Mode -eq 'owner'){$actor}else{[pscustomobject]@{login='web-flow';databaseId=19864447}}
        $pr=[pscustomobject]@{baseRepository=[pscustomobject]@{databaseId=if($Mode -eq 'wrong-repo'){99}else{17}};author=$actor;mergedBy=if($Mode -eq 'foreign-merger'){[pscustomobject]@{login='foreign';databaseId=99}}else{$actor};mergeCommit=[pscustomobject]@{oid=if($Mode -eq 'wrong-sha'){'e'*40}else{$Sha}}}
        [pscustomobject]@{databaseId=17;nameWithOwner=$Repository;object=[pscustomobject]@{oid=$Sha;author=[pscustomobject]@{user=$actor};signature=[pscustomobject]@{isValid=$Mode -ne 'invalid';state='VALID';wasSignedByGitHub=$Mode -ne 'owner';signer=$signer};associatedPullRequests=[pscustomobject]@{nodes=@($pr)}}}
    }.GetNewClosure()
}
function Verify($Comparison,[bool]$Moved=$false,[bool]$Changed=$false,[bool]$OwnerChanged=$false,[string]$Mode='owner') {
    Get-VerifiedSubmoduleSnapshot 'https://github.com/owner/module.git' $pin $owner (New-ReadMetadata $Comparison $Moved $Changed $OwnerChanged) (New-SignatureEvidence $Mode)
}
function Reject($Comparison,[bool]$Moved=$false,[bool]$Changed=$false,[bool]$OwnerChanged=$false) {
    $stopped=$false
    try {$null=Verify $Comparison $Moved $Changed $OwnerChanged} catch {$stopped=$true}
    if(!$stopped){throw 'Unverified commit range was accepted'}
}
$verified=Verify (New-Compare @((New-Evidence $other),(New-Evidence $pin)))
if ($verified.Default -ne 'trunk' -or $verified.Pin -ne $pin) {throw 'Exact pin not verified'}
Reject (New-Compare @((New-Evidence $other 77),(New-Evidence $pin)))
Reject (New-Compare @((New-Evidence $pin 42 $false)))
Reject (New-Compare @((New-Evidence $pin 42 $true 19864447)))
Reject (New-Compare @((New-Evidence $other)))
Reject (New-Compare @() 'ahead' $base 2)
Reject (New-Compare @((New-Evidence $pin))) $true
Reject (New-Compare @((New-Evidence $pin))) $false $true
Reject (New-Compare @((New-Evidence $pin))) $false $false $true
$web=New-Compare @((New-Evidence $pin 42 $true 19864447))
$verified=Verify $web $false $false $false 'webflow'
if($verified.Pin -cne $pin){throw 'Owner-attributed GitHub merge rejected'}
foreach($mode in @('wrong-repo','foreign-merger','wrong-sha','invalid')){
    $held=$false
    try {$null=Verify $web $false $false $false $mode}catch{$held=$true}
    if(!$held){throw "Unsafe web-flow evidence accepted: $mode"}
}
$first=@(1..100|ForEach-Object {New-Evidence ('{0:x40}' -f $_)})
$pages=@((New-Compare $first 'ahead' $base 101),(New-Compare @((New-Evidence $pin)) 'ahead' $base 101))
$verified=Verify $pages
if($verified.Pin -ne $pin){throw 'Multi-page compare failed'}
Reject @($pages[0],(New-Compare @() 'ahead' $base 101))
$verified=Verify (New-Compare @() 'behind' $pin)
if($verified.Pin -ne $pin){throw 'Already merged pin should have empty new-commit set'}
$stopped=$false
try{$null=Get-VerifiedSubmoduleSnapshot 'https://github.com/foreign/module.git' $pin $owner}catch{$stopped=$true}
if(!$stopped){throw 'Foreign repository accepted'}
'PASS: exact default-relative range, foreign ancestor, unsigned or web-flow-only commit, incomplete compare, changed tip/default/owner, already merged pin, foreign source.'
# Recursive immutable proof: nested source is parsed from the verified blob
# before a worktree is populated. No network or candidate scripts are used.
. "$PSScriptRoot/../native.ps1"
. "$PSScriptRoot/../workspace.ps1"
$treeId='d'*40;$childTree='e'*40;$manifest='f'*40
foreach($foreign in @($false,$true)){
    $nestedUrl=if($foreign){'https://github.com/foreign/leaf.git'}else{'https://github.com/owner/leaf.git'}
    $body="[submodule `"leaf`"]`n path = leaf`n url = $nestedUrl`n"
    $bytes=[Text.Encoding]::UTF8.GetBytes($body)
    $state=[pscustomobject]@{Calls=0}
    $metadata={
        param($Endpoint)
        if($Endpoint -ceq "repos/owner/module/git/trees/${treeId}?recursive=1"){
            return [pscustomobject]@{sha=$treeId;truncated=$false;tree=@([pscustomobject]@{path='.gitmodules';mode='100644';type='blob';sha=$manifest},[pscustomobject]@{path='leaf';mode='160000';type='commit';sha=$pin})}
        }
        if($Endpoint -ceq "repos/owner/module/git/blobs/$manifest"){
            return [pscustomobject]@{sha=$manifest;encoding='base64';size=$bytes.Length;content=[Convert]::ToBase64String($bytes)}
        }
        if($Endpoint -ceq "repos/owner/leaf/git/trees/${childTree}?recursive=1"){
            return [pscustomobject]@{sha=$childTree;truncated=$false;tree=@()}
        }
        throw "Unexpected fixture endpoint $Endpoint"
    }.GetNewClosure()
    $snapshot={
        param($url,$sha,$owner)
        $state.Calls++
        if($url -cne 'https://github.com/owner/leaf.git' -or $sha -cne $pin){throw 'Foreign nested pin'}
        return [pscustomobject]@{Repository='owner/leaf';Tree=$childTree;Pin=$sha}
    }.GetNewClosure()
    $held=$false
    try {Assert-RemoteSubmoduleChildren ([pscustomobject]@{Repository='owner/module';Tree=$treeId}) $owner 0 $metadata $snapshot} catch {$held=$true;if(!$foreign){throw}}
    if($held -ne $foreign -or $state.Calls -ne 1){throw 'Nested source proof failed'}
}

# Exercise the bounded API runner using a harmless local process. Its output
# deliberately contains bogus secret-like headers/body that must never be logged.
. "$PSScriptRoot/../native.ps1"
$log=Join-Path ([IO.Path]::GetTempPath()) ("issuepilot-api-trace-"+[guid]::NewGuid().ToString('N')+".log")
$engine=(Get-Process -Id $PID).Path
try {
    $script='$null=[Console]::In.ReadToEnd(); [Console]::Error.WriteLine("> GET /repos/owner/module HTTP/1.1"); [Console]::Error.WriteLine("Authorization: bearer synthetic-test-secret"); [Console]::Error.WriteLine("< HTTP/2.0 200 OK"); [Console]::Error.WriteLine("* Request took 1.25ms"); [Console]::Error.WriteLine("private-response-body"); [Console]::Out.WriteLine("{""answer"":42}")'
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
    $r=Invoke-SubmoduleApiProcess $engine @('-NoProfile','-EncodedCommand',$encoded) 'repos/owner/module' $log 10000
    if($r.exitCode -ne 0 -or ($r.output|ConvertFrom-Json).answer -ne 42){throw 'API stdout was not kept intact'}
    $trace=Get-Content -LiteralPath $log -Raw
    if($trace -notmatch 'gh api --hostname github.com repos/owner/module START' -or $trace -notmatch 'HTTP response: 200' -or $trace -notmatch 'HTTP duration: 1.25ms' -or $trace -notmatch 'completed=True' -or $trace -match 'synthetic-test-secret|private-response-body|Authorization:'){throw 'Unsafe or incomplete API trace'}
    $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Start-Sleep -Seconds 30'))
    $watch=[Diagnostics.Stopwatch]::StartNew()
    $timedOut=$false
    try{Invoke-SubmoduleApiProcess $engine @('-NoProfile','-EncodedCommand',$encoded) 'repos/owner/module' $log 500|Out-Null}catch{if($_.Exception.Message -match 'timed out'){$timedOut=$true}else{throw}}
    if(!$timedOut -or $watch.ElapsedMilliseconds -gt 5000){throw 'API runner did not time out safely'}
    if((Get-Content -LiteralPath $log -Raw) -notmatch 'completed=False'){throw 'Missing timeout trace'}
    # Even a constantly-ready stderr stream must not extend the deadline.
    $originalTrace=(Get-Command Write-SubmoduleApiTrace).ScriptBlock
    function Write-SubmoduleApiTrace([string]$Line,[string]$LogFile){Start-Sleep -Milliseconds 35}
    try {
        $encoded=[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('1..150|ForEach-Object{[Console]::Error.WriteLine("* Request took 1ms")};[Console]::Out.WriteLine("{}")'))
        $watch=[Diagnostics.Stopwatch]::StartNew()
        $timedOut=$false
        try{Invoke-SubmoduleApiProcess $engine @('-NoProfile','-EncodedCommand',$encoded) 'repos/owner/module' $log 1200|Out-Null}catch{if($_.Exception.Message -match 'timed out'){$timedOut=$true}else{throw}}
        if(!$timedOut -or $watch.ElapsedMilliseconds -gt 4000){throw 'Ready stderr stream overran the absolute deadline'}
    } finally {Set-Item Function:Write-SubmoduleApiTrace -Value $originalTrace}
    'PASS: bounded submodule API trace with no raw headers or response body'
} finally {
    if(Test-Path -LiteralPath $log){Remove-Item -LiteralPath $log -Force}
}

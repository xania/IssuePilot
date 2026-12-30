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
            "^repos/owner/module/commits/$p$" { return [pscustomobject]@{sha=$p} }
            '^repos/owner/module/compare/.*[?&]page=([0-9]+)$' {
                if($Comparison -is [array]) {return $Comparison[[int]$Matches[1]-1]}
                return $Comparison
            }
            default {throw "Unexpected fixture endpoint $Endpoint"}
        }
    }.GetNewClosure()
}
function Verify($Comparison,[bool]$Moved=$false,[bool]$Changed=$false,[bool]$OwnerChanged=$false) {
    Get-VerifiedSubmoduleSnapshot 'https://github.com/owner/module.git' $pin $owner (New-ReadMetadata $Comparison $Moved $Changed $OwnerChanged)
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
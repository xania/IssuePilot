$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../provenance.ps1"
$owner=[pscustomobject]@{login='owner';id=42}
$base='a'*40
$pin='b'*40
$other='c'*40
function New-Evidence([string]$Sha,[int]$Author=42,[bool]$Verified=$true) {
    [pscustomobject]@{sha=$Sha;author=[pscustomobject]@{id=$Author;login=if($Author -eq 42){'owner'}else{'foreign'}};committer=[pscustomobject]@{id=19864447;login='web-flow'};commit=[pscustomobject]@{verification=[pscustomobject]@{verified=$Verified;reason=if($Verified){'valid'}else{'unsigned'}}}}
}
function New-Compare($Entries,[string]$Status='ahead',[string]$MergeBase=$base,[int]$Count=-1) {
    if ($Count -lt 0) {$Count=@($Entries).Count}
    [pscustomobject]@{status=$Status;total_commits=$Count;ahead_by=$Count;base_commit=[pscustomobject]@{sha=$base};merge_base_commit=[pscustomobject]@{sha=$MergeBase};commits=@($Entries)}
}
function Get-SubmoduleGitHubData([string]$Endpoint) {
    switch -Regex ($Endpoint) {
        '^repos/owner/module$' { return [pscustomobject]@{full_name='owner/module';owner=[pscustomobject]@{id=42;login='owner'};default_branch='trunk'} }
        '^repos/owner/module/commits/trunk$' { $script:reads++; return [pscustomobject]@{sha=if($script:move -and $script:reads -gt 1){$other}else{$base}} }
        "^repos/owner/module/commits/$pin$" { return [pscustomobject]@{sha=$pin} }
        '^repos/owner/module/compare/' { return $script:comparison }
        default {throw "Unexpected fixture endpoint $Endpoint"}
    }
}
function Verify($Comparison,[bool]$Moved=$false) {
    $script:comparison=$Comparison; $script:move=$Moved; $script:reads=0
    Get-VerifiedSubmoduleSnapshot 'https://github.com/owner/module.git' $pin $owner
}
function Reject($Comparison,[bool]$Moved=$false) {
    $stopped=$false
    try {$null=Verify $Comparison $Moved} catch {$stopped=$true}
    if(!$stopped){throw 'Unverified commit range was accepted'}
}
$verified=Verify (New-Compare @((New-Evidence $other),(New-Evidence $pin)))
if ($verified.Default -ne 'trunk' -or $verified.Pin -ne $pin) {throw 'Exact pin not verified'}
Reject (New-Compare @((New-Evidence $other 77),(New-Evidence $pin)))
Reject (New-Compare @((New-Evidence $pin 42 $false)))
Reject (New-Compare @((New-Evidence $other)))
Reject (New-Compare @() 'ahead' $base 2)
Reject (New-Compare @((New-Evidence $pin))) $true
$verified=Verify (New-Compare @() 'behind' $pin)
if($verified.Pin -ne $pin){throw 'Already merged pin should have empty new-commit set'}
$stopped=$false
try{$null=Get-VerifiedSubmoduleSnapshot 'https://github.com/foreign/module.git' $pin $owner}catch{$stopped=$true}
if(!$stopped){throw 'Foreign repository accepted'}
'PASS: exact default-relative range, foreign ancestor, unsigned commit, incomplete compare, ref change, already merged pin, foreign source.'
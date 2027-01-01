# Final merge-only reachability against immutable authenticated metadata.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../native.ps1"
. "$PSScriptRoot/../workspace.ps1"
function Invoke-Checked([string]$File,[string[]]$Arguments){
    $result=Invoke-NativeCaptured $File $Arguments
    if($result.exitCode){throw 'Fixture native command failed.'}
    return $result.output.Trim()
}
function Assert-MergeBlocked([scriptblock]$Action,[bool]$Pending,[string]$ExpectedPin){
    $stopped=$false
    try {$null=& $Action} catch {
        $stopped=$true
        if((Test-SubmoduleMergePending $_) -ne $Pending){throw}
        if($ExpectedPin -and $_.Exception.Message -notmatch [regex]::Escape($ExpectedPin)){throw 'Missing exact blocked pin diagnostic.'}
    }
    if(!$stopped){throw 'Unverified submodule ancestry allowed parent merge.'}
}
$root=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-submodule-merge-fixture-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $root
$script:LogFile=Join-Path $root 'native.log'
try {
    $checkout=Join-Path $root 'parent'
    $null=Invoke-Checked git @('init','-q','-b','main',$checkout)
    $null=Invoke-Checked git @('-C',$checkout,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','--no-gpg-sign','--allow-empty','-qm','no gitlinks')
    $ordinary=Invoke-Checked git @('-C',$checkout,'rev-parse','HEAD')
    $owner=[pscustomobject]@{login='owner';id=42}
    $cfg=[pscustomobject]@{submoduleOwner=$owner}
    $none=@(Get-MergeSubmoduleReachability $checkout $ordinary $null {throw 'Ordinary repository made a submodule API request'})
    if($none.Count){throw 'Ordinary repository acquired submodule evidence.'}
    Assert-MergeSubmoduleDefaultsCurrent $none $null {throw 'No gitlinks still queried remote default history'}
    $moduleOne=[pscustomobject]@{name='one';id=101;branch='trunk';Pin=('a'*40);Base=('b'*40);Tree=('c'*40)}
    $moduleTwo=[pscustomobject]@{name='two';id=102;branch='release';Pin=('d'*40);Base=('d'*40);Tree=('e'*40)}
    $leaf=[pscustomobject]@{name='leaf';id=103;branch='main';Pin=('f'*40);Base=('1'*40);Tree=('2'*40)}
    $modules=@($moduleOne,$moduleTwo,$leaf)
    $manifest='3'*40
    $decl = @'
[submodule "one"]
    path = modules/one
    url = https://github.com/owner/one.git
[submodule "two"]
    path = modules/two
    url = https://github.com/owner/two.git
'@
    [IO.File]::WriteAllText((Join-Path $checkout '.gitmodules'),$decl,[Text.UTF8Encoding]::new($false))
    $null=Invoke-Checked git @('-C',$checkout,'add','.gitmodules')
    foreach($module in @($moduleOne,$moduleTwo)){
        $null=Invoke-Checked git @('-C',$checkout,'update-index','--add','--cacheinfo',"160000,$($module.Pin),modules/$($module.name)")
    }
    $null=Invoke-Checked git @('-C',$checkout,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','--no-gpg-sign','-qm','two exact gitlinks')
    $head=Invoke-Checked git @('-C',$checkout,'rev-parse','HEAD')
    $nested=[Text.Encoding]::UTF8.GetBytes("[submodule ""nested""]"+[char]10+" path = nested"+[char]10+" url = https://github.com/owner/leaf.git"+[char]10)
    function New-RemoteFixture([string]$Unavailable='',[string]$Unmerged='',[string]$Moved='',[string]$BadCompare='',[string]$MissingNestedTree=''){
        $state=[pscustomobject]@{Calls=[Collections.Generic.List[string]]::new()}
        $reader={
            param([string]$endpoint)
            $state.Calls.Add($endpoint)
            if($endpoint -cnotmatch '^repos/owner/(one|two|leaf)(?:/(.*))?$'){throw 'Unexpected fixture endpoint'}
            $module=@($modules|Where-Object name -ceq $Matches[1])[0]
            $tail=if($Matches.ContainsKey(2)){$Matches[2]}else{''}
            $effectiveBase=if($Unmerged -ceq $module.name -and $module.Pin -ceq $module.Base){'5'*40}else{$module.Base}
            if(!$tail){
                return [pscustomobject]@{full_name="owner/$($module.name)";id=$module.id;owner=$owner;default_branch=$module.branch}
            }
            if($tail -ceq "git/ref/heads/$($module.branch)"){
                return [pscustomobject]@{ref="refs/heads/$($module.branch)";object=[pscustomobject]@{type='commit';sha=if($Moved -ceq $module.name){'4'*40}else{$effectiveBase}}}
            }
            if($tail -ceq "commits/$($module.Pin)"){
                if($Unavailable -ceq $module.name){throw 'Fixture missing pin'}
                return [pscustomobject]@{sha=$module.Pin;commit=[pscustomobject]@{tree=[pscustomobject]@{sha=$module.Tree}}}
            }
            if($tail -ceq "compare/$effectiveBase...$($module.Pin)?per_page=100&page=1"){
                $side=$Unmerged -ceq $module.name
                $commit=[pscustomobject]@{sha=$module.Pin;author=$owner;committer=$owner;commit=[pscustomobject]@{verification=[pscustomobject]@{verified=$true;reason='valid'}}}
                $status=if($side -or $BadCompare -ceq $module.name){'ahead'}elseif($module.Pin -ceq $module.Base){'identical'}else{'behind'}
                return [pscustomobject]@{base_commit=[pscustomobject]@{sha=$effectiveBase};merge_base_commit=[pscustomobject]@{sha=if($side){$effectiveBase}else{$module.Pin}};status=$status;total_commits=if($side){1}else{0};ahead_by=if($side){1}else{0};commits=@(if($side){$commit})}
            }
            if($tail -ceq "git/trees/$($module.Tree)?recursive=1"){
                if($MissingNestedTree -ceq $module.name){throw 'Nested tree unavailable'}
                $entries=@(if($module.name -ceq 'one'){
                    [pscustomobject]@{path='.gitmodules';mode='100644';type='blob';sha=$manifest}
                    [pscustomobject]@{path='nested';mode='160000';type='commit';sha=$leaf.Pin}
                })
                return [pscustomobject]@{sha=$module.Tree;truncated=$false;tree=$entries}
            }
            if($module.name -ceq 'one' -and $tail -ceq "git/blobs/$manifest"){
                return [pscustomobject]@{sha=$manifest;encoding='base64';size=$nested.Length;content=[Convert]::ToBase64String($nested)}
            }
            throw 'Unexpected fixture metadata lookup.'
        }.GetNewClosure()
        return [pscustomobject]@{Read=$reader;State=$state}
    }
    $stable=New-RemoteFixture
    $snapshots=@(Get-MergeSubmoduleReachability $checkout $head $cfg $stable.Read)
    if($snapshots.Count -ne 3 -or @($snapshots|Where-Object {$_.Pin -cne $_.Base}).Count -ne 2 -or
        @($snapshots.Repository|Sort-Object) -join ',' -cne 'owner/leaf,owner/one,owner/two'){
        throw 'Missing exact multiple/nested/older-ancestor proof.'
    }
    Assert-MergeSubmoduleDefaultsCurrent $snapshots $cfg $stable.Read
    # Each direct and nested feature branch pin waits, without paid review;
    # once its actual default history contains it, the same parent resumes.
    foreach($name in 'one','two','leaf'){
        $side=New-RemoteFixture -Unmerged $name
        $pin=@($modules|Where-Object name -ceq $name)[0].Pin
        Assert-MergeBlocked {Get-MergeSubmoduleReachability $checkout $head $cfg $side.Read} $true $pin
        $resume=New-RemoteFixture
        $sameHead=@(Get-MergeSubmoduleReachability $checkout $head $cfg $resume.Read)
        if($sameHead.Count -ne 3){throw 'Merged dependency did not resume the same parent candidate.'}
    }
    $missing=New-RemoteFixture -Unavailable 'two'
    Assert-MergeBlocked {Get-MergeSubmoduleReachability $checkout $head $cfg $missing.Read} $false $moduleTwo.Pin
    $malformed=New-RemoteFixture -BadCompare 'one'
    Assert-MergeBlocked {Get-MergeSubmoduleReachability $checkout $head $cfg $malformed.Read} $false $moduleOne.Pin
    $missingTree=New-RemoteFixture -MissingNestedTree 'leaf'
    Assert-MergeBlocked {Get-MergeSubmoduleReachability $checkout $head $cfg $missingTree.Read} $false $leaf.Pin
    $moved=New-RemoteFixture -Moved 'leaf'
    Assert-MergeBlocked {Assert-MergeSubmoduleDefaultsCurrent $snapshots $cfg $moved.Read} $true $leaf.Pin

    # Existing pre-review owner-provenance rule still admits a signed feature
    # branch pin. Only the new final-merge switch withholds the parent merge.
    $side=New-RemoteFixture -Unmerged 'one'
    $signature={param($repository,$sha)
        $actor=[pscustomobject]@{login='owner';databaseId=42}
        [pscustomobject]@{databaseId=101;nameWithOwner=$repository;object=[pscustomobject]@{oid=$sha;author=[pscustomobject]@{user=$actor};signature=[pscustomobject]@{isValid=$true;state='VALID';signer=$actor}}}
    }
    $review=Get-VerifiedSubmoduleSnapshot 'https://github.com/owner/one.git' $moduleOne.Pin $owner $side.Read $signature
    if($review.Pin -cne $moduleOne.Pin){throw 'Signed unmerged pin prematurely prevented independent review.'}
    Assert-MergeBlocked {Get-VerifiedSubmoduleSnapshot 'https://github.com/owner/one.git' $moduleOne.Pin $owner $side.Read $signature -RequireDefaultBranchReachable} $true $moduleOne.Pin
    'PASS: final-only merge ancestry, no-gitlink/no-network, multiple pins, nested pins, older default ancestor, missing pin/tree, malformed compare, moved default, unmerged wait and resume, review remains allowed.'
} finally {
    $resolved=(Resolve-Path -LiteralPath $root -ErrorAction Stop).ProviderPath
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar)
    if([IO.Path]::GetDirectoryName($resolved) -cne $temp -or [IO.Path]::GetFileName($resolved) -cnotmatch '^issuepilot-submodule-merge-fixture-[a-f0-9]{32}$'){throw 'Unsafe fixture cleanup path.'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}

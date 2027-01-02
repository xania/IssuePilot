#requires -Version 7.0
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. "$PSScriptRoot/../workspace.ps1"
. "$PSScriptRoot/../canonical-provider-source.ps1"
$root=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-default-provider-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $root
$cache=Join-Path $root 'trusted';$null=New-Item -ItemType Directory -Path $cache
$repositories=@{};$blobBytes=@{};$script:apiFailure=$false;$script:corrupt=$false
function Invoke-FixtureGit([string]$Tree,[string[]]$Arguments){
    $result=@(& git --no-replace-objects -c core.hooksPath=/dev/null -c core.fsmonitor=false -c commit.gpgsign=false -C $Tree @Arguments)
    if($LASTEXITCODE){throw ('Fixture Git failed: '+($Arguments -join ' '))}
    $result -join [Environment]::NewLine
}
function Invoke-GuardedCheckoutGit([string]$Tree,[string[]]$Arguments){Invoke-FixtureGit $Tree $Arguments}
function Write-FixtureFile([string]$Tree,[string]$Path,[string]$Text){
    $full=Join-Path $Tree $Path
    $null=[IO.Directory]::CreateDirectory((Split-Path -Parent $full))
    $bytes=[Text.Encoding]::UTF8.GetBytes($Text)
    [IO.File]::WriteAllBytes($full,$bytes)
    $sha=Invoke-FixtureGit $Tree @('hash-object','--',$Path)
    $blobBytes[$sha]=$bytes
}
function New-Fixture([string]$Repository,[string]$Branch,[string]$Text){
    $tree=Join-Path $root ($Repository.Replace('/','-'))
    $null=New-Item -ItemType Directory -Path $tree
    $null=Invoke-FixtureGit $tree @('init','-q','-b',$Branch)
    $null=Invoke-FixtureGit $tree @('config','core.autocrlf','false')
    $null=Invoke-FixtureGit $tree @('config','user.name','Fixture')
    $null=Invoke-FixtureGit $tree @('config','user.email','fixture@example.invalid')
    Write-FixtureFile $tree 'verify.ps1' $Text
    Write-FixtureFile $tree 'helpers/verify-helper.ps1' "# Helper for $Repository"
    $null=Invoke-FixtureGit $tree @('add','.')
    $null=Invoke-FixtureGit $tree @('commit','-qm','trusted default')
    $null=Invoke-FixtureGit $tree @('switch','-qc','candidate')
    $repositories[$Repository]=@{tree=$tree;branch=$Branch}
    $tree
}
# Mock only canonical remote API transport. Actual local Git object IDs, tree
# modes and blob byte arrays drive the fixture; no verifier is executed.
function Invoke-ObservedSubmoduleApi([string]$Endpoint,[string[]]$Arguments){
    if($script:apiFailure){return @{exitCode=1;output=''}}
    if($Endpoint -cnotmatch '^repos/([^/]+/[^/]+)(?:/(.*))?$' -or !$repositories.ContainsKey($Matches[1])){throw 'Foreign repository API'}
    $repo=$Matches[1];$suffix=if($Matches.ContainsKey(2)){$Matches[2]}else{''}
    $fixture=$repositories[$repo];$tree=$fixture.tree
    $value=switch -Regex ($suffix){
        '^$' {@{full_name=$repo;default_branch=$fixture.branch};break}
        '^git/ref/heads/(.+)$' {
            if($Matches[1] -cne $fixture.branch){throw 'Wrong default branch'}
            @{ref="refs/heads/$($fixture.branch)";object=@{type='commit';sha=(Invoke-FixtureGit $tree @('rev-parse',$fixture.branch))}};break
        }
        '^git/commits/([a-f0-9]{40})$' {
            $sha=$Matches[1]
            @{sha=$sha;tree=@{sha=(Invoke-FixtureGit $tree @('rev-parse',($sha+'^{tree}')))}};break
        }
        '^git/trees/([a-f0-9]{40})$' {
            $sha=$Matches[1]
            if($Arguments[1] -cnotmatch 'select\(\.path=="([^"]+)"\)'){throw 'Missing exact path projection'}
            $segment=$Matches[1]
            $line=Invoke-FixtureGit $tree @('ls-tree',$sha,'--',$segment)
            $entries=@(if($line){
                if($line -cnotmatch '^(\d+) (blob|tree|commit) ([a-f0-9]{40})\t(.+)$'){throw 'Fixture tree malformed'}
                $mode=$Matches[1];$type=$Matches[2];$object=$Matches[3];$path=$Matches[4]
                @{mode=$mode;type=$type;sha=$object;path=$path;size=if($type -ceq 'blob'){[int](Invoke-FixtureGit $tree @('cat-file','-s',$object))}}
            })
            @{sha=$sha;truncated=$false;entries=$entries};break
        }
        '^git/blobs/([a-f0-9]{40})$' {
            $sha=$Matches[1];$bytes=$blobBytes[$sha]
            $encoded=if($script:corrupt){[Convert]::ToBase64String([byte[]]::new($bytes.Length))}else{[Convert]::ToBase64String($bytes)}
            @{sha=$sha;size=$bytes.Length;encoding='base64';content=$encoded};break
        }
        default {throw 'Unexpected fixture endpoint'}
    }
    @{exitCode=0;output=(ConvertTo-Json -InputObject $value -Depth 8 -Compress)}
}
function Assert-Rejected([scriptblock]$Action){$caught=$false;try{& $Action|Out-Null}catch{$caught=$true};if(!$caught){throw 'Expected fail-closed rejection'}}
try{
    $canonicalText="# Canonical version one`n# second line`n"
    $a=New-Fixture 'fixture/one' 'main' $canonicalText
    $b=New-Fixture 'fixture/two' 'trunk' '# Canonical version two'
    $head=Invoke-FixtureGit $a @('rev-parse','HEAD')
    $otherHead=Invoke-FixtureGit $b @('rev-parse','HEAD')
    $first=New-CanonicalProviderBundle 'fixture/one' 'verify.ps1' @('helpers/verify-helper.ps1') $a $head $cache @()
    $second=New-CanonicalProviderBundle 'fixture/two' 'verify.ps1' @() $b $otherHead $cache @()
    if($first.defaultBranch -cne 'main' -or $second.defaultBranch -cne 'trunk' -or $first.files.Count -ne 2 -or
        $first.sha256 -ceq $second.sha256){throw 'Repository/default source scope failed'}
    if([IO.File]::ReadAllText($first.script) -cne $canonicalText -or (Assert-CanonicalProviderBundle $first @($a)) -cne $first.script){throw 'Exact copied entrypoint mismatch'}
    [IO.File]::WriteAllBytes((Join-Path $a 'verify.ps1'),[Text.Encoding]::UTF8.GetBytes($canonicalText.Replace("`n","`r`n")))
    $crlf=New-CanonicalProviderBundle 'fixture/one' 'verify.ps1' @() $a $head $cache @()
    if([IO.File]::ReadAllText($crlf.script) -cne $canonicalText -or $crlf.sha256 -cne $first.sha256){throw 'CRLF working copy substituted for canonical raw bytes'}
    Write-FixtureFile $a 'verify.ps1' '# Modified candidate only'
    $dirty=New-CanonicalProviderBundle 'fixture/one' 'verify.ps1' @() $a $head $cache @()
    if([IO.File]::ReadAllText($dirty.script) -cne $canonicalText){throw 'Dirty candidate became trusted'}
    $null=Invoke-FixtureGit $a @('add','verify.ps1');$null=Invoke-FixtureGit $a @('commit','-qm','candidate update')
    $newHead=Invoke-FixtureGit $a @('rev-parse','HEAD')
    $changed=New-CanonicalProviderBundle 'fixture/one' 'verify.ps1' @() $a $newHead $cache @()
    if($changed.sha256 -cne $first.sha256){throw 'Changed PR provider became trusted'}
    $null=Invoke-FixtureGit $a @('branch','-f','main',$newHead)
    Assert-Rejected {Assert-CanonicalProviderBundle $first @($a)}
    $updated=New-CanonicalProviderBundle 'fixture/one' 'verify.ps1' @() $a $newHead $cache @()
    if($updated.defaultHead -cne $newHead -or $updated.sha256 -ceq $first.sha256 -or
        [IO.File]::ReadAllText($updated.script) -cne '# Modified candidate only'){throw 'Updated default not automatically adopted'}
    Assert-Rejected {New-CanonicalProviderBundle 'fixture/one' '../verify.ps1' @() $a $newHead $cache @()}
    Assert-Rejected {New-CanonicalProviderBundle 'fixture/one' 'verify.ps1' @('VERIFY.ps1') $a $newHead $cache @()}
    Assert-Rejected {New-CanonicalProviderBundle 'fixture/one' 'verify.ps1' @() $a $newHead $a @()}
    Assert-Rejected {New-CanonicalProviderBundle 'fixture/one' 'missing.ps1' @() $a $newHead $cache @()}
    # A default-branch symbolic-link Git mode is never executable source.
    $linkBlob=Invoke-FixtureGit $a @('hash-object','--','verify.ps1')
    $null=Invoke-FixtureGit $a @('update-index','--cacheinfo',"120000,$linkBlob,verify.ps1")
    $null=Invoke-FixtureGit $a @('commit','-qm','unsafe symlink mode')
    $linkHead=Invoke-FixtureGit $a @('rev-parse','HEAD')
    $null=Invoke-FixtureGit $a @('branch','-f','main',$linkHead)
    Assert-Rejected {New-CanonicalProviderBundle 'fixture/one' 'verify.ps1' @() $a $linkHead $cache @()}
    $null=Invoke-FixtureGit $a @('branch','-f','main',$newHead)
    $null=Invoke-FixtureGit $a @('reset','--soft',$newHead)
    $script:corrupt=$true
    Assert-Rejected {New-CanonicalProviderBundle 'fixture/one' 'verify.ps1' @() $a $newHead $cache @()}
    $script:corrupt=$false;$script:apiFailure=$true
    Assert-Rejected {New-CanonicalProviderBundle 'fixture/one' 'verify.ps1' @() $a $newHead $cache @()}
    Assert-Rejected {Assert-CanonicalProviderBundle $updated @($a)}
    $script:apiFailure=$false
    $extra=Join-Path $updated.directory 'undeclared.ps1'
    [IO.File]::WriteAllText($extra,'not enrolled')
    Assert-Rejected {Assert-CanonicalProviderBundle $updated @($a)}
    Remove-Item -LiteralPath $extra
    [IO.File]::SetAttributes($updated.script,[IO.FileAttributes]::Normal)
    [IO.File]::WriteAllText($updated.script,'tampered')
    Assert-Rejected {Assert-CanonicalProviderBundle $updated @($a)}
    Write-Host 'Canonical provider source: two repos, exact default, changed candidate, updated default, unsafe path, stale/offline/corrupt and tampered bundle tests passed.'
}finally{Remove-Item -LiteralPath $root -Recurse -Force}

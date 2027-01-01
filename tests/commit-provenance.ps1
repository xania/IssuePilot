$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../native.ps1"
. "$PSScriptRoot/../workspace.ps1"
function Invoke-Checked([string]$File,[string[]]$Arguments){
    $result=Invoke-NativeCaptured $File $Arguments
    if($result.exitCode){throw 'Fixture native command failed.'}
    return $result.output.Trim()
}
function Assert-Rejected([scriptblock]$Action,[string]$What){
    $failed=$false
    try{$null=& $Action}catch{$failed=$true}
    if(!$failed){throw "Accepted unexpected $What"}
}
$root=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-provenance-fixture-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $root
$script:LogFile=Join-Path $root 'native.log'
try {
    $keygen=if($IsWindows){Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::System)) 'OpenSSH/ssh-keygen.exe'}else{'/usr/bin/ssh-keygen'}
    $fixtureKey=Join-Path $root 'fixture-key'
    $foreignKey=Join-Path $root 'foreign-key'
    foreach($key in @($fixtureKey,$foreignKey)){
        $null=Invoke-Checked $keygen @('-q','-t','ed25519','-N','','-f',$key)
    }
    $policy=[pscustomobject]@{identity='fixture-dispatcher';publicKey=((Get-Content "$fixtureKey.pub" -Raw).Trim() -split ' ' | Select-Object -First 2) -join ' ';proofRoot=$root}
    $foreignPolicy=[pscustomobject]@{identity=$policy.identity;publicKey=((Get-Content "$foreignKey.pub" -Raw).Trim() -split ' ' | Select-Object -First 2) -join ' ';proofRoot=$root}
    $owner=[pscustomobject]@{login='owner';id=42}
    $base='a'*40; $side='b'*40; $head='c'*40; $tree='d'*40
    $proof=[pscustomobject]@{version=1;repository='owner/ordinary';repositoryId=17;ownerId=42;dispatcher=$policy.identity;commit=$head;tree=$tree;parents=@($base,$side);operation='base-integration';signature=''}
    $payload=Join-Path $root 'fixture-payload'
    [IO.File]::WriteAllBytes($payload,(Get-DispatcherCommitReceiptPayload $proof))
    $null=Invoke-Checked $keygen @('-Y','sign','-f',$fixtureKey,'-n','issuepilot-commit-provenance-v1',$payload)
    $proof.signature=[Convert]::ToBase64String([IO.File]::ReadAllBytes("$payload.sig"))
    $receiptFile=Join-Path $root "17-$head.json"
    [IO.File]::WriteAllText($receiptFile,($proof|ConvertTo-Json -Compress -Depth 5))
    $stored=Get-DispatcherCommitReceipt $policy $head 17
    if(!(Test-DispatcherReceiptSignature $stored $policy)){throw 'Valid detached Ed25519 fixture receipt rejected.'}
    if(Test-DispatcherReceiptSignature $proof $foreignPolicy){throw 'Unenrolled key accepted.'}
    foreach($field in @('tree','commit','repository','repositoryId','ownerId','dispatcher','operation','parents','signature')){
        $changed=$proof|ConvertTo-Json -Depth 5|ConvertFrom-Json
        $changed.$field=switch($field){
            'tree'{'e'*40}
            'commit'{'e'*40}
            'repository'{'owner/elsewhere'}
            'repositoryId'{18}
            'ownerId'{43}
            'dispatcher'{'different-dispatcher'}
            'operation'{'implementation'}
            'parents'{,@($side,$base)}
            'signature'{'AAAA'}
        }
        if(Test-DispatcherReceiptSignature $changed $policy){throw "Forged $field accepted."}
    }
    $unsigned=[pscustomobject]@{sha=$head;author=$owner;committer=$owner;commit=[pscustomobject]@{tree=[pscustomobject]@{sha=$tree};verification=[pscustomobject]@{verified=$false;reason='unsigned'}};parents=@([pscustomobject]@{sha=$base},[pscustomobject]@{sha=$side})}
    Assert-DispatcherCommitReceipt $stored $unsigned $owner 'owner/ordinary' 17 $policy
    Assert-Rejected {Assert-DispatcherCommitReceipt $stored $unsigned $owner 'owner/wrong' 17 $policy} 'cross-repository replay'
    Assert-Rejected {Assert-DispatcherCommitReceipt $stored $unsigned $owner 'owner/ordinary' 18 $policy} 'cross-repository-id replay'
    $wrongParent=$unsigned|ConvertTo-Json -Depth 8|ConvertFrom-Json
    $wrongParent.parents=@($wrongParent.parents[1],$wrongParent.parents[0])
    Assert-Rejected {Assert-DispatcherCommitReceipt $stored $wrongParent $owner 'owner/ordinary' 17 $policy} 'changed ordered parents'
    Assert-Rejected {Assert-CommitProvenance $unsigned $owner 'owner/ordinary' 17 {throw 'Unsigned author spoof'} $null $null} 'unsigned owner attribution'
    $null=Assert-CommitProvenance $unsigned $owner 'owner/ordinary' 17 {throw 'Unsigned'} $policy $null
    $foreign=[pscustomobject]@{sha=$side;author=[pscustomobject]@{login='foreign';id=99};committer=$owner;commit=[pscustomobject]@{verification=[pscustomobject]@{verified=$false;reason='unsigned'}}}
    $signed=[pscustomobject]@{sha=$side;author=$owner;committer=$owner;commit=[pscustomobject]@{verification=[pscustomobject]@{verified=$true;reason='valid'}}}
    $signatureEvidence={param($repository,$sha)
        $actor=[pscustomobject]@{login='owner';databaseId=42}
        [pscustomobject]@{databaseId=17;nameWithOwner=$repository;object=[pscustomobject]@{oid=$sha;author=[pscustomobject]@{user=$actor};signature=[pscustomobject]@{isValid=$true;state='VALID';signer=$actor}}}
    }
    function New-RemoteFixture($Entries,[string]$Mode='stable'){
        $repo=[pscustomobject]@{full_name='owner/ordinary';id=17;owner=$owner;default_branch='main'}
        $fork=[pscustomobject]@{full_name='other/fork';id=99}
        $state=[pscustomobject]@{PullReads=0;RefReads=0}
        return {
            param($endpoint)
            switch -Regex ($endpoint){
                '^repos/owner/ordinary$'{return $repo}
                '^repos/owner/ordinary/pulls/7$'{
                    $state.PullReads++
                    return [pscustomobject]@{number=7;state='open';base=[pscustomobject]@{repo=$repo;ref='release';sha=$base};head=[pscustomobject]@{repo=if($Mode -ceq 'fork'){$fork}else{$repo};ref='topic';sha=if($Mode -ceq 'moved-head' -and $state.PullReads -gt 1){$side}else{$head}}}
                }
                '^repos/owner/ordinary/git/ref/heads/release$'{
                    $state.RefReads++
                    return [pscustomobject]@{ref='refs/heads/release';object=[pscustomobject]@{type='commit';sha=if($Mode -ceq 'moved-base' -and $state.RefReads -gt 1){$side}else{$base}}}
                }
                '^repos/(owner/ordinary|other/fork)/git/ref/heads/topic$'{return [pscustomobject]@{ref='refs/heads/topic';object=[pscustomobject]@{type='commit';sha=$head}}}
                "^repos/owner/ordinary/commits/$head$"{return $unsigned}
                '^repos/owner/ordinary/compare/'{
                    return [pscustomobject]@{status='ahead';base_commit=[pscustomobject]@{sha=$base};merge_base_commit=[pscustomobject]@{sha=$base};total_commits=if($Mode -ceq 'omitted'){$Entries.Count+1}else{$Entries.Count};ahead_by=if($Mode -ceq 'omitted'){$Entries.Count+1}else{$Entries.Count};commits=@($Entries)}
                }
                default{throw 'Fixture metadata unavailable.'}
            }
        }.GetNewClosure()
    }
    $snapshot=Get-VerifiedPullRequestSnapshot 'owner/ordinary' 7 $head $base $owner (New-RemoteFixture @($signed,$unsigned)) $signatureEvidence $policy
    if($snapshot.Commits.Count -ne 2 -or $snapshot.Head -cne $head -or $snapshot.Base -cne $base){throw 'Ordinary PR range was not verified.'}
    foreach($mode in @('moved-head','moved-base','omitted','fork')){
        Assert-Rejected {Get-VerifiedPullRequestSnapshot 'owner/ordinary' 7 $head $base $owner (New-RemoteFixture @($signed,$unsigned) $mode) $signatureEvidence $policy} $mode
    }
    Assert-Rejected {Get-VerifiedPullRequestSnapshot 'owner/ordinary' 7 $head $base $owner (New-RemoteFixture @($foreign,$unsigned)) $signatureEvidence $policy} 'foreign hidden merge ancestor'
    $forkSnapshot=Get-VerifiedPullRequestSnapshot 'owner/ordinary' 7 $head $base $owner (New-RemoteFixture @($signed,$unsigned) 'fork') $signatureEvidence $policy -AllowForkReview
    if($forkSnapshot.Head -cne $head){throw 'Verified explicit read-only fork fixture rejected.'}
    Assert-Rejected {Get-VerifiedPullRequestSnapshot 'owner/ordinary' 7 $head $base $owner {throw 'API unavailable'} $signatureEvidence $policy} 'missing API evidence'
    'PASS: real disposable Ed25519 signatures, pinned key, canonical exact fields, unsigned/foreign, ordinary PR, head/base races, incomplete range, explicit fork read-only, missing metadata.'
    # Real Git merge graph. No candidate hooks or scripts execute; local
    # immutable verification must find side-parent commits and exclude old base.
    $repoRoot=Join-Path $root 'repo'
    $null=Invoke-Checked git @('init','-q','-b','main',$repoRoot)
    'fixture'|Set-Content -LiteralPath (Join-Path $repoRoot 'fixture.txt')
    $null=Invoke-Checked git @('-C',$repoRoot,'add','fixture.txt')
    $null=Invoke-Checked git @('-C',$repoRoot,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','--allow-empty','-qm','trusted old history')
    $realBase=Invoke-Checked git @('-C',$repoRoot,'rev-parse','HEAD')
    $null=Invoke-Checked git @('-C',$repoRoot,'checkout','-qb','side')
    $null=Invoke-Checked git @('-C',$repoRoot,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','--allow-empty','-qm','side')
    $realSide=Invoke-Checked git @('-C',$repoRoot,'rev-parse','HEAD')
    $null=Invoke-Checked git @('-C',$repoRoot,'checkout','-q','main')
    $null=Invoke-Checked git @('-C',$repoRoot,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','--allow-empty','-qm','topic')
    $realTopic=Invoke-Checked git @('-C',$repoRoot,'rev-parse','HEAD')
    $null=Invoke-Checked git @('-C',$repoRoot,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','merge','--no-ff','--no-edit','side')
    $realHead=Invoke-Checked git @('-C',$repoRoot,'rev-parse','HEAD')
    $realTree=Invoke-Checked git @('-C',$repoRoot,'rev-parse','HEAD^{tree}')
    Assert-VerifiedLocalCommitRange $repoRoot ([pscustomobject]@{Base=$realBase;Head=$realHead;Tree=$realTree;Commits=@($realHead,$realTopic,$realSide)})
    Assert-Rejected {Assert-VerifiedLocalCommitRange $repoRoot ([pscustomobject]@{Base=$realBase;Head=$realHead;Tree=$realTree;Commits=@($realHead,$realTopic)})} 'omitted secondary parent'
    Assert-Rejected {Assert-VerifiedLocalCommitRange $repoRoot ([pscustomobject]@{Base=$realBase;Head=$realHead;Tree=$realTree;Commits=@($realHead,$realTopic,$realBase)})} 'old history substituted'
    Assert-VerifiedLocalCommitRange $repoRoot ([pscustomobject]@{Base=$realHead;Head=$realBase;Tree=(Invoke-Checked git @('-C',$repoRoot,'rev-parse',"$($realBase)^{tree}"));Commits=@()})
    $localProof=[pscustomobject]@{Commit=$realHead;Tree=$realTree;Parents=@($realTopic,$realSide)}
    $localSnapshot=[pscustomobject]@{Base=$realBase;Head=$realHead;Tree=$realTree;Commits=@($realHead,$realTopic,$realSide);ReceiptCommits=@($localProof)}
    Assert-VerifiedLocalCommitRange $repoRoot $localSnapshot
    $wrongProof=$localSnapshot | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $wrongProof.ReceiptCommits[0].Parents=@($realSide,$realTopic)
    Assert-Rejected {Assert-VerifiedLocalCommitRange $repoRoot $wrongProof} 'receipt parent order differs from real object'
    'PASS: exact local Git commit graph, foreign ancestor omission and already-merged base exclusion.'
    # Exercise the actual registration/population entry point, including
    # a remote head change between initial authorization and pre-population,
    # and between population and handover.
    function New-GuardedMetadataFixture([int]$MoveOnPullRead=0){
        $apiRepo=[pscustomobject]@{full_name='owner/ordinary';id=17;owner=$owner}
        $state=[pscustomobject]@{PullReads=0}
        $entries=@(foreach($commit in @($realSide,$realTopic,$realHead)){
            [pscustomobject]@{sha=$commit;author=$owner;committer=$owner;commit=[pscustomobject]@{verification=[pscustomobject]@{verified=$true;reason='valid'}}}
        })
        return {
            param($endpoint)
            switch -Regex ($endpoint){
                '^repos/owner/ordinary$'{return $apiRepo}
                '^repos/owner/ordinary/pulls/7$'{
                    $state.PullReads++
                    return [pscustomobject]@{number=7;state='open';base=[pscustomobject]@{repo=$apiRepo;ref='release';sha=$realBase};head=[pscustomobject]@{repo=$apiRepo;ref='topic';sha=if($MoveOnPullRead -gt 0 -and $state.PullReads -ge $MoveOnPullRead){$realTopic}else{$realHead}}}
                }
                '^repos/owner/ordinary/git/ref/heads/release$'{return [pscustomobject]@{ref='refs/heads/release';object=[pscustomobject]@{type='commit';sha=$realBase}}}
                '^repos/owner/ordinary/git/ref/heads/topic$'{return [pscustomobject]@{ref='refs/heads/topic';object=[pscustomobject]@{type='commit';sha=$realHead}}}
                "^repos/owner/ordinary/commits/$realHead$"{return [pscustomobject]@{sha=$realHead;commit=[pscustomobject]@{tree=[pscustomobject]@{sha=$realTree}}}}
                '^repos/owner/ordinary/compare/'{return [pscustomobject]@{status='ahead';base_commit=[pscustomobject]@{sha=$realBase};merge_base_commit=[pscustomobject]@{sha=$realBase};total_commits=3;ahead_by=3;commits=$entries}}
                default{throw 'Fixture metadata unavailable.'}
            }
        }.GetNewClosure()
    }
    $config=[pscustomobject]@{submoduleOwner=$owner}
    $safe=Join-Path $root 'safe-worktree'
    Open-ProvenanceGuardedPullRequestWorktree $repoRoot $safe 'owner/ordinary' 7 $realHead $realBase $owner $config (New-GuardedMetadataFixture) $signatureEvidence
    if(!(Test-Path -LiteralPath (Join-Path $safe 'fixture.txt')) -or (Invoke-Checked git @('-C',$safe,'rev-parse','HEAD')) -cne $realHead){
        throw 'Verified candidate was not materialized exactly.'
    }
    $pre=Join-Path $root 'pre-race'
    Assert-Rejected {Open-ProvenanceGuardedPullRequestWorktree $repoRoot $pre 'owner/ordinary' 7 $realHead $realBase $owner $config (New-GuardedMetadataFixture 3) $signatureEvidence} 'remote changed before population'
    if(Test-Path -LiteralPath (Join-Path $pre 'fixture.txt')){throw 'Stale candidate was populated.'}
    $post=Join-Path $root 'post-race'
    Assert-Rejected {Open-ProvenanceGuardedPullRequestWorktree $repoRoot $post 'owner/ordinary' 7 $realHead $realBase $owner $config (New-GuardedMetadataFixture 5) $signatureEvidence} 'remote changed after population'
    if(!(Test-Path -LiteralPath (Join-Path $post 'fixture.txt'))){throw 'Post-population race fixture did not reach population.'}
    'PASS: actual guarded detached checkout and pre/post-population remote races fail before handover.'
    # Trusted fixture capability is held by the test harness, never supplied
    # to a candidate model. The producer cannot request a chosen output SHA.
    $counter=[pscustomobject]@{Calls=0}
    $signer={
        param([byte[]]$bytes)
        $counter.Calls++
        $file=Join-Path $root ('created-'+[guid]::NewGuid().ToString('N'))
        [IO.File]::WriteAllBytes($file,$bytes)
        $null=Invoke-Checked $keygen @('-Y','sign','-f',$fixtureKey,'-n','issuepilot-commit-provenance-v1',$file)
        return [Convert]::ToBase64String([IO.File]::ReadAllBytes("$file.sig"))
    }.GetNewClosure()
    $parentSnapshot=[pscustomobject]@{Repository='owner/ordinary';RepositoryId=17;Base=$realBase;Head=$realHead;Tree=$realTree;Commits=@($realSide,$realTopic,$realHead)}
    $null=Invoke-Checked git @('-C',$repoRoot,'config','user.name','Fixture')
    $null=Invoke-Checked git @('-C',$repoRoot,'config','user.email','fixture@example.invalid')
    # A harmless fixture helper is enabled as a positive control: ordinary
    # Git signing tries to invoke it, but detached-receipt commit creation
    # must explicitly disable Git signing and never execute the helper.
    $helper=Join-Path $root 'fixture-sign-helper'
    $sentinel="$helper.called"
    [IO.File]::WriteAllText($helper,('#!/bin/sh'+[char]10+'printf fixture > "$0.called"'+[char]10+'exit 1'+[char]10),[Text.UTF8Encoding]::new($false))
    if(!$IsWindows){$null=Invoke-Checked chmod @('+x',$helper)}
    $null=Invoke-Checked git @('-C',$repoRoot,'config','gpg.format','openpgp')
    $null=Invoke-Checked git @('-C',$repoRoot,'config','gpg.program',$helper)
    $null=Invoke-Checked git @('-C',$repoRoot,'config','user.signingkey','fixture-signing-key')
    $null=Invoke-Checked git @('-C',$repoRoot,'config','commit.gpgsign','true')
    'trusted dispatcher fixture'|Add-Content -LiteralPath (Join-Path $repoRoot 'fixture.txt')
    $null=Invoke-Checked git @('-C',$repoRoot,'add','fixture.txt')
    $nextTree=Invoke-Checked git @('-C',$repoRoot,'write-tree')
    $positive=Invoke-NativeCaptured git @('-C',$repoRoot,'commit','--gpg-sign','-m','fixture positive control')
    if(!$positive.exitCode -or !(Test-Path -LiteralPath $sentinel -PathType Leaf) -or
        (Invoke-Checked git @('-C',$repoRoot,'rev-parse','HEAD')) -cne $realHead){throw 'Configured fixture signing helper was not exercised by positive control.'}
    Remove-Item -LiteralPath $sentinel -Force
    Assert-Rejected {Invoke-DispatcherOwnedProvenanceCommit $repoRoot $parentSnapshot ('e'*40) '' 'implementation' 'fixture' $owner $policy $signer} 'arbitrary staged tree'
    if($counter.Calls -ne 0 -or (Invoke-Checked git @('-C',$repoRoot,'rev-parse','HEAD')) -cne $realHead){throw 'Unverified operation reached signing or commit creation.'}
    $created=Invoke-DispatcherOwnedProvenanceCommit $repoRoot $parentSnapshot $nextTree '' 'implementation' 'fixture' $owner $policy $signer
    if($counter.Calls -ne 1 -or $created -cne (Invoke-Checked git @('-C',$repoRoot,'rev-parse','HEAD'))){throw 'Trusted commit receipt not created.'}
    if(Test-Path -LiteralPath $sentinel){throw 'Dispatcher inherited configurable Git signing helper.'}
    $createdProof=Get-DispatcherCommitReceipt $policy $created 17
    $createdRecord=[pscustomobject]@{sha=$created;commit=[pscustomobject]@{tree=[pscustomobject]@{sha=$nextTree}};parents=@([pscustomobject]@{sha=$realHead})}
    Assert-DispatcherCommitReceipt $createdProof $createdRecord $owner 'owner/ordinary' 17 $policy
    Assert-Rejected {Invoke-DispatcherOwnedProvenanceCommit $repoRoot $parentSnapshot $nextTree '' 'implementation' 'fixture' $owner $policy $signer} 'stale prior head'
    if($counter.Calls -ne 1){throw 'Stale request reached protected signing callback.'}
    'PASS: trusted commit creates exact receipt; stale requests never reach signer, inherited Git signing helper never executes.'


}finally{
    # This randomly named fixture directory is the only recursive cleanup.
    $resolved=(Resolve-Path -LiteralPath $root -ErrorAction Stop).ProviderPath
    $parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar)
    if([IO.Path]::GetDirectoryName($resolved) -cne $parent -or [IO.Path]::GetFileName($resolved) -cnotmatch '^issuepilot-provenance-fixture-[a-f0-9]{32}$'){
        throw 'Unsafe fixture cleanup path.'
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}

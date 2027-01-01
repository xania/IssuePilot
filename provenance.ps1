. "$PSScriptRoot/dispatcher-receipt.ps1"
# The dispatcher, not a model, resolves immutable GitHub commit-range proof.
function Get-SubmoduleGitHubData([string]$Endpoint) {
    $response=Invoke-ObservedSubmoduleApi $Endpoint
    if ($response.exitCode -ne 0) { throw 'Trusted GitHub metadata unavailable for submodule verification.' }
    try { return ($response.output | ConvertFrom-Json -ErrorAction Stop) } catch { throw 'Invalid trusted GitHub metadata.' }
}
function Get-SubmoduleSignatureEvidence([string]$Repository,[string]$Sha) {
    $parts=$Repository.Split('/')
    $query='query($owner:String!,$name:String!,$oid:GitObjectID!){repository(owner:$owner,name:$name){databaseId nameWithOwner object(oid:$oid){... on Commit{oid author{user{login databaseId}} signature{isValid state wasSignedByGitHub signer{login databaseId}} associatedPullRequests(first:100){nodes{baseRepository{databaseId} author{login ... on User{databaseId}} mergedBy{login ... on User{databaseId}} mergeCommit{oid}}}}}}}'
    $result=Invoke-ObservedSubmoduleApi 'graphql' @('-f',"query=$query",'-f',"owner=$($parts[0])",'-f',"name=$($parts[1])",'-f',"oid=$Sha")
    if ($result.exitCode){throw 'Trusted GitHub signature evidence unavailable.'}
    $response=$result.output|ConvertFrom-Json -ErrorAction Stop
    if ($response.PSObject.Properties['errors'] -and $response.errors){throw 'GitHub signature evidence incomplete.'}
    return $response.data.repository
}
function Test-VerifiedOwner($User,$Owner,[string]$IdField) {
    return ($User -and $User.PSObject.Properties[$IdField] -and
        $User.$IdField -eq $Owner.id -and $User.login -ieq $Owner.login)
}
function Assert-OwnerCommitProvenance($Commit,$Owner,[string]$Repository,$RepositoryId,[scriptblock]$ReadSignature) {
    if ($Commit.sha -cnotmatch '^[a-f0-9]{40}$' -or
        !(Test-VerifiedOwner $Commit.author $Owner 'id') -or $null -eq $Commit.committer -or
        $null -eq $Commit.commit.verification -or $Commit.commit.verification.verified -isnot [bool] -or
        !$Commit.commit.verification.verified -or $Commit.commit.verification.reason -cne 'valid') {
        throw "Unverified or foreign submodule commit $($Commit.sha)."
    }
    $evidence=& $ReadSignature $Repository $Commit.sha
    $object=$evidence.object
    $signature=$object.signature
    if ($evidence.databaseId -ne $RepositoryId -or $evidence.nameWithOwner -ine $Repository -or
        $object.oid -cne $Commit.sha -or !(Test-VerifiedOwner $object.author.user $Owner 'databaseId') -or
        !$signature -or $signature.isValid -isnot [bool] -or !$signature.isValid -or $signature.state -cne 'VALID' -or !$signature.signer) {
        throw "Unverified or foreign submodule commit $($Commit.sha)."
    }
    if ((Test-VerifiedOwner $Commit.committer $Owner 'id') -and
        (Test-VerifiedOwner $signature.signer $Owner 'databaseId')) {return}
    # GitHub web-flow signs on the platform's behalf. An attributed author
    # alone is not proof of who performed the merge. Require exact same-repo
    # evidence that the owner authored and merged the PR producing this SHA.
    if ($Commit.committer.id -eq 19864447 -and $Commit.committer.login -ceq 'web-flow' -and
        $signature.wasSignedByGitHub -is [bool] -and $signature.wasSignedByGitHub -and
        $signature.signer.databaseId -eq 19864447 -and $signature.signer.login -ceq 'web-flow') {
        foreach($pr in $object.associatedPullRequests.nodes) {
            if($pr.baseRepository.databaseId -eq $RepositoryId -and $pr.mergeCommit -and
                $pr.mergeCommit.oid -ceq $Commit.sha -and
                (Test-VerifiedOwner $pr.author $Owner 'databaseId') -and
                (Test-VerifiedOwner $pr.mergedBy $Owner 'databaseId')) {return}
        }
    }
    throw "Unverified or foreign submodule commit $($Commit.sha)."
}
# Not-yet-merged is a normal dependency, not a trust failure or a reason
# for another paid review. Preserve this typed result through nested checks.
function New-SubmoduleMergePending([string]$Repository,[string]$Pin,[switch]$RefChanged) {
    if($Repository -cnotmatch '^[A-Za-z0-9-]{1,39}/[A-Za-z0-9_.-]{1,100}$' -or $Pin -cnotmatch '^[a-f0-9]{40}$'){
        throw 'Invalid submodule merge dependency identity.'
    }
    $message=if($RefChanged){"Submodule $Repository default branch changed during merge verification for pin $Pin."}else{"Submodule $Repository pin $Pin is not yet reachable from its current default branch."}
    $exception=[InvalidOperationException]::new($message)
    $exception.Data['issuepilot-submodule-merge-pending']=$true
    return $exception
}
function Test-SubmoduleMergePending($Failure) {
    return $Failure.Exception.Data.Contains('issuepilot-submodule-merge-pending')
}
function Get-VerifiedSubmoduleSnapshot([string]$Url,[string]$Pin,$Owner,[scriptblock]$ReadMetadata={param($endpoint) Get-SubmoduleGitHubData $endpoint},[scriptblock]$ReadSignature={param($repository,$sha) Get-SubmoduleSignatureEvidence $repository $sha},$ReceiptPolicy,[scriptblock]$ReadReceipt,[switch]$RequireDefaultBranchReachable) {
    if (!$Owner -or $Owner.login -isnot [string] -or $Owner.login -cnotmatch '^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$' -or
        ($Owner.id -isnot [int] -and $Owner.id -isnot [long]) -or $Owner.id -le 0) { throw 'Submodule owner policy is absent or invalid.' }
    if ($Pin -cnotmatch '^[a-f0-9]{40}$' -or $Url -cnotmatch '^https://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9_.-]+?)(?:\.git)?$') {
        throw 'Unsupported submodule source or pin. Use canonical GitHub HTTPS.'
    }
    $login=$Matches[1]; $name=$Matches[2]
    if ($login -ine $Owner.login -or $name -in '.', '..' -or $name.EndsWith('.')) { throw 'Foreign submodule source.' }
    $repository="$login/$name"
    $info=& $ReadMetadata "repos/$repository"
    if ($info.full_name -ine $repository -or ($info.id -isnot [int] -and $info.id -isnot [long]) -or $info.id -le 0 -or $info.owner.id -ne $Owner.id -or $info.owner.login -ine $Owner.login -or
        $info.default_branch -isnot [string] -or [string]::IsNullOrWhiteSpace($info.default_branch)) {
        throw 'Submodule repository owner or default branch could not be verified.'
    }
    $default=[uri]::EscapeDataString($info.default_branch)
    $tip=& $ReadMetadata "repos/$repository/git/ref/heads/$default"
    if ($tip.ref -cne "refs/heads/$($info.default_branch)" -or $tip.object.type -cne 'commit' -or $tip.object.sha -cnotmatch '^[a-f0-9]{40}$') { throw 'Invalid submodule default-branch tip.' }
    $range=Get-VerifiedCommitRange $repository $info.id $tip.object.sha $Pin $Owner $ReadMetadata $ReadSignature $ReceiptPolicy $ReadReceipt -RequireDefaultBranchReachable:$RequireDefaultBranchReachable
    $latest=& $ReadMetadata "repos/$repository/git/ref/heads/$default"
    if ($latest.object.sha -cne $tip.object.sha) {
        if($RequireDefaultBranchReachable -and $latest.ref -ceq "refs/heads/$($info.default_branch)" -and
            $latest.object.type -ceq 'commit' -and $latest.object.sha -cmatch '^[a-f0-9]{40}$'){
            throw (New-SubmoduleMergePending $info.full_name $Pin -RefChanged)
        }
        throw 'Submodule default branch changed during authorization.'
    }
    $latestInfo=& $ReadMetadata "repos/$repository"
    if($RequireDefaultBranchReachable -and $latestInfo.full_name -ceq $info.full_name -and
        $latestInfo.id -eq $info.id -and $latestInfo.owner.id -eq $Owner.id -and
        $latestInfo.owner.login -ieq $Owner.login -and $latestInfo.default_branch -is [string] -and
        ![string]::IsNullOrWhiteSpace($latestInfo.default_branch) -and $latestInfo.default_branch -cne $info.default_branch){
        throw (New-SubmoduleMergePending $info.full_name $Pin -RefChanged)
    }
    if ($latestInfo.full_name -cne $info.full_name -or $latestInfo.id -ne $info.id -or
        $latestInfo.owner.id -ne $Owner.id -or $latestInfo.default_branch -cne $info.default_branch -or
        $latest.ref -cne "refs/heads/$($info.default_branch)" -or $latest.object.type -cne 'commit' -or $latest.object.sha -cne $tip.object.sha) {
        throw 'Submodule ownership or default branch changed during authorization.'
    }
    return [pscustomobject]@{Repository=$info.full_name; RepositoryId=$info.id; Default=$info.default_branch; Base=$tip.object.sha; Pin=$Pin; Tree=$range.Tree}
}
# Reuse the owner signature policy for ordinary PR and submodule ranges.
function Assert-CommitProvenance($Commit,$Owner,[string]$Repository,$RepositoryId,[scriptblock]$ReadSignature,$ReceiptPolicy,[scriptblock]$ReadReceipt) {
    if($Commit.sha -cnotmatch '^[a-f0-9]{40}$'){throw 'Invalid commit identity in range.'}
    try {Assert-OwnerCommitProvenance $Commit $Owner $Repository $RepositoryId $ReadSignature;return}
    catch {
        if(!$ReceiptPolicy){throw}
        $ownerFailure=$_
    }
    try {
        if($ReadReceipt){$proof=& $ReadReceipt $ReceiptPolicy $Commit.sha $RepositoryId}
        else{$proof=Get-DispatcherCommitReceipt $ReceiptPolicy $Commit.sha $RepositoryId}
        if(!$proof){throw $ownerFailure}
        Assert-DispatcherCommitReceipt $proof $Commit $Owner $Repository $RepositoryId $ReceiptPolicy
        return [pscustomobject]@{Commit=$proof.commit;Tree=$proof.tree;Parents=@($proof.parents)}
    }catch{throw "Unverified or foreign submodule commit $($Commit.sha)."}
}
function Get-VerifiedCommitRange([string]$Repository,$RepositoryId,[string]$Base,[string]$Head,$Owner,[scriptblock]$ReadMetadata,[scriptblock]$ReadSignature,$ReceiptPolicy,[scriptblock]$ReadReceipt,[switch]$RequireDefaultBranchReachable) {
    if($Repository -cnotmatch '^[A-Za-z0-9-]{1,39}/[A-Za-z0-9_.-]{1,100}$' -or
       $Base -cnotmatch '^[a-f0-9]{40}$' -or $Head -cnotmatch '^[a-f0-9]{40}$' -or
       ($RepositoryId -isnot [int] -and $RepositoryId -isnot [long]) -or $RepositoryId -le 0){
        throw 'Invalid exact commit range identity.'
    }
    $exact=& $ReadMetadata "repos/$Repository/commits/$Head"
    if ($exact.sha -cne $Head -or $exact.commit.tree.sha -cnotmatch '^[a-f0-9]{40}$') {
        throw 'Submodule pin or tree does not identify the requested commit.'
    }
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $page=1; $total=$null; $mergeBase=$null; $status=$null; $receiptCommits=[Collections.Generic.List[object]]::new()
    do {
        $comparison=& $ReadMetadata "repos/$Repository/compare/$Base...$($Head)?per_page=100&page=$page"
        if ($comparison.base_commit.sha -cne $Base -or $comparison.merge_base_commit.sha -cnotmatch '^[a-f0-9]{40}$' -or
            $comparison.status -cnotin 'ahead','behind','identical','diverged' -or
            ($comparison.total_commits -isnot [int] -and $comparison.total_commits -isnot [long]) -or
            $comparison.total_commits -lt 0 -or $comparison.total_commits -gt 10000 -or
            $comparison.ahead_by -ne $comparison.total_commits -or $comparison.commits -isnot [array]) {
            throw 'Incomplete submodule commit range metadata.'
        }
        # Only final merge requires the exact pin in default history. A zero
        # ahead count and a merge base equal to the pin prove reachability,
        # including older ancestors; mere commit existence is insufficient.
        if($RequireDefaultBranchReachable){
            if((($comparison.total_commits -eq 0) -ne ($comparison.status -cin 'behind','identical')) -or
                (($comparison.status -ceq 'identical') -ne ($Base -ceq $Head)) -or
                ($comparison.total_commits -gt 0 -and ($comparison.commits.Count -eq 0 -or
                    $comparison.commits.Count -gt 100 -or $comparison.commits.Count -gt $comparison.total_commits -or
                    $comparison.merge_base_commit.sha -ceq $Head))){
                throw 'Incomplete submodule commit range metadata.'
            }
            if($comparison.total_commits -gt 0){
                throw (New-SubmoduleMergePending $Repository $Head)
            }
        }
        if ($null -eq $total) {
            $total=$comparison.total_commits
            $mergeBase=$comparison.merge_base_commit.sha
            $status=$comparison.status
        }
        if ($comparison.total_commits -ne $total -or $comparison.merge_base_commit.sha -cne $mergeBase -or
            $comparison.status -cne $status -or (($total -eq 0) -ne ($status -cin 'behind','identical')) -or
            $comparison.commits.Count -gt 100 -or ($comparison.commits.Count -eq 0 -and $seen.Count -lt $total)) {
            throw 'Incomplete submodule commit range pagination.'
        }
        foreach ($commit in $comparison.commits) {
            $receipt=Assert-CommitProvenance $commit $Owner $Repository $RepositoryId $ReadSignature $ReceiptPolicy $ReadReceipt
            if($receipt){$receiptCommits.Add($receipt)}
            if (!$seen.Add($commit.sha)) { throw 'Duplicate submodule commit in range metadata.' }
        }
        if ($seen.Count -gt $total) { throw 'Inconsistent submodule commit range metadata.' }
        $page++
    } while ($seen.Count -lt $total)
    if (($total -gt 0 -and !$seen.Contains($Head)) -or ($total -eq 0 -and $mergeBase -cne $Head)) {
        throw 'Submodule comparison does not identify the pinned commit.'
    }
    return [pscustomobject]@{Repository=$Repository;RepositoryId=$RepositoryId;Base=$Base;Head=$Head;Tree=$exact.commit.tree.sha;MergeBase=$mergeBase;Commits=@($seen);ReceiptCommits=@($receiptCommits.ToArray())}
}
function Assert-ProvenanceRepositoryIdentity($Info,[string]$Repository,$Owner) {
    if(!$Owner -or $Owner.login -isnot [string] -or $Owner.login -cnotmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,38}$' -or
        ($Owner.id -isnot [int] -and $Owner.id -isnot [long]) -or $Owner.id -le 0 -or
        $Info.full_name -ine $Repository -or ($Info.id -isnot [int] -and $Info.id -isnot [long]) -or $Info.id -le 0 -or
        !(Test-VerifiedOwner $Info.owner $Owner 'id')){
        throw 'Repository owner identity could not be verified.'
    }
}
function Get-ProvenanceRef($ReadMetadata,[string]$Repository,[string]$Branch) {
    if(!$Branch -or $Branch.StartsWith('-') -or $Branch.Length -gt 255 -or
        $Branch -cnotmatch '^[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*$' -or
        $Branch.Contains('..') -or @($Branch.Split('/')|Where-Object {$_.StartsWith('.') -or $_.EndsWith('.') -or $_.EndsWith('.lock')}).Count){
        throw 'Invalid exact provenance branch name.'
    }
    $encoded=[uri]::EscapeDataString($Branch)
    $ref=& $ReadMetadata "repos/$Repository/git/ref/heads/$encoded"
    if($ref.ref -cne "refs/heads/$Branch" -or $ref.object.type -cne 'commit' -or $ref.object.sha -cnotmatch '^[a-f0-9]{40}$'){
        throw 'Authenticated provenance ref unavailable.'
    }
    return $ref.object.sha
}
function Assert-ProvenancePullIdentity($Pull,[int]$Number,$Info,[string]$ExpectedHead,[string]$ExpectedBase,[switch]$AllowForkReview) {
    if($Pull.number -ne $Number -or $Pull.state -cne 'open' -or !$Pull.base.repo -or !$Pull.head.repo -or
        $Pull.base.repo.id -ne $Info.id -or $Pull.base.repo.full_name -cne $Info.full_name -or
        $Pull.base.sha -cne $ExpectedBase -or $Pull.head.sha -cne $ExpectedHead -or
        $Pull.base.ref -isnot [string] -or $Pull.head.ref -isnot [string] -or
        $Pull.head.repo.full_name -cnotmatch '^[A-Za-z0-9-]{1,39}/[A-Za-z0-9_.-]{1,100}$' -or
        ($Pull.head.repo.id -isnot [int] -and $Pull.head.repo.id -isnot [long]) -or $Pull.head.repo.id -le 0 -or
        (!$AllowForkReview -and ($Pull.head.repo.id -ne $Info.id -or $Pull.head.repo.full_name -cne $Info.full_name))){
        throw 'Exact authenticated pull request identity changed or is unverified.'
    }
}
function Get-VerifiedPullRequestSnapshot([string]$Repository,[int]$Number,[string]$Head,[string]$Base,$Owner,
    [scriptblock]$ReadMetadata={param($endpoint) Get-SubmoduleGitHubData $endpoint},
    [scriptblock]$ReadSignature={param($repository,$sha) Get-SubmoduleSignatureEvidence $repository $sha},
    $ReceiptPolicy,[scriptblock]$ReadReceipt,[switch]$AllowForkReview) {
    if($Number -le 0 -or $Repository -cnotmatch '^[A-Za-z0-9-]{1,39}/[A-Za-z0-9_.-]{1,100}$' -or
        $Base -cnotmatch '^[a-f0-9]{40}$' -or $Head -cnotmatch '^[a-f0-9]{40}$'){
        throw 'Invalid exact pull request provenance request.'
    }
    $info=& $ReadMetadata "repos/$Repository"
    Assert-ProvenanceRepositoryIdentity $info $Repository $Owner
    $pull=& $ReadMetadata "repos/$Repository/pulls/$Number"
    Assert-ProvenancePullIdentity $pull $Number $info $Head $Base -AllowForkReview:$AllowForkReview
    if((Get-ProvenanceRef $ReadMetadata $info.full_name $pull.base.ref) -cne $Base -or
        (Get-ProvenanceRef $ReadMetadata $pull.head.repo.full_name $pull.head.ref) -cne $Head){
        throw 'Authenticated PR head or base ref changed.'
    }
    $range=Get-VerifiedCommitRange $info.full_name $info.id $Base $Head $Owner $ReadMetadata $ReadSignature $ReceiptPolicy $ReadReceipt
    $latestInfo=& $ReadMetadata "repos/$Repository"
    Assert-ProvenanceRepositoryIdentity $latestInfo $Repository $Owner
    $latest=& $ReadMetadata "repos/$Repository/pulls/$Number"
    Assert-ProvenancePullIdentity $latest $Number $latestInfo $Head $Base -AllowForkReview:$AllowForkReview
    if($latestInfo.id -ne $info.id -or $latestInfo.full_name -cne $info.full_name -or
        $latest.head.repo.id -ne $pull.head.repo.id -or $latest.head.repo.full_name -cne $pull.head.repo.full_name -or
        $latest.head.ref -cne $pull.head.ref -or $latest.base.ref -cne $pull.base.ref -or
        (Get-ProvenanceRef $ReadMetadata $info.full_name $pull.base.ref) -cne $Base -or
        (Get-ProvenanceRef $ReadMetadata $pull.head.repo.full_name $pull.head.ref) -cne $Head) {
        throw 'Authenticated PR identity changed during provenance verification.'
    }
    return $range
}
# Called on non-executing fetched objects before any worktree population.
# Independent object graph catches omitted secondary parents or inconsistent
# compare responses. An ancestry-path traversal would omit side branches.
function Assert-VerifiedLocalCommitRange([string]$Checkout,$Snapshot) {
    if($Snapshot.Base -cnotmatch '^[a-f0-9]{40}$' -or $Snapshot.Head -cnotmatch '^[a-f0-9]{40}$' -or
        $Snapshot.Tree -cnotmatch '^[a-f0-9]{40}$' -or $Snapshot.Commits -isnot [array] -or
        $Snapshot.Commits.Count -gt 10000){throw 'Invalid verified provenance snapshot.'}
    $git=Get-GuardedCheckoutArguments $Checkout
    Assert-SubmoduleGitConfig $git
    if((Invoke-GuardedCheckoutGit $Checkout @('rev-parse','--is-shallow-repository')) -cne 'false' -or
        (Invoke-GuardedCheckoutGit $Checkout @('rev-parse','--verify',"$($Snapshot.Base)^{commit}")) -cne $Snapshot.Base -or
        (Invoke-GuardedCheckoutGit $Checkout @('rev-parse','--verify',"$($Snapshot.Head)^{commit}")) -cne $Snapshot.Head -or
        (Invoke-GuardedCheckoutGit $Checkout @('rev-parse','--verify',"$($Snapshot.Head)^{tree}")) -cne $Snapshot.Tree){
        throw 'Local fetched objects disagree with authenticated provenance.'
    }
    $actual=@((Invoke-GuardedCheckoutGit $Checkout @('rev-list','--max-count=10001',"$($Snapshot.Base)..$($Snapshot.Head)",'--')) -split '\r?\n'|Where-Object {$_})
    if($actual.Count -ne $Snapshot.Commits.Count -or @($actual | Where-Object {$_ -cnotmatch '^[a-f0-9]{40}$'}).Count){
        throw 'Local exact new-commit set differs from authenticated provenance.'
    }
    if($actual.Count -and (Compare-Object @($actual|Sort-Object) @($Snapshot.Commits|Sort-Object) -CaseSensitive)){
        throw 'Local exact new-commit set differs from authenticated provenance.'
    }
    if($Snapshot.PSObject.Properties['ReceiptCommits']){
        foreach($receipt in $Snapshot.ReceiptCommits){
            if($receipt.Commit -cnotmatch '^[a-f0-9]{40}$' -or $receipt.Commit -cnotin $actual -or
                (Invoke-GuardedCheckoutGit $Checkout @('rev-parse',"$($receipt.Commit)^{tree}")) -cne $receipt.Tree -or
                (Invoke-GuardedCheckoutGit $Checkout @('show','--no-notes','-s','--format=%P',$receipt.Commit)) -cne ($receipt.Parents -join ' ')){
                throw 'Local receipt commit tree or ordered parents differ from authenticated provenance.'
            }
        }
    }
}

function Assert-ExactPullRequestProvenance([string]$Checkout,[string]$Repository,[int]$Number,[string]$Head,[string]$Base,$Owner,
    [scriptblock]$ReadMetadata={param($endpoint) Get-SubmoduleGitHubData $endpoint},
    [scriptblock]$ReadSignature={param($repository,$sha) Get-SubmoduleSignatureEvidence $repository $sha},
    $ReceiptPolicy,[scriptblock]$ReadReceipt,[switch]$AllowForkReview) {
    $snapshot=Get-VerifiedPullRequestSnapshot $Repository $Number $Head $Base $Owner $ReadMetadata $ReadSignature $ReceiptPolicy $ReadReceipt -AllowForkReview:$AllowForkReview
    Assert-VerifiedLocalCommitRange $Checkout $snapshot
    return $snapshot
}
# Trusted caller has fetched only objects through the existing guarded Git
# boundary and holds the issue/worktree lock. No candidate source executes.
# This adds a new opt-in entry point; it does not replace the existing
# dispatcher until the protected receipt producer and policy are enrolled.
function Open-ProvenanceGuardedPullRequestWorktree([string]$Checkout,[string]$Path,[string]$Repository,[int]$Number,[string]$Head,[string]$Base,$Owner,$Config,
    [scriptblock]$ReadMetadata={param($endpoint) Get-SubmoduleGitHubData $endpoint},
    [scriptblock]$ReadSignature={param($repository,$sha) Get-SubmoduleSignatureEvidence $repository $sha},
    $ReceiptPolicy,[scriptblock]$ReadReceipt,[switch]$AllowForkReview) {
    $expected=Assert-ExactPullRequestProvenance $Checkout $Repository $Number $Head $Base $Owner $ReadMetadata $ReadSignature $ReceiptPolicy $ReadReceipt -AllowForkReview:$AllowForkReview
    $verify={
        param([string]$Worktree)
        $fresh=Assert-ExactPullRequestProvenance $Worktree $Repository $Number $Head $Base $Owner $ReadMetadata $ReadSignature $ReceiptPolicy $ReadReceipt -AllowForkReview:$AllowForkReview
        if($fresh.RepositoryId -ne $expected.RepositoryId -or $fresh.Tree -cne $expected.Tree -or
            (Invoke-GuardedCheckoutGit $Worktree @('rev-parse','HEAD')) -cne $Head){
            throw 'Exact provenance identity changed before worktree handover.'
        }
    }
    # New-GuardedWorktree first registers without population. The callback
    # runs on both sides of read-tree; existing submodule safety and config
    # checks remain mandatory. Final verification happens before returning.
    New-GuardedWorktree $Checkout $Path $Head $Config @('--detach',$Path,$Head) $verify
    & $verify $Path
}

# A trusted caller must own the issue/worktree lock and have drained the
# implementation process. The capability callback belongs to the separately
# provisioned protected dispatcher identity, never the candidate or its
# model. This helper has no private-key path, key access, or signer endpoint.
# It performs the commit itself and invokes the capability only after the
# exact pre-authorized staged tree and ordered parents are reproduced.
function Invoke-DispatcherOwnedProvenanceCommit([string]$Tree,$ParentSnapshot,[string]$ExpectedTree,[string]$MergeParent,[string]$Operation,[string]$Message,$Owner,$Policy,[scriptblock]$SignCreatedCommit) {
    Assert-DispatcherProvenancePolicy $Policy
    if(!$SignCreatedCommit -or $ExpectedTree -cnotmatch '^[a-f0-9]{40}$' -or
        $Operation -cnotin 'implementation','base-integration','merge-conflict' -or
        (($Operation -ceq 'implementation') -ne (!$MergeParent)) -or
        ($MergeParent -and ($MergeParent -cnotmatch '^[a-f0-9]{40}$' -or $MergeParent -cne $ParentSnapshot.Base)) -or
        !$Message -or $Message.Length -gt 1024 -or $Message -match '[\x00\r\n]'){
        throw 'Invalid authorized dispatcher commit operation.'
    }
    $path=Get-PlainAbsolutePath $Tree
    $proofRoot=Get-PlainAbsolutePath $Policy.proofRoot
    if(Test-PathContainedIn $proofRoot $path){throw 'Dispatcher proof directory must be outside the candidate.'}
    Assert-VerifiedLocalCommitRange $path $ParentSnapshot
    $prior=$ParentSnapshot.Head
    $git=Get-GuardedCheckoutArguments $path
    Assert-SubmoduleGitConfig $git
    if((Invoke-GuardedCheckoutGit $path @('rev-parse','HEAD')) -cne $prior -or
        (Invoke-GuardedCheckoutGit $path @('write-tree')) -cne $ExpectedTree -or
        (Get-ExactMergeHead $path) -cne $MergeParent){
        throw 'Dispatcher commit tree or parent changed before creation.'
    }
    $parents=@($prior)
    if($MergeParent){$parents+=@($MergeParent)}
    # No arbitrary receipt signing function is exposed: the caller cannot
    # supply a post-commit SHA. Only the guarded Git commit below produces it.
    # The detached receipt is the signature; never run a configured Git GPG/SSH helper.
    $null=Invoke-GuardedCheckoutGit $path @('commit','--no-gpg-sign','-m',$Message)
    $head=Invoke-GuardedCheckoutGit $path @('rev-parse','HEAD')
    $actualParents=@((Invoke-GuardedCheckoutGit $path @('show','--no-notes','-s','--format=%P',$head)) -split ' '|Where-Object {$_})
    if($head -cnotmatch '^[a-f0-9]{40}$' -or $head -ceq $prior -or
        (Invoke-GuardedCheckoutGit $path @('rev-parse',"$($head)^{tree}")) -cne $ExpectedTree -or
        ($actualParents -join ' ') -cne ($parents -join ' ') -or (Get-ExactMergeHead $path)){
        throw 'New commit does not match the verified dispatcher operation.'
    }
    $proof=[pscustomobject]@{version=1;repository=$ParentSnapshot.Repository;repositoryId=$ParentSnapshot.RepositoryId;ownerId=$Owner.id;
        dispatcher=$Policy.identity;commit=$head;tree=$ExpectedTree;parents=$parents;operation=$Operation;signature=''}
    # The externally protected signing capability receives immutable
    # canonical bytes, never editable candidate paths or command strings.
    $payload=Get-DispatcherCommitReceiptPayload $proof
    $proof.signature=& $SignCreatedCommit $payload
    $commit=[pscustomobject]@{sha=$head;commit=[pscustomobject]@{tree=[pscustomobject]@{sha=$ExpectedTree}};parents=@($parents|ForEach-Object{[pscustomobject]@{sha=$_}})}
    Assert-DispatcherCommitReceipt $proof $commit $Owner $ParentSnapshot.Repository $ParentSnapshot.RepositoryId $Policy
    if((Invoke-GuardedCheckoutGit $path @('rev-parse','HEAD')) -cne $head -or
        (Invoke-GuardedCheckoutGit $path @('rev-parse','HEAD^{tree}')) -cne $ExpectedTree){
        throw 'Created commit changed before receipt persistence.'
    }
    # Create-only. Never replace a pre-existing signature or publish a commit
    # with an incomplete or missing receipt. Failure retains the commit.
    $path=Join-Path $proofRoot ("$($proof.repositoryId)-$head.json")
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes(($proof|ConvertTo-Json -Depth 6 -Compress))
    $stream=[IO.File]::Open($path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try{$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
    return $head
}

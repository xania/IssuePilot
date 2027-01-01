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
function Get-VerifiedSubmoduleSnapshot([string]$Url,[string]$Pin,$Owner,[scriptblock]$ReadMetadata={param($endpoint) Get-SubmoduleGitHubData $endpoint},[scriptblock]$ReadSignature={param($repository,$sha) Get-SubmoduleSignatureEvidence $repository $sha},[switch]$RequireDefaultBranchReachable) {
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
    $exact=& $ReadMetadata "repos/$repository/commits/$Pin"
    if ($exact.sha -cne $Pin -or $exact.commit.tree.sha -cnotmatch '^[a-f0-9]{40}$') { throw 'Submodule pin or tree does not identify the requested commit.' }
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $page=1; $total=$null
    do {
        $comparison=& $ReadMetadata "repos/$repository/compare/$($tip.object.sha)...${Pin}?per_page=100&page=$page"
        if ($comparison.base_commit.sha -cne $tip.object.sha -or $comparison.merge_base_commit.sha -cnotmatch '^[a-f0-9]{40}$' -or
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
                (($comparison.status -ceq 'identical') -ne ($tip.object.sha -ceq $Pin)) -or
                ($comparison.total_commits -gt 0 -and ($comparison.commits.Count -eq 0 -or
                    $comparison.commits.Count -gt 100 -or $comparison.commits.Count -gt $comparison.total_commits -or
                    $comparison.merge_base_commit.sha -ceq $Pin))){
                throw 'Incomplete submodule commit range metadata.'
            }
            if($comparison.total_commits -gt 0){
                throw (New-SubmoduleMergePending $info.full_name $Pin)
            }
        }
        if ($null -eq $total) { $total=$comparison.total_commits }
        if ($comparison.total_commits -ne $total -or $comparison.commits.Count -gt 100 -or
            ($comparison.commits.Count -eq 0 -and $seen.Count -lt $total)) { throw 'Incomplete submodule commit range pagination.' }
        foreach ($commit in $comparison.commits) {
            Assert-OwnerCommitProvenance $commit $Owner $repository $info.id $ReadSignature
            if (!$seen.Add($commit.sha)) { throw 'Duplicate submodule commit in range metadata.' }
        }
        if ($seen.Count -gt $total) { throw 'Inconsistent submodule commit range metadata.' }
        $page++
    } while ($seen.Count -lt $total)
    if (($total -gt 0 -and !$seen.Contains($Pin)) -or ($total -eq 0 -and $comparison.merge_base_commit.sha -cne $Pin)) {
        throw 'Submodule comparison does not identify the pinned commit.'
    }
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
    return [pscustomobject]@{Repository=$info.full_name; RepositoryId=$info.id; Default=$info.default_branch; Base=$tip.object.sha; Pin=$Pin; Tree=$exact.commit.tree.sha}
}
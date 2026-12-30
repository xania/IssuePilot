# The dispatcher, not a model, resolves immutable GitHub commit-range proof.
function Get-SubmoduleGitHubData([string]$Endpoint) {
    $response=Invoke-NativeCaptured gh @('api','--hostname','github.com',$Endpoint)
    if ($response.exitCode -ne 0) { throw 'Trusted GitHub metadata unavailable for submodule verification.' }
    try { return ($response.output | ConvertFrom-Json -ErrorAction Stop) } catch { throw 'Invalid trusted GitHub metadata.' }
}
function Assert-OwnerCommitProvenance($Commit,$Owner) {
    if ($Commit.sha -cnotmatch '^[a-f0-9]{40}$' -or $null -eq $Commit.author -or
        $Commit.author.id -ne $Owner.id -or $Commit.author.login -ine $Owner.login -or
        $null -eq $Commit.committer -or $Commit.committer.id -ne $Owner.id -or $Commit.committer.login -ine $Owner.login -or
        $null -eq $Commit.commit.verification -or $Commit.commit.verification.verified -isnot [bool] -or
        !$Commit.commit.verification.verified -or $Commit.commit.verification.reason -cne 'valid') {
        throw "Unverified or foreign submodule commit $($Commit.sha)."
    }
}
function Get-VerifiedSubmoduleSnapshot([string]$Url,[string]$Pin,$Owner,[scriptblock]$ReadMetadata={param($endpoint) Get-SubmoduleGitHubData $endpoint}) {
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
    if ($exact.sha -cne $Pin) { throw 'Submodule pin does not identify the requested commit.' }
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
        if ($null -eq $total) { $total=$comparison.total_commits }
        if ($comparison.total_commits -ne $total -or $comparison.commits.Count -gt 100 -or
            ($comparison.commits.Count -eq 0 -and $seen.Count -lt $total)) { throw 'Incomplete submodule commit range pagination.' }
        foreach ($commit in $comparison.commits) {
            Assert-OwnerCommitProvenance $commit $Owner
            if (!$seen.Add($commit.sha)) { throw 'Duplicate submodule commit in range metadata.' }
        }
        if ($seen.Count -gt $total) { throw 'Inconsistent submodule commit range metadata.' }
        $page++
    } while ($seen.Count -lt $total)
    if (($total -gt 0 -and !$seen.Contains($Pin)) -or ($total -eq 0 -and $comparison.merge_base_commit.sha -cne $Pin)) {
        throw 'Submodule comparison does not identify the pinned commit.'
    }
    $latest=& $ReadMetadata "repos/$repository/git/ref/heads/$default"
    if ($latest.object.sha -cne $tip.object.sha) { throw 'Submodule default branch changed during authorization.' }
    $latestInfo=& $ReadMetadata "repos/$repository"
    if ($latestInfo.full_name -cne $info.full_name -or $latestInfo.id -ne $info.id -or
        $latestInfo.owner.id -ne $Owner.id -or $latestInfo.default_branch -cne $info.default_branch -or
        $latest.ref -cne "refs/heads/$($info.default_branch)" -or $latest.object.type -cne 'commit' -or $latest.object.sha -cne $tip.object.sha) {
        throw 'Submodule ownership or default branch changed during authorization.'
    }
    return [pscustomobject]@{Repository=$info.full_name; RepositoryId=$info.id; Default=$info.default_branch; Base=$tip.object.sha; Pin=$Pin}
}
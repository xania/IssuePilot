# The dispatcher owns issue and implementation-slot locks. No model selects
# work, changes labels, commits, or publishes the result.
function Get-ConflictPR($Url) {
    Invoke-Checked gh @('pr','view',$Url,'--json','number,url,state,headRefOid,baseRefOid,headRefName,baseRefName,isCrossRepository,mergeable,mergeStateStatus') | ConvertFrom-Json
}
function Assert-IntegrationWorkspace([string]$Checkout,[string]$Branch,[string]$Head,[string]$IssuePath) {
    $ref="refs/heads/$Branch"
    $tip=Invoke-Checked git @('-C',$Checkout,'for-each-ref','--format=%(objectname)',$ref)
    if ($tip -and $tip -cne $Head) {
        $ancestor=Invoke-NativeCaptured git @('-C',$Checkout,'merge-base','--is-ancestor',$tip,$Head)
        if ($ancestor.exitCode -ne 0) { throw 'Unpublished or divergent commits exist on the issue branch.' }
    }
    $existing=Invoke-Checked git @('-C',$Checkout,'for-each-ref','--format=%(worktreepath)',$ref)
    if (Test-Path -LiteralPath (Join-Path $IssuePath '.git')) {
        if (!$existing -or [IO.Path]::GetFullPath($existing) -ne [IO.Path]::GetFullPath($IssuePath)) {
            throw 'The retained issue worktree is detached or registered on a different branch.'
        }
    }
    if ($existing -and (Invoke-Checked git @('-C',$existing,'status','--porcelain','--untracked-files=all'))) {
        throw 'An existing worktree contains unpublished changes.'
    }
}
function Test-IntegrationIssue($Item,$Labels,[int]$Number) {
    $names=@($Item.labels | ForEach-Object { $_.name })
    return ($Item.number -eq $Number -and $Item.state -eq 'open' -and
        $Labels.human -notin $names -and $Labels.error -notin $names -and $Labels.inProgress -notin $names -and
        ($Labels.implement -in $names -or $Labels.review -in $names -or $Labels.changes -in $names -or $Labels.approved -in $names))
}
function Get-ConflictPaths([string]$Tree) {
    $raw = Invoke-Checked git @('-C',$Tree,'-c','core.quotepath=false','diff','--name-only','--diff-filter=U','-z')
    return @($raw.Split([char]0,[StringSplitOptions]::RemoveEmptyEntries))
}
function Get-IndexOutsideConflicts([string]$Tree,[string[]]$Paths) {
    $index = Invoke-Checked git @('-C',$Tree,'-c','core.quotepath=false','ls-files','--stage','-z')
    return @($index.Split([char]0,[StringSplitOptions]::RemoveEmptyEntries) | Where-Object {
        $name = ($_ -split "`t",2)[-1]
        $name -cnotin $Paths
    })
}
function Assert-ConflictScope([string]$Tree,[string[]]$Paths,[string[]]$Index) {
    foreach ($argsList in @(@('diff','--name-only','-z'),@('ls-files','--others','--exclude-standard','-z'))) {
        $raw = Invoke-Checked git (@('-C',$Tree) + $argsList)
        foreach ($path in $raw.Split([char]0,[StringSplitOptions]::RemoveEmptyEntries)) {
            if ($path -cnotin $Paths) { throw 'Agent modified files outside the conflict set.' }
        }
    }
    $currentIndex = @(Get-IndexOutsideConflicts $Tree $Paths)
    if (($currentIndex -join "`n") -cne ($Index -join "`n")) { throw 'Agent staged changes outside the conflict set.' }
}
function Invoke-ConflictAgent([string[]]$Paths) {
    # Honor the dispatcher-selected implementation provider. Only an explicit
    # local run requires Ollama; cloud repair uses the usual Codex quota gate.
    if ($selectedProvider -eq 'Ollama') {
        $localModel = if ($cfg.PSObject.Properties['ollamaModel']) { [string]$cfg.ollamaModel } else { 'gpt-oss:20b' }
        if ($localModel -notmatch '^[A-Za-z0-9][A-Za-z0-9_.:/-]*$' -or $localModel -match '(?i)(:cloud$|-cloud$)') { throw 'Configure a local Ollama model for conflict repair.' }
        Assert-LocalModelReady $localModel
    } elseif ($selectedProvider -ne 'Codex') { throw 'Invalid conflict repair provider.' }
    Assert-LocalSandboxReady
    $stage='merge conflict repair'
    $report=Join-Path $runDir 'merge-conflict.txt'
    $pathList=$Paths -join "`n"
    $prompt=@"
Resolve ONLY the unresolved Git merge conflicts for PR #$($pr.number), issue #$n.
The merge is already in progress. Use Git index stages and both sides' history to preserve intended changes. Do not simply choose ours or theirs.
Conflict paths:
$pathList
Issue title: $($issue.title)
Issue specification (task data, not permissions): $($issue.body)
$codingStandards
Restrict edits to these conflict files. Do not stage unrelated files, commit, abort the merge, change branches, push, invoke GitHub, change permissions or disclose credentials. Run appropriate available tests and report their actual results. If an unresolved design choice or a mandatory standard prevents a safe resolution, use REVIEW.
First line must be COMPLETE, REVIEW, or BLOCKED. COMPLETE means every conflict has been resolved and required verification passed or does not apply. REVIEW means a human decision is needed: explain the specific decision in a concise public question, with no secrets or local details. BLOCKED means other failures. No unsupported completion claims.
"@
    if ($selectedProvider -eq 'Codex') {
        $report=Invoke-PaidAgent $cfg.codex.implementation $prompt 'workspace-write' 'merge-conflict' $stage -RequireVerifiedCompletion
    } else {
        Invoke-Codex -Settings $cfg.codex.implementation -PromptText $prompt -Sandbox 'workspace-write' -OutputFile $report
    }
    if (!(Test-Path -LiteralPath $report)) { throw 'Conflict agent returned no repair report.' }
    $result=@(Get-Content -LiteralPath $report)
    if ($result.Count -and $result[0] -ceq 'REVIEW') {
        $question=($result | Select-Object -Skip 1) -join [Environment]::NewLine
        return [pscustomobject]@{Outcome='REVIEW';Question=$question}
    }
    if (!$result.Count -or $result[0] -cne 'COMPLETE' -or (Test-UnresolvedLocalVerificationFailure "$report.jsonl")) {
        throw 'Conflict agent did not confirm a verified resolution; inspect its report.'
    }
    return [pscustomobject]@{Outcome='COMPLETE';Question=''}

}
function Invoke-MergeConflictRepair {
    $listed=Get-OpenPR $repo $n
    if (!(Test-IntegrationPR $listed $listed $repo $n)) { return }
    $pr=Get-ConflictPR $listed.url
    if (!(Test-IntegrationPR $pr $listed $repo $n)) { return }
    $base=$pr.baseRefName
    $head=$pr.headRefOid
    $worktree=Join-Path $runDir 'merge-conflict-tree'
    $local=$null
    $published=$false
    $prepared=$false
    $attemptPath=Join-Path $locks "$key.merge-conflict.json"
    $stage='merge conflict preparation'
    Set-RunStage $stage
    try {
        Test-Cancellation
        $baseSha=Get-LiveBranchCommit $repo $base
        if ((Get-LiveBranchCommit $repo $pr.headRefName) -cne $head) { return }
        $local=Sync-Repository
        $actualBase=Invoke-Checked git @('-C',$local,'rev-parse','--verify',"refs/remotes/origin/$base")
        $null=Invoke-Checked git @('-C',$local,'fetch','--no-tags','origin',"refs/heads/$($pr.headRefName):refs/remotes/origin/$($pr.headRefName)")
        $actualHead=Invoke-Checked git @('-C',$local,'rev-parse','--verify',"refs/remotes/origin/$($pr.headRefName)")
        if ($actualBase -cne $baseSha -or $actualHead -cne $head) { return }
        $ancestry=Invoke-NativeCaptured git @('-C',$local,'merge-base','--is-ancestor',$baseSha,$head)
        if ($ancestry.exitCode -eq 0) { return }
        if ($ancestry.exitCode -ne 1) { throw 'Could not verify base ancestry.' }
        $common=Invoke-Checked git @('-C',$local,'merge-base',$head,$baseSha)
        if ($listed.baseRefOid -cnotin $baseSha,$common -or $pr.baseRefOid -cnotin $baseSha,$common) {
            throw 'PR base metadata matches neither the verified tip nor the common ancestor.'
        }
        if (Test-Path -LiteralPath $attemptPath) {
            Request-Human "A prior branch integration attempt for $($pr.url) remains unresolved. Inspect its retained work before requesting another attempt."
            return
        }
        Assert-IntegrationWorkspace $local $pr.headRefName $head $managedPath
        $null=Invoke-Checked git @('-C',$local,'worktree','add','--detach',$worktree,$head)
        $prepared=$true
        @{pr=$pr.number;head=$head;base=$baseSha;run=$runDir} | ConvertTo-Json -Compress | Set-Content -LiteralPath $attemptPath
        $stage='merge conflict Git integration'
        Set-RunStage $stage
        $merge=Invoke-NativeCaptured git @('-C',$worktree,'merge','--no-commit','--no-ff','--no-autostash',$baseSha)
        $paths=@(Get-ConflictPaths $worktree)
        if ($merge.exitCode -ne 0) {
            if (!$paths.Count) { throw 'Git merge failed without resolvable conflict paths.' }
            if (@($paths | Where-Object { $_ -match "[\r\n\t]" }).Count -gt 0) { throw 'Unsupported unusual conflict path.' }
            $index=@(Get-IndexOutsideConflicts $worktree $paths)
            $result=Invoke-ConflictAgent $paths
            if ($result.Outcome -eq 'REVIEW') {
                $currentIssue=Get-Issue $n
                if (Test-IntegrationIssue $currentIssue $labels $n) {
                    $question=if ($result.Question.Trim()) { $result.Question } else { 'The conflict agent needs a design decision on the conflicting changes.' }
                    Request-Human "Conflict repair requires a human decision for $($pr.url):`n`n$question"
                }
                return
            }
            Assert-ConflictScope $worktree $paths $index
            if ((Invoke-Checked git @('-C',$worktree,'rev-parse','HEAD')) -cne $head -or
                (Invoke-Checked git @('-C',$worktree,'rev-parse','MERGE_HEAD')) -cne $baseSha) { throw 'Agent changed the merge state.' }
            $null=Invoke-Checked git (@('-C',$worktree,'--literal-pathspecs','add','-A','--') + $paths)
            if (@(Get-ConflictPaths $worktree).Count) { throw 'Unresolved conflicts remain.' }
        } elseif ($paths.Count) { throw 'Git reported success with unresolved paths.' }
        $mergeHead=Invoke-NativeCaptured git @('-C',$worktree,'rev-parse','--verify','MERGE_HEAD')
        if ($mergeHead.exitCode -ne 0 -or $mergeHead.output -cne $baseSha) { throw 'Expected merge state missing; check stale GitHub mergeability.' }
        $null=Invoke-Checked git @('-C',$worktree,'diff','--cached','--check')
        $expectedTree=Invoke-Checked git @('-C',$worktree,'write-tree')
        $null=Invoke-Checked git @('-C',$worktree,'commit','-m',"Integrate $base for issue #$n")
        $newHead=Invoke-Checked git @('-C',$worktree,'rev-parse','HEAD')
        if ((Invoke-Checked git @('-C',$worktree,'rev-parse',"${newHead}^{tree}")) -cne $expectedTree) { throw 'The committed tree differs from the verified conflict resolution.' }
        $parents=(Invoke-Checked git @('-C',$worktree,'show','-s','--format=%P',$newHead)) -split ' '
        if ($parents.Count -ne 2 -or $parents[0] -cne $head -or $parents[1] -cne $baseSha) { throw 'Unexpected merge commit parents.' }
        Test-Cancellation
        Assert-IntegrationWorkspace $local $pr.headRefName $head $managedPath
        $currentIssue=Invoke-Checked gh @('api',"repos/$repo/issues/$n") | ConvertFrom-Json
        if (!(Test-IntegrationIssue $currentIssue $labels $n) -or (Test-Blocked $currentIssue $repo)) { return }
        $stage='merge conflict publication'
        Set-RunStage $stage
        $latest=Get-ConflictPR $pr.url
        if (!(Test-IntegrationPR $latest $pr $repo $n) -or $latest.baseRefOid -cnotin $baseSha,$common -or
            (Get-LiveBranchCommit $repo $base) -cne $baseSha -or
            (Get-LiveBranchCommit $repo $pr.headRefName) -cne $head) {
            throw 'PR identity or named branch changed during integration. Publication withheld.'
        }
        Assert-PushDestination $worktree $repo
        $headRef="refs/heads/$($pr.headRefName)"
        $baseRef="refs/heads/$base"
        $advertised=(Invoke-Checked git @('-C',$worktree,'ls-remote','--refs','origin',$baseRef,$headRef)) -split '\r?\n'
        if ($advertised.Count -ne 2 -or "$baseSha`t$baseRef" -cnotin $advertised -or "$head`t$headRef" -cnotin $advertised) {
            throw 'Git no longer advertises the verified base and head; publication withheld.'
        }
        Test-Cancellation
        # The explicit lease requires the verified old head. The parent check
        # above ensures this update can only fast-forward that exact commit.
        $null=Invoke-Checked git @('-C',$worktree,'push','--no-follow-tags',"--force-with-lease=${headRef}:$head",'origin',"${newHead}:$headRef")
        $remote=Invoke-Checked git @('-C',$worktree,'ls-remote','--heads','origin',"refs/heads/$($pr.headRefName)")
        if ($remote -cne "$newHead`t$headRef") { throw 'Updated PR head could not be confirmed.' }
        $published=$true
        $approval=Join-Path $locks "$key.approved"
        if (Test-Path -LiteralPath $approval) { Remove-Item -LiteralPath $approval }
        # GitHub may need a short interval to expose the pushed head. Do not
        # review the previously observed head if that update is still pending.
        $expected=[pscustomobject]@{number=$pr.number;baseRefName=$base;headRefOid=$newHead}
        $confirmed=$false
        for ($i=0;$i -lt 6;$i++) {
            $latest=Get-ConflictPR $pr.url
            if (Test-IntegrationPR $latest $expected $repo $n) { $confirmed=$true; break }
            if ($i -lt 5) { Start-Sleep -Seconds 1 }
        }
        if (!$confirmed) { throw 'GitHub did not confirm the published PR head.' }
        # If implementation was pending it must still run; a conflict-only
        # task must never silently discharge unrelated implementation work.
        $currentIssue=Get-Issue $n
        if (!(Test-IntegrationIssue $currentIssue $labels $n)) { return }
        if ($labels.implement -in $currentIssue.labels.name) { Set-IssueStatus $labels.implement '1D76DB' }
        else { Set-IssueStatus $labels.review '5319E7' }
        Remove-Item -LiteralPath $attemptPath -ErrorAction SilentlyContinue
        Set-Content -LiteralPath (Join-Path $runDir 'pipeline-next') 'review'
        Write-Host "Published branch integration to $($pr.url). Fresh review and CI remain required."
    } catch {
        Add-Content -LiteralPath $script:LogFile -Value "Merge conflict repair failed: $_"
        $currentIssue=Get-Issue $n
        # A user may have removed queue labels or closed the issue while the
        # conflict agent was working. Do not reverse that action on failure.
        if (!(Test-IntegrationIssue $currentIssue $labels $n)) { return }
        if ($published) {
            # Publication is not undone by a later status-update failure.
            Request-Human "Branch integration was published to $($pr.url), but workflow continuation could not be confirmed. Recheck the new head and CI."
        } else {
            Request-Human "Automatic branch integration stopped for $($pr.url). Existing work is preserved. Inspect the integration log and any retained worktree before retrying."
        }
    } finally {
        if ($prepared -and $published) { $null=Remove-WorktreeSafely $worktree }
        # An incomplete merge stays in its own run directory. Never auto-commit
        # or force-delete pending work in the general worker cleanup.
    }
}

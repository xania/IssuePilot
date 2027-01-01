# Deterministic, conservative CI group selection. No model or GitHub writes.
function Get-CiRegressionGroups {
    @('integration','implementation-base','merge-conflict','parallel-review','remaining')
}

function Get-CiRequestedLabels([string[]]$Labels) {
    @($Labels | Where-Object { $_ -clike 'ci:*' } | Sort-Object -CaseSensitive -Unique)
}

function Get-CiRegressionPlan([string[]]$ChangedPaths,[string[]]$Labels,[bool]$TrustedPullRequest) {
    $all=@(Get-CiRegressionGroups)
    $requested=@(Get-CiRequestedLabels $Labels)
    $valid=@('ci:targeted','ci:full-regression') + @($all | ForEach-Object {"ci:$_"})
    $full=[pscustomobject]@{groups=$all;labels=$requested;reason='full-default'}
    if (!$TrustedPullRequest -or !$requested.Count -or 'ci:full-regression' -cin $requested -or
        @($requested | Where-Object {$_ -cnotin $valid}).Count -or !$ChangedPaths.Count) {return $full}

    # The first version deliberately recognizes only well-understood isolated
    # test files and documentation. Unknown/shared/security/CI paths fail full.
    $dedicated=@{
        'tests/integration.ps1'='integration'
        'tests/implementation-base.ps1'='implementation-base'
        'tests/merge-conflict.ps1'='merge-conflict'
        'tests/parallel-review.ps1'='parallel-review'
    }
    $remaining=@(
        'tests/capacity.ps1','tests/coding-standards.ps1','tests/guarded-checkout.ps1',
        'tests/handoff-reconcile.ps1','tests/handoff.ps1','tests/hybrid-workflow.ps1',
        'tests/merge-conflict-queue.ps1','tests/native-utf8.ps1','tests/repository-verification.ps1',
        'tests/review-followups.ps1','tests/review-policy.ps1','tests/self-maintenance-finalization.ps1',
        'tests/self-maintenance.ps1','tests/submodule-provenance.ps1','tests/submodules.ps1',
        'tests/windows-sandbox.ps1','tests/worktree-cleanup.ps1','tests/knowledge.ps1','knowledge.ps1'
    )
    $minimum=@(foreach ($path in $ChangedPaths) {
        if ($path -cin @('README.md','LICENSE','LICENSE.md')) {continue}
        if ($dedicated.ContainsKey($path) -and $path -cin @($dedicated.Keys)) {$dedicated[$path];continue}
        if ($path -ceq 'error-triage.ps1') {'integration';'remaining';continue}
        if ($path -cin $remaining) {'remaining';continue}
        'unknown'
    })
    if ('unknown' -cin $minimum) {$full.reason='unknown-or-shared-path';return $full}
    $chosen=@($all | Where-Object {$_ -cin $minimum -or "ci:$_" -cin $requested})
    if (!$chosen.Count) {$chosen=@('syntax')}
    [pscustomobject]@{groups=$chosen;labels=$requested;reason='explicit-targeted-plus-minimum'}
}

# Policy for local, read-only reviews. No model calls here.
function Get-LocalReviewInstructions {
@'
Local review is static analysis only. Do not execute builds, tests, package restores,
network requests or commands that write files. No elevated requests.
Inspect only the changed files, relevant contracts and existing tests. Avoid recursive
directory listings, repeated reads and broad scans. Stop when you have enough evidence.
Report concrete defects as CHANGES_REQUESTED. Report missing runtime verification or
an unavailable dependency as HUMAN_REVIEW, with the exact manual check needed.
Never claim a test passed unless independently verified evidence was provided.
Return the required verdict and concise review; do not keep exploring to resolve an
infrastructure blocker.
'@
}
function Resolve-LocalReviewVerdict([AllowNull()][AllowEmptyString()][string]$Verdict) {
    switch -CaseSensitive ($Verdict) {
        'CHANGES_REQUESTED' { return 'CHANGES_REQUESTED' }
        'HUMAN_REVIEW' { return 'HUMAN_REVIEW' }
        # A static review alone cannot certify runtime acceptance tests.
        'APPROVED' { return 'HUMAN_REVIEW' }
        default { return 'INVALID' }
    }
}

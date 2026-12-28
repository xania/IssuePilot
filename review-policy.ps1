# Shared implementation and review policy. No model calls here.
function Get-CodingStandards {
@'
Coding standard: prefer function composition over introducing implicit or explicit dependencies.
Prefer independent functions with explicit inputs and return values:
1. Avoid coupling A directly to B: function a() { int i = ...; b(i); }
2. Prefer returning A's result and composing at the caller: function a() { int i = ...; return i; }; b(a());
3. Avoid injecting a service merely to pass along A's result: function a(service: IBService) { int i = ...; service.b(i); }
Keep A and B independent, reusable, individually testable and easy to chain. Use dependencies, orchestration and side effects when needed for the function's own responsibility, contract or invariant; this is not a blanket ban on calls or dependency injection. Apply to new or changed code within the issue scope, without unrelated refactoring. During review, flag concrete unnecessary coupling and suggest the smallest useful separation.
'@
}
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

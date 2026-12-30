# Shared implementation and review policy. No model calls here.
function Assert-CodingStandardFields($Object,[string[]] $Fields,[string] $Context) {
    if ($Object -isnot [System.Collections.IDictionary]) { throw "$Context must be an object." }
    foreach ($field in $Fields) {
        if ($field -cnotin @($Object.Keys)) { throw "$Context is missing required field '$field'." }
    }
    foreach ($field in $Object.Keys) {
        if ($field -cnotin $Fields) { throw "$Context has unknown field '$field'." }
    }
}

function Read-CodingStandards([string] $Path = (Join-Path $PSScriptRoot 'coding-standards.json')) {
    try {
        $document = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
        Assert-CodingStandardFields $document @('schemaVersion','rules') 'Coding standards'
        if (($document.schemaVersion -isnot [int] -and $document.schemaVersion -isnot [long]) -or $document.schemaVersion -ne 1) {
            throw 'schemaVersion must be the integer 1.'
        }
        if ($document.rules -isnot [array] -or !$document.rules.Count) { throw 'rules must be a nonempty array.' }
        $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $index = 0
        foreach ($rule in $document.rules) {
            $context = "Rule at index $index"
            Assert-CodingStandardFields $rule @('id','title','level','instructions','examples') $context
            if ($rule.id -isnot [string] -or $rule.id -cnotmatch '^[a-z][a-z0-9-]*$') { throw "$context has an invalid id; use lowercase letters, digits and hyphens." }
            if (!$ids.Add($rule.id)) { throw "Duplicate rule id '$($rule.id)'." }
            $context = "Rule '$($rule.id)'"
            if ($rule.title -isnot [string] -or !$rule.title.Trim() -or $rule.title -match '[\r\n]') { throw "$context title must be a nonempty single-line string." }
            if ($rule.level -isnot [string] -or $rule.level -cne 'hard') { throw "$context level must be 'hard'; preferences are not allowed." }
            if ($rule.instructions -isnot [array] -or !$rule.instructions.Count) { throw "$context instructions must be a nonempty array of strings." }
            foreach ($instruction in $rule.instructions) {
                if ($instruction -isnot [string] -or !$instruction.Trim()) { throw "$context contains an empty or non-string instruction." }
            }
            if ($rule.examples -isnot [array]) { throw "$context examples must be an array (empty is allowed)." }
            foreach ($example in $rule.examples) {
                Assert-CodingStandardFields $example @('label','code') "$context example"
                foreach ($field in 'label','code') {
                    if ($example[$field] -isnot [string] -or !$example[$field].Trim()) { throw "$context example '$field' must be a nonempty string." }
                }
            }
            $index++
        }
        return ,$document.rules
    } catch {
        throw "Invalid coding standards file '${Path}': $($_.Exception.Message)"
    }
}

function Format-CodingStandard($Rule) {
    $header = "Coding standard [$($Rule.id), $($Rule.level)]: $($Rule.title)"
    $lines = @($header)
    $lines += $Rule.instructions
    foreach ($example in $Rule.examples) {
        $lines += "$($example.label): $($example.code)"
    }
    return ($lines -join [Environment]::NewLine)
}

function Get-CodingStandards([string] $Path = (Join-Path $PSScriptRoot 'coding-standards.json')) {
    $envelope = @'
MANDATORY CODING AND REVIEW RULES: every rule below is hard.
Apply each rule to new or changed code within its defined scope; do not waive a rule or refactor unrelated existing code. If the implementation cannot comply, stop and return REVIEW on the first line (not NEEDS_CLOUD or COMPLETE), explaining the rule, the reason, alternatives considered and the specific decision that needs explicit human approval. A cloud model, additional dependencies or additional synchronization must not be used as a workaround.
For review, a confirmed hard-rule violation or an unavoidable unapproved exception requires HUMAN_REVIEW, identifying the rule ID, concrete evidence and required human decision. Independent paid validation may assess whether a preliminary finding is genuinely a violation, but must never grant an exception or return APPROVED for a confirmed, unapproved violation. Use CHANGES_REQUESTED for ordinary actionable defects that do not violate these hard rules. Only an explicit decision by the issue owner approving the specific exception allows work to continue within that exception's scope.
'@
    $blocks = foreach ($rule in (Read-CodingStandards $Path)) { Format-CodingStandard $rule }
    return ((@($envelope) + @($blocks)) -join ([Environment]::NewLine + [Environment]::NewLine))
}

function Get-LocalReviewInstructions {
@'
Local review is static analysis only. Do not execute builds, tests, package restores,
network requests or commands that write files. No elevated requests.
Inspect only the changed files, relevant contracts and existing tests. Avoid recursive
directory listings, repeated reads and broad scans. Stop when you have enough evidence.
Report ordinary actionable defects as CHANGES_REQUESTED. Report confirmed hard-rule violations,
unapproved exceptions, missing runtime verification or an unavailable dependency as HUMAN_REVIEW,
with the exact human decision or manual check needed.
Pending GitHub CI alone is not missing implementation evidence or a review defect.
The dispatcher separately verifies required and all CI on the exact head before merge.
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

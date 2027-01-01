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
            if ($rule.level -isnot [string] -or $rule.level -cnotin 'hard','advisory') { throw "$context level must be 'hard' or 'advisory'; preferences are not allowed." }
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
MANDATORY CODING AND REVIEW RULES: rules marked hard are mandatory; rules marked advisory are nonblocking guidance.
Apply each hard rule to new or changed code within its defined scope; do not waive a rule or refactor unrelated existing code. If the implementation cannot comply, stop and return REVIEW on the first line (not NEEDS_CLOUD or COMPLETE), explaining the rule, the reason, alternatives considered and the specific decision that needs explicit human approval. A cloud model, additional dependencies or additional synchronization must not be used as a workaround.
For review, a confirmed hard-rule violation or an unavoidable unapproved exception requires HUMAN_REVIEW, identifying the rule ID, concrete evidence and required human decision. Independent paid validation may assess whether a preliminary finding is genuinely a violation, but must never grant an exception or return APPROVED for a confirmed, unapproved violation. Use CHANGES_REQUESTED for ordinary actionable defects that do not violate these hard rules. Only an explicit decision by the issue owner approving the specific exception allows work to continue within that exception's scope.
Advisory metrics and heuristics are not hard rules. Consider measured evidence and alternatives once; if no better design is feasible, include the rationale in the local handover. Missing or elevated advisory metrics alone never justify REVIEW, HUMAN_REVIEW, CHANGES_REQUESTED, NEEDS_CLOUD, additional model calls, retries or a blocked merge. Do not invent measurements. Review independently identified concrete defects using the ordinary verdict rules.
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

# A machine-readable optional follow-up section never changes the independent
# reviewer's blocking verdict. Ordinary correction prose excludes this data.
function Get-ReviewFollowupInstructions {
@'
Blocking: actual functional defects, security/privacy risks, critical findings, failed acceptance, hard-rule violations or missing required evidence must still use CHANGES_REQUESTED or HUMAN_REVIEW as appropriate. APPROVED is permitted only when those are absent. Optional concrete maintainability, composition, naming, documentation or test-clarity improvements that do not affect correctness or safety are nonblocking. Pure suggestions need no issue.
Keep nonblocking findings out of the blocking correction prose. Optionally append one final line FOLLOW_UPS_JSON: followed by a JSON array (at most 10 objects), each with exactly code, location and message string fields. Allowed codes: MAINTAINABILITY, COMPOSITION, NAMING, DOCUMENTATION, TEST_CLARITY. Location is a repository-relative source path, and message is a short public-safe description (max 180 ASCII characters, no code, credentials, private data, URLs or commands). Do not include blocking findings in this array; use the appropriate blocking verdict and explanation instead. The dispatcher may create separate low-priority follow-ups; no agent may create them directly.
'@
}
function ConvertFrom-IndependentReviewReport([string]$Text) {
    if (!$Text -or $Text.Length -gt 24000) { throw 'Invalid independent review report size.' }
    $lines=@($Text -split '\r?\n')
    $verdict=$lines[0]
    if ($verdict -cnotin 'APPROVED','CHANGES_REQUESTED','HUMAN_REVIEW') { throw 'Invalid independent review verdict.' }
    $markers=@(for($i=1;$i -lt $lines.Count;$i++){if($lines[$i].TrimStart() -match '^FOLLOW_UPS_JSON'){ $i }})
    $warnings=@()
    if ($markers.Count) {
        if ($markers.Count -ne 1) { throw 'Malformed independent review follow-up section.' }
        $match=[regex]::Match($lines[$markers[0]],'^FOLLOW_UPS_JSON: (.+)$')
        if (!$match.Success -or @($lines | Select-Object -Skip ($markers[0]+1) | Where-Object {$_.Trim()}).Count) { throw 'Malformed independent review follow-up section.' }
        $payload=$match.Groups[1].Value
        if ($payload.Length -gt 5000) {throw 'Review follow-up section exceeds bound.'}
        $document=[System.Text.Json.JsonDocument]::Parse($payload)
        try {
            $root=$document.RootElement
            if ($root.ValueKind -ne 'Array' -or $root.GetArrayLength() -gt 10) {throw 'Review follow-ups must be a bounded array.'}
            $warnings=@(foreach($entry in $root.EnumerateArray()){
                if($entry.ValueKind -ne 'Object' -or @($entry.EnumerateObject()).Count -ne 3){throw 'Invalid follow-up shape.'}
                $code=$entry.GetProperty('code').GetString();$location=$entry.GetProperty('location').GetString();$message=$entry.GetProperty('message').GetString()
                if($code -cnotin 'MAINTAINABILITY','COMPOSITION','NAMING','DOCUMENTATION','TEST_CLARITY' -or
                    $location -cnotmatch '^[A-Za-z0-9_. /-]{1,160}\z' -or $location.StartsWith('/') -or $location -match '(^|/)\.{1,2}(/|$)' -or
                    $location -match '(^|/)\.git(/|$)' -or $message -cnotmatch '^[A-Za-z0-9 .,()\x27-]{1,180}\z' -or !$message.Trim()){
                    throw 'Unsafe or blocking follow-up category.'
                }
                [pscustomobject]@{code=$code;location=$location;message=$message}
            })
        } finally {$document.Dispose()}
        $lines=@($lines | Select-Object -First $markers[0])
    }
    $body=($lines | Select-Object -Skip 1 | Where-Object {$_.TrimStart() -notmatch '^CI_GROUPS_JSON'}) -join [Environment]::NewLine
    return [pscustomobject]@{verdict=$verdict;body=$body.Trim();warnings=$warnings}
}

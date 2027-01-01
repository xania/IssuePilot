# Validate arbitrary data edits without invoking GitHub or an AI model.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../review-policy.ps1')
$source=Join-Path $PSScriptRoot '..'
$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
$root=(New-Item -ItemType Directory -Path (Join-Path $temp ('issuepilot-standards-test-'+[guid]::NewGuid().ToString('N')))).FullName
$fixture=Join-Path $root 'fixture.json'
function New-TestRule([string] $Id='first-rule') {
    return @{id=$Id;title="Test title for $Id";level='hard';instructions=@('Example instruction');examples=@(@{label='Example';code='f(x)'})}
}
function Write-TestDocument($Document) {
    $Document|ConvertTo-Json -Depth 8|Set-Content -LiteralPath $fixture -Encoding utf8
}
function Assert-Invalid($Document,[string] $Reason) {
    Write-TestDocument $Document
    $message=''
    try { $null=Get-CodingStandards $fixture } catch { $message=$_.Exception.Message }
    if ($message -notmatch 'Invalid coding standards file' -or $message -notmatch [regex]::Escape($Reason)) {
        throw "Invalid fixture did not report '$Reason': $message"
    }
}
try {
    $defaults=Read-CodingStandards
    if ($defaults.Count -lt 1) { throw 'No default coding rules' }
    & (Join-Path $source 'validate-coding-standards.ps1')
    $a=New-TestRule 'first-rule'
    $doc=@{schemaVersion=1;rules=@($a)}
    Write-TestDocument $doc
    $initial=Get-CodingStandards $fixture
    if ($initial -notmatch 'Example: f\(x\)') { throw 'Example data not rendered' }
    # Editing wording and appending another rule must require only schema validation.
    $a.instructions=@('Reworded instruction', 'Additional instruction')
    $b=New-TestRule 'new-rule'; $b.level='advisory'; $b.examples=@()
    $doc.rules=@($a,$b)
    Write-TestDocument $doc
    $rendered=Get-CodingStandards $fixture
    $rules=Read-CodingStandards $fixture
    if ($rules.Count -ne 2 -or $rendered -ceq $initial -or $rendered -notmatch 'Reworded instruction' -or @([regex]::Matches($rendered,'MANDATORY CODING AND REVIEW RULES')).Count -ne 1) { throw 'Data edit/addition or mandatory envelope not rendered exactly once' }
    if ($rendered.IndexOf('[first-rule, hard]') -ge $rendered.IndexOf('[new-rule, advisory]')) { throw 'Rule order changed' }
    foreach ($rule in $rules) {
        if (@([regex]::Matches($rendered, [regex]::Escape((Format-CodingStandard $rule)))).Count -ne 1) { throw "Rule $($rule.id) not rendered exactly once" }
    }
    & (Join-Path $source 'validate-coding-standards.ps1') -Path $fixture
    Assert-Invalid @{schemaVersion='1';rules=@((New-TestRule))} 'schemaVersion'
    Assert-Invalid @{schemaVersion=1;rules=@()} 'nonempty array'
    Assert-Invalid @{schemaVersion=1;rules=(New-TestRule)} 'nonempty array'
    Assert-Invalid @{schemaVersion=1;rules=@((New-TestRule),(New-TestRule))} 'Duplicate rule id'
    $rule=New-TestRule; $rule.Remove('title')
    Assert-Invalid @{schemaVersion=1;rules=@($rule)} "required field 'title'"
    $rule=New-TestRule; $rule.title=' '
    Assert-Invalid @{schemaVersion=1;rules=@($rule)} 'title must be'
    $rule=New-TestRule; $rule.id='BAD ID'
    Assert-Invalid @{schemaVersion=1;rules=@($rule)} 'invalid id'
    $rule=New-TestRule; $rule.level='warning'
    Assert-Invalid @{schemaVersion=1;rules=@($rule)} 'level must be'
    $rule=New-TestRule; $rule.level='preference'
    Assert-Invalid @{schemaVersion=1;rules=@($rule)} 'preferences are not allowed'
    $rule=New-TestRule; $rule.instructions='not an array'
    Assert-Invalid @{schemaVersion=1;rules=@($rule)} 'instructions must be'
    $rule=New-TestRule; $rule.instructions=@(' ')
    Assert-Invalid @{schemaVersion=1;rules=@($rule)} 'empty or non-string instruction'
    $rule=New-TestRule; $rule.instructions=@(42)
    Assert-Invalid @{schemaVersion=1;rules=@($rule)} 'empty or non-string instruction'
    $rule=New-TestRule; $rule.examples='not an array'
    Assert-Invalid @{schemaVersion=1;rules=@($rule)} 'examples must be'
    $rule=New-TestRule; $rule.examples=@(@{label='ok';code=' '})
    Assert-Invalid @{schemaVersion=1;rules=@($rule)} "example 'code'"
    $rule=New-TestRule; $rule.unknown='typo'
    Assert-Invalid @{schemaVersion=1;rules=@($rule)} "unknown field 'unknown'"
    '{ invalid json'|Set-Content -LiteralPath $fixture
    $message='';try {$null=Get-CodingStandards $fixture} catch {$message=$_.Exception.Message}
    if ($message -notmatch 'Invalid coding standards file') {throw 'Malformed JSON not rejected'}
    # A deliberately incomplete isolated launcher cannot read config/common.ps1 or
    # invoke any agent. Invalid coding data must fail before reaching either.
    foreach ($name in 'implement.ps1','worker.ps1','review-policy.ps1') {Copy-Item -LiteralPath (Join-Path $source $name) -Destination (Join-Path $root $name)}
    Copy-Item -LiteralPath $fixture -Destination (Join-Path $root 'coding-standards.json')
    foreach ($launcher in 'implement.ps1','worker.ps1') {
        $message=''
        try { & (Join-Path $root $launcher) } catch { $message=$_.Exception.Message }
        if ($message -notmatch 'Invalid coding standards file') {throw "$launcher did not fail before work: $message"}
    }
    'PASS: JSON data edits, additional rules, stable render ordering, malformed/type/duplicate/empty/missing validation, early launch rejection'
} finally {
    $resolved=[IO.Path]::GetFullPath($root)
    if ($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and ([IO.Path]::GetFileName($resolved) -match '^issuepilot-standards-test-[a-f0-9]{32}$')) {Remove-Item -LiteralPath $resolved -Recurse -Force}
}

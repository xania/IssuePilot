$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../review-policy.ps1')
. (Join-Path $PSScriptRoot '../workspace.ps1')
$standards=Get-CodingStandards
foreach ($heading in 'Coding standard: prefer function composition over introducing implicit or explicit dependencies.', 'Coding standard: prefer avoiding shared mutable state over synchronizing access to it.') {
    if (@([regex]::Matches($standards, [regex]::Escape($heading))).Count -ne 1) { throw "Missing or duplicated shared policy: $heading" }
}
if ($standards -notmatch 'HARD RULE: do not introduce global mutable state or mutable state accessed by multiple consumers without explicit human approval' -or $standards -notmatch 'return REVIEW on the first line \(not NEEDS_CLOUD or COMPLETE\)' -or $standards -notmatch 'return CHANGES_REQUESTED.*HUMAN_REVIEW') { throw 'Shared-state human escalation policy missing' }
foreach ($case in @(
    @('', 'INVALID'), @('COMPLETE', 'INVALID'), @('approved', 'INVALID'),
    @('CHANGES_REQUESTED', 'CHANGES_REQUESTED'),
    @('HUMAN_REVIEW', 'HUMAN_REVIEW'), @('APPROVED', 'HUMAN_REVIEW')
)) {
    if ((Resolve-LocalReviewVerdict $case[0]) -cne $case[1]) { throw "Unexpected local review verdict: $($case[0])" }
}
$prompt = Get-LocalReviewInstructions
if ($prompt -notmatch 'Do not execute builds, tests, package restores' -or $prompt -notmatch 'HUMAN_REVIEW') { throw 'Missing local review constraints' }
'PASS: local verdict validation and verification gate'

# Exercise the real worker review function with mocked GitHub, git and agent calls.
$worker = Join-Path $PSScriptRoot '../worker.ps1'
$tokenList = $null; $parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($worker,[ref]$tokenList,[ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors | Out-String) }
$def = $ast.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Review'},$true)
if (!$def) { throw 'Invoke-Review function missing' }
. ([scriptblock]::Create($def.Extent.Text))
$root = Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-review-policy-' + [guid]::NewGuid().ToString('N'))
$root = (New-Item -ItemType Directory -Path $root).FullName
function Test-Cancellation {}
function Test-UsagePauseError($ErrorRecord) { return $false }
function Set-ClosedPRStatus($Pull) { throw 'Unexpected closed PR' }
function Request-Human($Message) { $script:status = 'human-review'; $script:reason = $Message }
function Set-IssueStatus($Label,$Color) { $script:status = $Label }
function Invoke-Checked($File,$Arguments) {
    if ($File -eq 'git') {
        if ('merge-base' -in $Arguments) { return 'base-sha' }
        if ('--name-status' -in $Arguments) { return 'M src/File.cs' }
        if ('worktree' -in $Arguments -and 'remove' -in $Arguments -and $script:failCleanup) { throw 'Mock git worktree remove error' }
        return
    }
    if ($File -eq 'gh' -and 'view' -in $Arguments) { return '{"headRefOid":"head-sha","state":"OPEN","number":1,"url":"https://example.invalid/pr/1"}' }
    if ($File -eq 'gh' -and 'comment' -in $Arguments) {
        $script:posted = Get-Content -LiteralPath $Arguments[-1] -Raw
        return
    }
    throw 'Unexpected mocked operation'
}
function Invoke-Codex($Settings,$PromptText,$Sandbox,$OutputFile) {
    if (@([regex]::Matches($PromptText, [regex]::Escape((Get-CodingStandards)))).Count -ne 1) { throw 'Shared coding standard missing or duplicated in review prompt' }
    if ($Sandbox -ne 'read-only') { throw 'Review sandbox changed' }
    if ($selectedProvider -eq 'Ollama' -and $PromptText -notmatch 'Do not execute builds, tests, package restores') { throw 'Local prompt missing constraints' }
    if ($script:case -eq 'TIMEOUT') { throw [TimeoutException]::new('Mock timeout') }
    if ($script:case -eq 'FAIL') { throw 'Actual review failed' }
    if ($script:case -eq 'MISSING') { return }
    [IO.File]::WriteAllText($OutputFile,$script:case)
}
$pr = @{number=1;url='https://example.invalid/pr/1';headRefOid='head-sha';baseRefName='main'}
$n = 36
$issue = @{title='Fixture';body='Tests required'}
$cfg = @{codex=@{review=@{}}}
$labels = @{human='human-review';approved='agent-approved';changes='changes-requested'}
$local=$root
$locks=$root
$key='fixture'
$cancel=Join-Path $root 'cancel'
$script:LogFile=Join-Path $root 'run.log'
try {
    $script:failCleanup=$false
    foreach ($c in @(
        @{provider='Ollama';response='MISSING';expected='human-review'},
        @{provider='Ollama';response='TIMEOUT';expected='human-review'},
        @{provider='Ollama';response='COMPLETE';expected='human-review'},
        @{provider='Ollama';response='CHANGES_REQUESTED';expected='changes-requested'},
        @{provider='Ollama';response='APPROVED';expected='human-review'},
        @{provider='Codex';response='APPROVED';expected='agent-approved'}
    )) {
        $selectedProvider=$c.provider; $script:case=$c.response
        $runDir=Join-Path $root ([guid]::NewGuid().ToString('N'))
        $null=New-Item -ItemType Directory -Path $runDir
        $script:status='';$script:reason='';$script:posted=''
        Invoke-Review
        if ($script:status -ne $c.expected) { throw "Wrong review disposition for $($c.provider) / $($c.response): $script:status" }
        if ($c.provider -eq 'Ollama' -and $c.response -eq 'APPROVED' -and $script:posted -notmatch '^HUMAN_REVIEW') { throw 'Unverified results were published as approved' }
        if ($c.response -in 'MISSING','TIMEOUT','COMPLETE' -and $script:reason -notmatch 'Existing draft') { throw 'Existing draft not preserved in human-review reason' }
    }
    $script:failCleanup=$true
    $selectedProvider='Codex'; $script:case='APPROVED'; $script:status=''
    $runDir=Join-Path $root ([guid]::NewGuid().ToString('N')); $null=New-Item -ItemType Directory -Path $runDir
    Invoke-Review
    if ($script:status -ne 'agent-approved') { throw 'Successful review outcome lost during cleanup' }
    $script:case='FAIL'; $script:status=''
    $runDir=Join-Path $root ([guid]::NewGuid().ToString('N')); $null=New-Item -ItemType Directory -Path $runDir
    $message=''; try { Invoke-Review } catch { $message=$_.Exception.Message }
    if ($message -ne 'Actual review failed') { throw "Cleanup masked genuine review failure: $message" }
    'PASS: real review function, six mocked dispositions, cleanup outcome isolation, sandbox retained'
} finally {
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    $resolved=[IO.Path]::GetFullPath($root)
    if ($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and ([IO.Path]::GetFileName($resolved) -match '^issuepilot-review-policy-[a-f0-9]{32}$')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}

# Deterministic phase selection checks; no model, credentials or GitHub calls.
$ErrorActionPreference='Stop'
$dir=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-phase-test-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory $dir
$ConfigPath=Join-Path $dir 'config.json'
$testCfg=Get-Content "$PSScriptRoot/../implement.example.json" -Raw | ConvertFrom-Json
if($testCfg.provider -cne 'Codex'){throw 'New default is not Codex'}
$testCfg.cloneRoot="$dir/clones";$testCfg.stateDirectory="$dir/state"
$testCfg.codex.implementation.model='fixture-implementation'
$testCfg.codex.review.model='fixture-review'
$testCfg.codex.fallback.model='fixture-fallback'
$testCfg.codex.triage=[pscustomobject]@{model='fixture-triage';reasoningEffort='low'}
$testCfg.ollamaModel='fixture-local-implementation:27b'
$testCfg.ollamaMergeConflictModel='fixture-local-conflict:4b'
$testCfg | ConvertTo-Json -Depth 9 | Set-Content -LiteralPath $ConfigPath
. "$PSScriptRoot/../common.ps1"
. "$PSScriptRoot/../cloud-fallback.ps1"
. "$PSScriptRoot/../error-triage.ps1"
function Assert-True($Condition,[string]$Message) { if (!$Condition) { throw $Message } }
function Test-Args($Settings,[string]$Provider,[string]$ExpectedModel,[string]$Sandbox) {
    $selectedProvider=$Provider
    $arguments=Get-AgentArguments $Settings $Sandbox 'report' 'worktree'
    $idx=[array]::IndexOf($arguments,'--model')
    Assert-True ($idx -ge 0 -and $arguments[$idx+1] -ceq $ExpectedModel) "Wrong model: expected $ExpectedModel"
    Assert-True (($Provider -eq 'Ollama') -eq ('--oss' -in $arguments)) 'Wrong provider'
    Assert-True ($arguments[[array]::IndexOf($arguments,'--sandbox')+1] -ceq $Sandbox -and $arguments[1] -ceq 'never') 'Permissions changed'
    return ,$arguments
}
try {
    Assert-True ($selectedProvider -ceq 'Codex') 'Default implementation provider changed'
    $null=Test-Args $cfg.codex.implementation 'Codex' 'fixture-implementation' 'workspace-write'
    $null=Test-Args $cfg.codex.review 'Codex' 'fixture-review' 'read-only'
    $null=Test-Args $cfg.codex.fallback 'Codex' 'fixture-fallback' 'workspace-write'
    $triageArgs=Test-Args $triageSettings 'Codex' 'fixture-triage' 'read-only'
    Assert-True ('model_reasoning_effort="low"' -cin $triageArgs) 'Error triage reasoning effort not independent'
    $null=Test-Args $cfg.codex.implementation 'Ollama' 'fixture-local-implementation:27b' 'workspace-write'
    Assert-True ($mergeConflictModel -ceq 'fixture-local-conflict:4b') 'Conflict model not independent'

    # Legacy absent/null config retains old review/implementation settings.
    $legacy=Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    $legacy.codex.PSObject.Properties.Remove('triage')
    $legacy.PSObject.Properties.Remove('ollamaMergeConflictModel')
    Assert-True ((Get-ConfiguredTriageSettings $legacy).model -ceq 'fixture-review') 'Legacy triage settings changed'
    Assert-True ((Get-ConfiguredMergeConflictModel $legacy $legacy.ollamaModel) -ceq $legacy.ollamaModel) 'Legacy conflict settings changed'
    $legacy.codex | Add-Member -NotePropertyName triage -NotePropertyValue $null
    $legacy | Add-Member -NotePropertyName ollamaMergeConflictModel -NotePropertyValue $null
    Assert-True ((Get-ConfiguredTriageSettings $legacy).model -ceq 'fixture-review') 'Null triage settings changed'
    Assert-True ((Get-ConfiguredMergeConflictModel $legacy $legacy.ollamaModel) -ceq $legacy.ollamaModel) 'Null conflict settings changed'
    $legacy.codex.triage=[pscustomobject]@{model=$null}
    $resolved=Get-ConfiguredTriageSettings $legacy
    Assert-True ($null -eq $resolved.model -and $resolved.reasoningEffort -ceq $legacy.codex.review.reasoningEffort) 'Partial triage settings do not inherit, or null does not use CLI default'

    foreach($bad in 'cloud:cloud','model-cloud','',42,@{name='model'}) {
        $legacy.ollamaMergeConflictModel=$bad
        $rejected=$false
        try {$null=Get-ConfiguredMergeConflictModel $legacy $legacy.ollamaModel}catch{$rejected=$true}
        Assert-True $rejected 'Invalid/cloud conflict model accepted'
    }
    foreach($bad in 'not-an-object',42,([pscustomobject]@{model=42}),([pscustomobject]@{reasoningEffort=''})) {
        $legacy.codex.triage=$bad
        $rejected=$false
        try {$null=Get-ConfiguredTriageSettings $legacy}catch{$rejected=$true}
        Assert-True $rejected 'Invalid triage config accepted'
    }

    # Exercise the real triage and paid-agent paths with deterministic stubs.
    # No network or AI calls; the actual invocation settings are asserted.
    $repo='fixture/project';$n=1;$key=Get-Key $repo $n
    $runDir=$dir;$branch='readypilot/issue-1';$script:LogFile="$dir/fixture.log"
    $issue=[pscustomobject]@{title='test';body='fixture';state='OPEN';labels=@([pscustomobject]@{name=$labels.error})}
    $script:disposition='';$script:calls=0;$script:triageCorrect=$false
    function Test-Cancellation {}
    function Set-RunStage($Stage) {}
    function Get-BlockingUsagePause {return $null}
    function Read-HybridRecord($Kind) {return $null}
    function Write-HybridRecord($Kind,$Record) {}
    function Get-ErrorDiagnostic {return 'Fixture failure.'}
    function Sync-Repository {return $dir}
    function Get-OpenPR($Name,$Number) {return $null}
    function Get-Issue($Number) {return $issue}
    function Request-Human($Reason) {$script:disposition=$labels.human}
    function Remove-WorktreeSafely($Tree) {return $true}
    function Invoke-Checked($File,$Arguments) {
        if($File -eq 'gh' -and $Arguments[0] -eq 'repo') {return 'main'}
        if($File -eq 'git') {
            if('for-each-ref' -in $Arguments) {return ('a'*40)}
            return ''
        }
        throw 'Unexpected command'
    }
    function Invoke-Codex($Settings,$PromptText,$Sandbox,$OutputFile) {
        $script:calls++
        if($selectedProvider -cne 'Codex' -or $Sandbox -cne 'read-only'){throw 'Triage not cloud/read-only'}
        $null=Test-Args $Settings $selectedProvider 'fixture-triage' $Sandbox
        $script:triageCorrect=$true
        'HUMAN_REVIEW','Fixture human decision.' | Set-Content -LiteralPath $OutputFile
    }
    $selectedProvider='Ollama'
    Invoke-ErrorTriage
    Assert-True ($script:calls -eq 1 -and $script:triageCorrect -and $script:disposition -eq $labels.human -and $selectedProvider -eq 'Ollama') 'Triage model not independent, or phase leaked provider'

    # The entry point must reject an unsafe model before a scan, not merely fail later.
    $legacy.codex.triage=$null
    $legacy.ollamaMergeConflictModel='bad:cloud'
    $legacy | ConvertTo-Json -Depth 9 | Set-Content -LiteralPath $ConfigPath
    function gh {throw 'Unexpected GitHub call'}
    $message=''
    try {& "$PSScriptRoot/../implement.ps1" -ConfigPath $ConfigPath -Repo fixture/project -DryRun}catch{$message=$_.Exception.Message}
    Assert-True ($message -match 'ollamaMergeConflictModel') "Entry point did not reject cloud conflict model: $message"
    'PASS: independent cloud implementation/review/triage/fallback and local model routes, old/null config, triage invocation, invalid config before scan'
} finally {
    # Only delete this test's newly created temporary fixture.
    $resolved=[IO.Path]::GetFullPath($dir)
    if ([IO.Path]::GetFileName($resolved) -match '^issuepilot-phase-test-[0-9a-f]{32}$' -and (Resolve-Path -LiteralPath $resolved).Path -ceq $resolved) {Remove-Item -LiteralPath $resolved -Recurse -Force}
}

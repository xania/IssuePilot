# Cross-provider fallback is selected by the dispatcher from the owner's local configuration.
function Test-UnresolvedLocalVerificationFailure([string] $Jsonl) {
    if (!(Test-Path -LiteralPath $Jsonl)) { return $false }
    $verifications = @{}
    foreach ($line in Get-Content -LiteralPath $Jsonl) {
        try { $event = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if (!$event.PSObject.Properties['type'] -or $event.type -ne 'item.completed' -or !$event.PSObject.Properties['item']) { continue }
        $item=$event.item
        if (!$item.PSObject.Properties['type'] -or $item.type -ne 'command_execution' -or !$item.PSObject.Properties['command'] -or !$item.PSObject.Properties['exit_code']) { continue }
        $command=[string]$item.command
        # Track test/build/restore command families separately; a successful retry clears its family.
        $family=if ($command -match '(?i)\bdotnet\s+test\b') {'dotnet-test'}
            elseif ($command -match '(?i)\bdotnet\s+build\b') {'dotnet-build'}
            elseif ($command -match '(?i)\bdotnet\s+restore\b') {'dotnet-restore'}
            elseif ($command -match '(?i)\b(?:npm|pnpm|yarn|bun)\s+(?:run\s+)?test\b') {'js-test'}
            elseif ($command -match '(?i)\b(?:pytest|go\s+test|cargo\s+test|mvn\s+test|gradle\s+test)\b') {$Matches[0].ToLowerInvariant()}
        if ($family) { $verifications[$family]=($item.exit_code -eq 0) }
    }
    return ($verifications.Values -contains $false)
}

# Only the terminal report and actual failed command/error events are evidence.
# Do not inspect analysis text, successful tool output, or arbitrary prompts.
function Get-ImplementationFallbackReason([string] $Report, [string] $Failure) {
    $lines = @(if ($Report -and (Test-Path -LiteralPath $Report)) { Get-Content -LiteralPath $Report })
    $verdict = if ($lines.Count) { [string]$lines[0] } else { '' }
    if ($verdict -ceq 'REVIEW') { return 'human-decision' }
    $evidence = @($Failure) + $lines
    $jsonl = if ($Report) { "$Report.jsonl" }
    if ($jsonl -and (Test-Path -LiteralPath $jsonl)) {
        foreach ($line in Get-Content -LiteralPath $jsonl) {
            try { $event = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            if (!$event.PSObject.Properties['type']) { continue }
            if ($event.type -in 'error','turn.failed' -and $event.PSObject.Properties['message']) { $evidence += [string]$event.message }
            if ($event.type -eq 'turn.failed' -and $event.PSObject.Properties['error'] -and $event.error -and $event.error.PSObject.Properties['message']) { $evidence += [string]$event.error.message }
            if ($event.type -eq 'item.completed' -and $event.PSObject.Properties['item'] -and $event.item) {
                $item = $event.item
                if ($item.PSObject.Properties['type'] -and $item.type -eq 'command_execution' -and $item.PSObject.Properties['exit_code'] -and $null -ne $item.exit_code -and $item.exit_code -ne 0 -and $item.PSObject.Properties['aggregated_output']) { $evidence += [string]$item.aggregated_output }
            }
        }
    }
    $diagnostic = $evidence -join "`n"
    if ($verdict -ceq 'INFRASTRUCTURE' -or $diagnostic -match '(?i)\b(?:CreateProcessSecurityEnvironment|CreateProcessAsUserW|CreateProcessWithLogonW|0x800706D9|1101753|NU1301|ENETUNREACH|ECONNREFUSED|ETIMEDOUT)\b|access (?:is )?denied|permission denied|sandbox (?:failed|is read-only|.*(?:preflight|probe).*(?:failed|denied))|cannot change sandbox permissions on resume|unsupported noninteractive approval|unable to load the service index|authentication (?:failed|required)|not logged in|command not found|is not recognized as the name of a cmdlet|pending (?:GitHub )?(?:publication|CI)|(?:GitHub )?CI .* (?:outstanding|not yet run)|publication.*dispatcher responsibility') { return 'infrastructure-or-verification' }
    if ($verdict -ceq 'NEEDS_CLOUD' -or $verdict -ceq 'CODE_FAILURE') { return 'substantive-code-failure' }
    if ($verdict -ceq 'COMPLETE' -and $jsonl -and (Test-UnresolvedLocalVerificationFailure $jsonl)) { return 'substantive-code-failure' }
    return 'unknown-incomplete'
}

function Write-ImplementationAttemptMetric([string] $Report, [string] $Model, [string] $Reason) {
    $inputTokens = $cachedTokens = $outputTokens = 0L
    $turns = 0
    if ($Report -and (Test-Path -LiteralPath "$Report.jsonl")) {
        foreach ($line in Get-Content -LiteralPath "$Report.jsonl") {
            try { $event = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            if (!$event.PSObject.Properties['type'] -or $event.type -ne 'turn.completed' -or !$event.PSObject.Properties['usage'] -or !$event.usage) { continue }
            $usage = $event.usage
            if ($usage.PSObject.Properties['input_tokens']) { $inputTokens += [long]$usage.input_tokens }
            if ($usage.PSObject.Properties['cached_input_tokens']) { $cachedTokens += [long]$usage.cached_input_tokens }
            if ($usage.PSObject.Properties['output_tokens']) { $outputTokens += [long]$usage.output_tokens }
            $turns++
        }
    }
    $record = @{phase='implementation';model=$Model;reason=$Reason;turns=$turns;input_tokens=$null;cached_input_tokens=$null;output_tokens=$null}
    if ($turns) { $record.input_tokens=$inputTokens; $record.cached_input_tokens=$cachedTokens; $record.output_tokens=$outputTokens }
    Add-Content -LiteralPath $script:LogFile -Value ('Implementation attempt ' + ($record | ConvertTo-Json -Compress))
}
function Invoke-PaidAgent($Settings,$Prompt,$Sandbox,[string]$Prefix,[string]$StageName) {
    $selectedProvider='Codex'
    $stage=$StageName
    $quotaRetries=0
    $lastNotice=''
    while ($true) {
        Test-Cancellation
        $pause=Get-BlockingUsagePause
        if ($pause) {
            $notice="Codex paused until $([DateTimeOffset]::FromUnixTimeSeconds($pause.resumeAt).ToLocalTime().ToString('f')); no AI calls while waiting."
            if ($notice -ne $lastNotice) { Write-Host $notice; $lastNotice=$notice }
            Set-RunStage 'waiting for Codex quota'
            Start-Sleep -Seconds 2
            continue
        }
        $report=Join-Path $runDir "$Prefix-$quotaRetries.txt"
        try {
            Write-Host "Running $StageName for issue #$n with explicitly enabled Codex."
            Invoke-Codex -Settings $Settings -PromptText $Prompt -Sandbox $Sandbox -OutputFile $report
            return $report
        } catch {
            if (!(Test-UsagePauseError $_)) { throw }
            $quotaRetries++
        }
    }
}
function Invoke-CloudImplementationFallback($Prompt) {
    $task=$Prompt+[Environment]::NewLine+'A previous local model attempt was incomplete. Inspect all existing changes and verification failures. Correct or preserve prior work as appropriate; do not assume COMPLETE was accurate.'
    $report=Invoke-PaidAgent $cfg.codex.fallback $task 'workspace-write' 'implementation-cloud' 'implementation cloud fallback'
    $outcome=if (Test-Path -LiteralPath $report) { Get-Content -LiteralPath $report -TotalCount 1 }
    $model = if ($cfg.codex.fallback -and $cfg.codex.fallback.PSObject.Properties['model']) { [string]$cfg.codex.fallback.model } else { 'Codex' }
    Write-ImplementationAttemptMetric $report $model ([string]$outcome)
    if ($outcome -cnotin 'COMPLETE','REVIEW') { throw 'Codex fallback did not confirm task completion.' }
    return [pscustomobject]@{Report=$report;Outcome=$outcome}
}

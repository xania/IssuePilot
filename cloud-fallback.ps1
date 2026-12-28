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
    if ($outcome -cnotin 'COMPLETE','REVIEW') { throw 'Codex fallback did not confirm task completion.' }
    return [pscustomobject]@{Report=$report;Outcome=$outcome}
}

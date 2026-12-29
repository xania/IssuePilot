function Get-SessionPolicy($Codex) {
    $values = @{ mode='Auto'; minSavingsTokens=4096; minRatio=2 }
    if ($Codex.PSObject.Properties['session']) {
        if ($Codex.session -isnot [pscustomobject]) { throw 'Expected an object for codex.session.' }
        foreach ($property in $Codex.session.PSObject.Properties) {
            if (!$values.ContainsKey($property.Name)) { throw "Unknown codex.session setting: $($property.Name)" }
            $values[$property.Name] = $property.Value
        }
    }
    if ($values.mode -isnot [string] -or $values.mode -notin 'Auto','Fresh','Resume' -or
        $values.minSavingsTokens.GetType().Name -notin 'Int64','Int32' -or $values.minSavingsTokens -lt 0 -or
        $values.minRatio.GetType().Name -notin 'Int64','Int32','Double' -or
        ![double]::IsFinite($values.minRatio) -or $values.minRatio -lt 1) {
        throw 'Invalid codex.session mode, minimum token savings or ratio.'
    }
    return [pscustomobject]$values
}

function Read-SessionMetrics($Path) {
    $threadId = $null
    $usage = @{}
    if (Test-Path -LiteralPath $Path) {
        foreach ($line in [IO.File]::ReadLines($Path)) {
            if ($line -notmatch 'thread\.started|turn\.completed') { continue }
            try { $event = ConvertFrom-Json -InputObject $line -AsHashtable -ErrorAction Stop } catch { continue }
            if ($event -isnot [Collections.IDictionary]) { continue }
            if ($event['type'] -ceq 'thread.started') {
                $id = [guid]::Empty
                if ([guid]::TryParseExact([string]$event['thread_id'],'D',[ref]$id) -and $id -ne [guid]::Empty) {
                    $threadId = $id
                }
            }
            if ($event['type'] -ceq 'turn.completed' -and $event['usage'] -is [Collections.IDictionary]) {
                foreach ($name in 'input_tokens','cached_input_tokens','output_tokens','reasoning_output_tokens','cache_write_input_tokens') {
                    $count = $event['usage'][$name]
                    if (($count -is [long] -or $count -is [int]) -and $count -ge 0) { $usage[$name] = $count }
                }
            }
        }
    }
    # Turn input can include repeated tool rounds. Discount known cache hits.
    $estimate = if ($usage['input_tokens'] -gt 0 -and $null -ne $usage['output_tokens'] -and
                    $usage['cached_input_tokens'] -le $usage['input_tokens']) {
        $usage['input_tokens'] - $usage['cached_input_tokens'] + $usage['output_tokens']
    }
    return [pscustomobject]@{ threadId=$threadId; usage=$usage; contextEstimate=$estimate }
}

function Get-SessionDecision($Policy,$Metrics,$PromptTokens,$SessionSandbox,$ImplementationSandbox) {
    $context = $Metrics.contextEstimate
    $strategy = 'Resume'
    $reason = if ($Policy.mode -eq 'Fresh') { $strategy='Fresh'; 'forced-fresh' }
        elseif (!$Metrics.threadId) { $strategy='Fresh'; 'missing-thread' }
        elseif ($SessionSandbox -isnot [string] -or $ImplementationSandbox -isnot [string] -or
                $SessionSandbox -cnotin 'read-only','workspace-write' -or
                $ImplementationSandbox -cnotin 'read-only','workspace-write') { $strategy='Fresh'; 'unknown-session-permissions' }
        elseif ($SessionSandbox -cne $ImplementationSandbox) { $strategy='Fresh'; 'incompatible-session-permissions' }
        elseif ($Policy.mode -eq 'Resume') { 'forced-resume' }
        elseif ($null -eq $context) { 'missing-usage' }
        elseif ($context - $PromptTokens -lt $Policy.minSavingsTokens) { 'low-savings' }
        elseif ($context -lt $PromptTokens * $Policy.minRatio) { 'low-ratio' }
        else { $strategy='Fresh'; 'thresholds-met' }
    return [pscustomobject]@{ strategy=$strategy; reason=$reason }
}

function Test-SessionSandboxFailure($Report,$Outcome,$Message) {
    $pattern = 'sandbox failed|CreateProcess(?:AsUser|WithLogon)W failed|MXC launcher: backend_error:|' +
        '(?:sandbox|permission profile|permissions?)[^\r\n]*(?:incompatib|mismatch|cannot (?:change|upgrade)|access is denied|permission denied)|' +
        'incompatible (?:sandbox|permissions?)'
    # A turn can complete normally with a BLOCKED report after the sandbox rejects a command.
    if ($Outcome -eq 'BLOCKED' -and (Get-Content -LiteralPath $Report -Raw) -match $pattern) { return $true }
    if ($Message -match $pattern) { return $true }
    if ((Test-Path -LiteralPath "$Report.stderr") -and
        (Get-Content -LiteralPath "$Report.stderr" -Raw) -match $pattern) { return $true }
    if (!(Test-Path -LiteralPath "$Report.jsonl")) { return $false }
    $reader = [IO.File]::OpenText("$Report.jsonl")
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            if ($line -notmatch $pattern) { continue }
            try { $event = ConvertFrom-Json -InputObject $line -AsHashtable -ErrorAction Stop } catch { continue }
            if ($event -isnot [Collections.IDictionary]) { continue }
            if ($event['type'] -cnotin 'error','turn.failed') { continue }
            if ($event['message'] -match $pattern) { return $true }
            if ($event['error'] -is [Collections.IDictionary] -and $event['error']['message'] -match $pattern) { return $true }
        }
    } finally { $reader.Dispose() }
    return $false
}

function Read-ImplementationBrief($Path) {
    if (!(Test-Path -LiteralPath $Path)) { return }
    $raw = Get-Content -LiteralPath $Path -Raw
    if (!$raw -or $raw.Length -gt 8192) { return }
    try { $brief = ConvertFrom-Json -InputObject $raw -AsHashtable -ErrorAction Stop } catch { return }
    if ($brief -isnot [Collections.IDictionary]) { return }
    $keys = 'objective','findings','constraints','acceptance'
    foreach ($key in $keys) {
        if ($brief[$key] -isnot [string] -or !($brief[$key].Trim())) { return }
    }
    $lines = foreach ($key in $keys) { "$($key): $($brief[$key])" }
    return $lines -join [Environment]::NewLine
}

# Cross-provider fallback is selected by the dispatcher from the owner's local configuration.
. "$PSScriptRoot/phase-report.ps1"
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

# Deliberately separate from the ordinary fallback classifier. Conflict
# publication requires intact evidence and exact successful re-verification.
function Test-UnresolvedConflictVerificationFailure([string[]] $Jsonl,[switch]$AllCommands) {
    $verifications = [Collections.Generic.Dictionary[string,bool]]::new([StringComparer]::Ordinal)
    $trackInterruptedCommands=$AllCommands -or $Jsonl.Count -gt 1
    $completedFinalTurn=$false
    foreach ($path in $Jsonl) {
        if (!$path -or !(Test-Path -LiteralPath $path) -or (Test-Path -LiteralPath "$path.incomplete")) { return $true }
        $pending = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
        $turnState='none'
        foreach ($line in Get-Content -LiteralPath $path) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { $event = $line | ConvertFrom-Json -NoEnumerate -ErrorAction Stop } catch { return $true }
            if ($event -isnot [pscustomobject] -or !$event.PSObject.Properties['type'] -or $event.type -isnot [string]) { return $true }
            # An incomplete or subsequently failed final turn is not COMPLETE.
            switch -CaseSensitive ($event.type) {
                'turn.started' { $turnState='started' }
                'turn.completed' {
                    if ($turnState -cne 'started') { return $true }
                    $turnState='completed'
                }
                'turn.failed' { $turnState='failed' }
                'error' { if ($turnState -ceq 'completed') { $turnState='failed' } }
            }
            if ($event.type -notin 'item.started','item.completed') { continue }
            if (!$event.PSObject.Properties['item'] -or $event.item -isnot [pscustomobject] -or !$event.item.PSObject.Properties['type'] -or $event.item.type -isnot [string]) { return $true }
            $item=$event.item
            if ($item.type -ne 'command_execution') { continue }
            if (!$item.PSObject.Properties['command'] -or $item.command -isnot [string] -or [string]::IsNullOrWhiteSpace($item.command)) { return $true }
            $command=$item.command
            $id=''
            if ($item.PSObject.Properties['id']) {
                if ($item.id -isnot [string]) { return $true }
                $id=$item.id
            }
            if ($event.type -eq 'item.started') {
                if (!$id -or $pending.ContainsKey($id)) { return $true }
                $pending[$id]=$command
                continue
            }
            # Direct type check avoids PowerShell singleton-array enumeration.
            $validExitCode=$item.PSObject.Properties['exit_code'] -and ($item.exit_code -is [int] -or $item.exit_code -is [long])
            if ($id -and $pending.ContainsKey($id)) {
                if ($pending[$id] -cne $command) { return $true }
                [void]$pending.Remove($id)
            }
            # After quota interruption preserve all failed commands; on
            # uninterrupted turns retain the existing verification categories.
            $verificationCommand=$command -match '(?i)\bdotnet\s+(?:test|build|restore)\b|\b(?:npm|pnpm|yarn|bun)\s+(?:run\s+)?test\b|\b(?:pytest|go\s+test|cargo\s+test|mvn\s+test|gradle\s+test)\b|\.ps1\b'
            if ($verificationCommand -or $trackInterruptedCommands) {
                $verifications[$command]=($validExitCode -and $item.exit_code -eq 0)
            }
        }
        # A started command without completion may have been killed.
        foreach ($command in $pending.Values) { $verifications[$command]=$false }
        $completedFinalTurn=$turnState -ceq 'completed'
    }
    return (!$completedFinalTurn -or ($verifications.Values -contains $false))
}

# Recognize tool/OS diagnostics, not ordinary authorization-test assertions.
function Test-ImplementationInfrastructureDiagnostic([string] $Diagnostic,[switch]$ExcludeDispatcherHints) {
    foreach ($line in ($Diagnostic -split '\r?\n')) {
        if ($line -match '(?i)\b(?:assert(?:ion|ed)?|expected|actual|should|test case)\b') { continue }
        if ($line -match '(?i)\b(?:CreateProcessSecurityEnvironment|CreateProcessAsUserW|CreateProcessWithLogonW|0x800706D9|1101753|NU1301|ENETUNREACH|ECONNREFUSED|ETIMEDOUT)\b|sandbox (?:failed|is read-only|.*(?:preflight|probe).*(?:failed|denied))|cannot change sandbox permissions on resume|unsupported noninteractive approval|unable to load the service index|not logged in|is not recognized as the name of a cmdlet|^\s*(?:error:\s*)?(?:access (?:is )?denied|permission denied|authentication (?:failed|required)|command not found)(?:[.:!]|\s*$)') { return $true }
        if (!$ExcludeDispatcherHints -and $line -match '(?i)pending (?:GitHub )?(?:publication|CI)|(?:GitHub )?CI .* (?:outstanding|not yet run)|publication.*dispatcher responsibility') {return $true}
    }
    return $false
}

# Only current terminal diagnostics and unresolved failed tool commands qualify.
function Get-ImplementationFallbackReason([string] $Report, [string] $Failure,[switch]$ExcludeDispatcherHints) {
    $lines = @(if ($Report -and (Test-Path -LiteralPath $Report)) { Get-Content -LiteralPath $Report })
    $verdict = if ($lines.Count) { [string]$lines[0] } else { '' }
    if ($verdict -ceq 'REVIEW') { return 'human-decision' }
    if ($verdict -ceq 'INFRASTRUCTURE') { return 'infrastructure-or-verification' }
    $evidence = @($Failure)
    # A nonzero agent process can report launch/permission failures exclusively on stderr.
    if ($Report -and (Test-Path -LiteralPath "$Report.stderr")) {
        $evidence += @(Get-Content -LiteralPath "$Report.stderr" -Tail 80)
    }
    $terminalErrors = @()
    $commands = @{}
    $sequence = 0
    $jsonl = if ($Report) { "$Report.jsonl" }
    if ($jsonl -and (Test-Path -LiteralPath $jsonl)) {
        foreach ($line in Get-Content -LiteralPath $jsonl) {
            try { $event = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            if (!$event.PSObject.Properties['type']) { continue }
            if ($event.type -eq 'turn.completed') { $terminalErrors = @() }
            if ($event.type -in 'error','turn.failed' -and $event.PSObject.Properties['message']) { $terminalErrors += [string]$event.message }
            if ($event.type -eq 'turn.failed' -and $event.PSObject.Properties['error'] -and $event.error -and $event.error.PSObject.Properties['message']) { $terminalErrors += [string]$event.error.message }
            if ($event.type -ne 'item.completed' -or !$event.PSObject.Properties['item'] -or !$event.item) { continue }
            $item = $event.item
            if (!$item.PSObject.Properties['type'] -or $item.type -ne 'command_execution' -or !$item.PSObject.Properties['exit_code'] -or $null -eq $item.exit_code) { continue }
            $sequence++
            $key = if ($item.PSObject.Properties['command'] -and $item.command) { [string]$item.command } else { "unknown-$sequence" }
            if ($item.exit_code -eq 0) { [void]$commands.Remove($key); continue }
            if ($item.PSObject.Properties['aggregated_output']) { $commands[$key] = [string]$item.aggregated_output }
        }
    }
    $evidence += $terminalErrors
    $evidence += @($commands.Values)
    # An unrelated successful command must not suppress a current terminal error.
    # Exclude explicit historical recovery rather than discarding terminal evidence.
    try {$publicLines=@(Get-PublicPhaseReport $lines -Review)}catch{return 'infrastructure-or-verification'}
    if ($publicLines.Count -gt 1) { $evidence += @($publicLines | Select-Object -Skip 1 | Where-Object {$_ -notmatch '(?i)\b(?:resolved|recovered|succeeded|fixed)\b'}) }
    if (Test-ImplementationInfrastructureDiagnostic ($evidence -join "`n") -ExcludeDispatcherHints:$ExcludeDispatcherHints) { return 'infrastructure-or-verification' }
    if ($verdict -ceq 'REVIEW') { return 'human-decision' }
    if ($verdict -ceq 'NEEDS_CLOUD' -or $verdict -ceq 'CODE_FAILURE') { return 'substantive-code-failure' }
    if ($verdict -ceq 'COMPLETE' -and $jsonl -and (Test-UnresolvedLocalVerificationFailure $jsonl)) { return 'substantive-code-failure' }
    return 'unknown-incomplete'
}

# Security evidence is not a fallback verdict. Retain every recorded denial,
# even after a successful unrelated command or a later completed turn.
function Test-SelfMaintenanceDenial([string]$Text) {
    return ($Text -match '(?i)\b(?:sandbox|mxc)\b[^\r\n]*\b(?:denied|blocked|read.only|permission failure|access failure)\b|\b(?:denied|blocked)\b[^\r\n]*\b(?:sandbox|mxc)\b|\b(?:unauthorizedaccessexception|access (?:is )?denied|permission denied|access to (?:the )?path [^\r\n]+? is denied|CreateProcessSecurityEnvironment|CreateProcessAsUserW|CreateProcessWithLogonW|0x800706D9|1101753)\b|sandbox (?:failed|.*(?:preflight|probe).*(?:failed|denied))|cannot change sandbox permissions on resume|unsupported noninteractive approval') -or (Test-ImplementationInfrastructureDiagnostic $Text -ExcludeDispatcherHints)
}
function Test-SelfMaintenanceSuccessfulCommandDiagnostic([string]$Output) {
    # Remove terminal color escapes before recognizing a native diagnostic.
    # In ordinary source output the error is quoted/commented or part of a
    # code expression; it is not a standalone PowerShell error record.
    $clean=$Output -replace '\x1b\[[0-?]*[ -/]*[@-~]',''
    foreach ($line in ($clean -split '\r?\n')) {
        if ($line -match '(?i)^\s*(?:(?:[A-Za-z][A-Za-z0-9]*-[A-Za-z][A-Za-z0-9-]*)\s*:\s*|(?:MethodInvocationException|UnauthorizedAccessException)\s*:\s*|(?:Error|fatal)\s*:\s*)(?:[^\r\n]*?\b(?:access to (?:the )?path [^\r\n]+? is denied|access (?:is )?denied|permission denied|unauthorizedaccessexception|sandbox[^\r\n]*denied|mxc[^\r\n]*denied)\b)' -or
            $line -match '(?i)^\s*(?:MXC|Sandbox)\s+(?:denied|blocked)\b|^\s*(?:access (?:is )?denied|permission denied|access to (?:the )?path [^\r\n]+? is denied)[.!]?\s*$') {return $true}
    }
    return $false
}
# Only explicitly recognized read-only searches may prove a transcript line
# is a source citation. Never trust a substring or command-supplied file data.
function Get-SelfMaintenanceNumberedSearches([string]$Command,[string]$TrustedPowerShell) {
    $scriptText=$Command
    if($Command -match '\A\s*"([^"\r\n]*[\\/]pwsh(?:\.exe)?)"\s+-Command\s+"([^"\r\n]+)"\s*\z'){
        if(!$TrustedPowerShell){return}
        try {
            $launcher=[IO.Path]::GetFullPath($Matches[1])
            $trusted=[IO.Path]::GetFullPath($TrustedPowerShell)
            $comparison=if($IsWindows){[StringComparison]::OrdinalIgnoreCase}else{[StringComparison]::Ordinal}
            if(![string]::Equals($launcher,$trusted,$comparison)){return}
            $scriptText=$Matches[2]
        }catch{return}
    }
    $searches=@()
    foreach($part in $scriptText.Split(';')){
        $part=$part.Trim()
        if($part -cmatch '\Arg -n ''([^''\r\n;]+)'' ([A-Za-z0-9_./-]+(?: [A-Za-z0-9_./-]+)*)\z'){
            $pattern=$Matches[1]
            $files=$Matches[2].Split(' ')
            if($pattern.StartsWith('-') -or @($files|Where-Object {$_ -match '(^|/)\.{1,2}(/|$)|^[-/]' }).Count){return}
            $searches+=@([pscustomobject]@{pattern=$pattern;paths=$files})
        } elseif($part -cnotin 'git rev-parse --show-toplevel','Get-ChildItem -Path skills -Name'){return}
    }
    $searches
}
function Test-TrustedFixtureCitation([string]$Line,$Searches,[string]$Installation) {
    if($Line -cnotmatch '\A(tests/[A-Za-z0-9_-]+\.ps1):([1-9][0-9]{0,4}):(.*)\z'){return $false}
    $relative=$Matches[1];$number=[int]$Matches[2];$source=$Matches[3]
    if($number -gt 10000){return $false}
    $relevant=@($Searches|Where-Object {$relative -cin $_.paths})
    if(!$relevant.Count){return $false}
    try {
        # Read the trusted installed source, not the agent's mutable worktree.
        # A changed or nonexistent candidate fixture cannot excuse a denial.
        $dir=Get-Item -LiteralPath (Join-Path $Installation 'tests') -Force -ErrorAction Stop
        $file=Get-Item -LiteralPath (Join-Path $Installation $relative) -Force -ErrorAction Stop
        foreach($entry in @($dir,$file)){
            if($entry.LinkType -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)){return $false}
        }
        if(!$dir.PSIsContainer -or $file.PSIsContainer -or $file.Length -gt 1048576){return $false}
        $lines=@(Get-Content -LiteralPath $file.FullName -TotalCount $number -ErrorAction Stop)
        if($lines.Count -ne $number -or $lines[-1] -cne $source){return $false}
        foreach($search in $relevant){
            try {if([regex]::IsMatch($source,$search.pattern,[Text.RegularExpressions.RegexOptions]::None,[TimeSpan]::FromMilliseconds(100))){return $true}}catch{}
        }
        return $false
    } catch {return $false}
}
function Test-SelfMaintenanceEvidence([string]$Report,[string]$Failure) {
    if (Test-SelfMaintenanceDenial $Failure) {return $true}
    # A line emitted by a successful numbered source search can be repeated on
    # the CLI transcript stream. Only defer exact fixture-source citations;
    # standalone stderr denials, report denials and failed commands stay hard.
    $fixtureCitation='^tests/[A-Za-z0-9_-]+\.ps1:[1-9][0-9]{0,4}:\s+.+$'
    $stderrCitations=[Collections.Generic.List[string]]::new()
    $matchedSource=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($path in @($Report,"$Report.stderr")) {
        if ($path -and (Test-Path -LiteralPath $path)) {
            $lines=@(Get-Content -LiteralPath $path -ErrorAction Stop)
            if($path -ceq $Report){$lines=@(Get-PublicPhaseReport $lines -Review)}
            foreach ($line in $lines) {
                if ((Test-SelfMaintenanceDenial $line) -or $line -ceq 'INFRASTRUCTURE') {
                    if($path -ceq "$Report.stderr" -and $line -cmatch $fixtureCitation -and $line -notmatch '(^|/)\.\.(?:/|:)'){$stderrCitations.Add($line);continue}
                    return $true
                }
            }
        }
    }
    $jsonl="$Report.jsonl"
    if (!(Test-Path -LiteralPath $jsonl -PathType Leaf)) {throw 'Missing agent evidence stream'}
    $seenEvent=$false
    $turnState='none'
    $pending=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    $completed=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($line in Get-Content -LiteralPath $jsonl -ErrorAction Stop) {
        if ([string]::IsNullOrWhiteSpace($line)) {continue}
        $event=$line | ConvertFrom-Json -NoEnumerate -ErrorAction Stop
        if ($event -isnot [pscustomobject] -or !$event.PSObject.Properties['type'] -or $event.type -isnot [string]) {throw 'Invalid agent evidence record'}
        if ($event.type -cnotin 'thread.started','turn.started','turn.completed','turn.failed','error','item.started','item.updated','item.completed') {throw 'Unrecognized agent evidence record'}
        $seenEvent=$true
        switch -CaseSensitive ($event.type) {
            'turn.started' {if($turnState -ceq 'started' -or $pending.Count){throw 'Overlapping agent turns'};$turnState='started';$completed.Clear()}
            'turn.completed' {if($turnState -cne 'started' -or $pending.Count){throw 'Turn completed without complete command evidence'};$turnState='completed'}
            'turn.failed' {$turnState='failed'}
            'error' {if($turnState -ceq 'completed'){$turnState='failed'}}
        }
        if ($event.type -in 'error','turn.failed') {
            if ($event.PSObject.Properties['message'] -and (Test-SelfMaintenanceDenial ([string]$event.message))) {return $true}
            if ($event.PSObject.Properties['error'] -and $event.error -and $event.error.PSObject.Properties['message'] -and (Test-SelfMaintenanceDenial ([string]$event.error.message))) {return $true}
        }
        if ($event.type -cnotin 'item.started','item.updated','item.completed') {continue}
        if (!$event.PSObject.Properties['item'] -or $event.item -isnot [pscustomobject] -or !$event.item.PSObject.Properties['type'] -or $event.item.type -isnot [string]) {throw 'Invalid agent evidence item'}
        $item=$event.item
        if ($item.type -ceq 'error') {
            if (!$item.PSObject.Properties['message'] -or $item.message -isnot [string] -or [string]::IsNullOrWhiteSpace($item.message)) {throw 'Invalid structured error item'}
            if (Test-SelfMaintenanceDenial $item.message) {return $true}
            continue
        }
        if ($item.type -cne 'command_execution') {continue}
        if ($turnState -cne 'started' -or !$item.PSObject.Properties['id'] -or $item.id -isnot [string] -or [string]::IsNullOrWhiteSpace($item.id) -or
            !$item.PSObject.Properties['command'] -or $item.command -isnot [string] -or [string]::IsNullOrWhiteSpace($item.command)) {
            throw 'Command evidence lacks an active turn, ID or command'
        }
        if ($event.type -ceq 'item.started') {
            if ($pending.ContainsKey($item.id) -or $completed.Contains($item.id)) {throw 'Duplicate command start'}
            $pending.Add($item.id,$item.command)
            if ($item.PSObject.Properties['aggregated_output']) {
                if ($item.aggregated_output -isnot [string]) {throw 'Invalid started command output'}
                if (Test-SelfMaintenanceSuccessfulCommandDiagnostic $item.aggregated_output) {return $true}
            }
            continue
        }
        if ($event.type -ceq 'item.updated') {
            if (!$pending.ContainsKey($item.id) -or $pending[$item.id] -cne $item.command -or
                !$item.PSObject.Properties['aggregated_output'] -or $item.aggregated_output -isnot [string]) {throw 'Invalid updated command evidence'}
            if (Test-SelfMaintenanceSuccessfulCommandDiagnostic $item.aggregated_output) {return $true}
            continue
        }
        if (!$pending.ContainsKey($item.id) -or $pending[$item.id] -cne $item.command -or
            !$item.PSObject.Properties['exit_code'] -or ($item.exit_code -isnot [int] -and $item.exit_code -isnot [long]) -or
            !$item.PSObject.Properties['aggregated_output'] -or $item.aggregated_output -isnot [string]) {
            throw 'Completed command evidence lacks a matching start, valid exit code or output'
        }
        [void]$pending.Remove($item.id)
        [void]$completed.Add($item.id)
        if ($item.exit_code -ne 0) {
            if (Test-SelfMaintenanceDenial $item.aggregated_output) {return $true}
        } else {
            # A successful command can print source that mentions errors.
            # Only a diagnostic in native error-record format, not mere
            # mention of an error/exception in source, counts on this route.
            if (Test-SelfMaintenanceSuccessfulCommandDiagnostic $item.aggregated_output) {return $true}
            $searches=@(Get-SelfMaintenanceNumberedSearches $item.command (Get-Process -Id $PID).Path)
            if($searches.Count){
                foreach($sourceLine in ($item.aggregated_output -split '\r?\n')){
                    if($sourceLine -cmatch $fixtureCitation -and (Test-TrustedFixtureCitation $sourceLine $searches $PSScriptRoot)){
                        $null=$matchedSource.Add($sourceLine)
                    }
                }
            }
        }
    }
    if (!$seenEvent -or $pending.Count -or ($Failure -and $turnState -ceq 'none')) {throw 'Empty evidence, unstarted attempt or unmatched command start'}
    if (!$Failure -and $turnState -cne 'completed') {throw 'Agent returned without a completed turn'}
    foreach($citation in $stderrCitations){if(!$matchedSource.Contains($citation)){return $true}}
    return $false
}
function Assert-SelfMaintenanceAttemptResult([string]$VerifiedRoot,[string]$Sandbox,[string]$Report,[string]$Failure='') {
    if (!$VerifiedRoot -or $Sandbox -ne 'workspace-write') {return}
    if ($Report -and (Test-Path -LiteralPath "$Report.jsonl.incomplete")) {
        throw (New-SelfMaintenanceIsolationError 'Self-maintenance agent output capture was incomplete; no automatic recovery.')
    }
    try {$denial=Test-SelfMaintenanceEvidence $Report $Failure}
    catch {throw (New-SelfMaintenanceIsolationError 'Self-maintenance attempt diagnostics could not be verified.')}
    if ($denial) {
        throw (New-SelfMaintenanceIsolationError 'Self-maintenance reported a sandbox or verification-environment failure; no automatic recovery.')
    }
}
function Test-ImplementationVerificationBlocked([string] $Report,[switch]$ExcludeDispatcherHints) {
    return (Get-ImplementationFallbackReason $Report '' -ExcludeDispatcherHints:$ExcludeDispatcherHints) -in 'infrastructure-or-verification','substantive-code-failure'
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
function Invoke-PaidAgent($Settings,$Prompt,$Sandbox,[string]$Prefix,[string]$StageName,[switch]$RequireVerifiedCompletion) {
    $routing=Get-Variable -Name modelRoutingPolicy -ValueOnly -ErrorAction SilentlyContinue
    $queuedMode=Get-Variable -Name QueuedModelRoutingMode -ValueOnly -ErrorAction SilentlyContinue
    if($queuedMode -or $routing){Assert-QueuedModelPolicyMode $routing $queuedMode}
    $routeRole=switch -CaseSensitive ($StageName){
        'implementation cloud fallback' {'fallback'}
        'error triage cloud' {'triage'}
        'review cloud validation' {'review'}
        'merge conflict repair' {'conflict'}
        default {''}
    }
    if($routing){
        $route=Get-DispatcherModelRoute $routing $routeRole
        if($route.State -cne 'selected' -or $route.Provider -cne 'Codex'){throw (New-ModelRouteDeferralError)}
    }
    $selectedProvider='Codex'
    $stage=$StageName
    $quotaRetries=0
    $lastNotice=''
    while ($true) {
        Test-Cancellation
        $pause=Get-BlockingUsagePause
        if ($pause) {
            $notice=Get-UsagePauseNotice $pause
            if ($notice -ne $lastNotice) { Write-Host $notice; $lastNotice=$notice }
            Set-RunStage 'waiting for Codex quota'
            Start-Sleep -Seconds 2
            continue
        }
        $report=Join-Path $runDir "$Prefix-$quotaRetries.txt"
        try {
            Write-Host "Running $StageName for issue #$n with explicitly enabled Codex."
            $attemptPrompt=if ($RequireVerifiedCompletion -and $quotaRetries) {
                $Prompt + [Environment]::NewLine + 'Inspect retained work and previous command failures. Re-run unresolved failed commands only when safe and within scope; if they cannot be successfully re-verified, report BLOCKED. Do not claim COMPLETE with unresolved failures.'
            } else { $Prompt }
            Invoke-Codex -Settings $Settings -PromptText $attemptPrompt -Sandbox $Sandbox -OutputFile $report -ModelRole $routeRole
            if ($RequireVerifiedCompletion -and (Test-Path -LiteralPath $report) -and (Get-Content -LiteralPath $report -TotalCount 1) -ceq 'COMPLETE') {
                $logs=@(for ($attempt=0;$attempt -le $quotaRetries;$attempt++) {
                    Join-Path $runDir "$Prefix-$attempt.txt.jsonl"
                })
                if (Test-UnresolvedConflictVerificationFailure $logs) {
                    throw 'Conflict agent claimed completion despite unresolved verification failure across quota attempts.'
                }
            }
            return $report
        } catch {
            if (!(Test-UsagePauseError $_)) { throw }
            $quotaRetries++
        }
    }
}
function Invoke-CloudImplementationFallback($Prompt,[switch]$ExcludeDispatcherHints) {
    $task=$Prompt+[Environment]::NewLine+'A previous local model attempt was incomplete. Inspect all existing changes and verification failures. Correct or preserve prior work as appropriate; do not assume COMPLETE was accurate.'
    $report=Invoke-PaidAgent $cfg.codex.fallback $task 'workspace-write' 'implementation-cloud' 'implementation cloud fallback'
    $outcome=if (Test-Path -LiteralPath $report) { Get-Content -LiteralPath $report -TotalCount 1 }
    $model = if ($cfg.codex.fallback -and $cfg.codex.fallback.PSObject.Properties['model']) { [string]$cfg.codex.fallback.model } else { 'Codex' }
    Write-ImplementationAttemptMetric $report $model ([string]$outcome)
    if ($outcome -cnotin 'COMPLETE','REVIEW') { throw 'Codex fallback did not confirm task completion.' }
    if ($outcome -ceq 'COMPLETE' -and (Test-ImplementationVerificationBlocked $report -ExcludeDispatcherHints:$ExcludeDispatcherHints)) { throw 'Codex fallback claimed completion despite unresolved verification failure.' }
    return [pscustomobject]@{Report=$report;Outcome=$outcome}
}

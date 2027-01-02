. "$PSScriptRoot/native.ps1"
. "$PSScriptRoot/handoff.ps1"
. "$PSScriptRoot/technical-hold.ps1"
. "$PSScriptRoot/capacity-lease.ps1"
. "$PSScriptRoot/sandbox-probe-policy.ps1"
. "$PSScriptRoot/quota-guard.ps1"
. "$PSScriptRoot/model-routing.ps1"
function Get-ConfiguredWindowsSandbox($Config) {
    if (!$Config.PSObject.Properties['windowsSandbox'] -or $null -eq $Config.windowsSandbox) { return '' }
    if ($Config.windowsSandbox -isnot [string] -or $Config.windowsSandbox -cnotin 'mxc','elevated') {
        throw 'windowsSandbox must be null, "mxc" (strict native sandbox), or "elevated" (legacy native sandbox).'
    }
    return $Config.windowsSandbox
}

function Get-WindowsSandboxArguments([string] $ProviderName) {
    if (!$IsWindows) { return }
    if ($windowsSandbox) { return @('-c',('windows.sandbox="' + $windowsSandbox + '"')) }
    if ($ProviderName -eq 'Ollama') { return @('-c','windows.sandbox="elevated"') }
    # Old hosted configurations continue to use their existing Codex setting.
}
function Invoke-Checked {
    param([string] $File, [string[]] $Arguments)
    Add-Content -LiteralPath $script:LogFile -Value ("[{0:o}] {1} {2}" -f [DateTime]::UtcNow, $File, ($Arguments -join ' '))
    $capture = Invoke-NativeCaptured $File $Arguments
    $result = $capture.lines
    $exitCode = $capture.exitCode
    if ($result.Count) { Add-Content -LiteralPath $script:LogFile -Value $result }
    if ($exitCode -ne 0) { throw "$File exited with code $exitCode. See local run log." }
    return ($result -join [Environment]::NewLine)
}
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$null=Get-QuotaThreshold $cfg
$configDir = Split-Path -Parent $ConfigPath
$state = [IO.Path]::GetFullPath($cfg.stateDirectory,$configDir)
$root = [IO.Path]::GetFullPath($cfg.cloneRoot,$configDir)
$windowsSandbox = Get-ConfiguredWindowsSandbox $cfg
$labels = $cfg.labels
if(!$labels.PSObject.Properties['technical']){$labels|Add-Member NoteProperty technical 'technical-hold'}
$statusLabels = @($labels.implement,$labels.inProgress,$labels.review,$labels.approved,$labels.changes,$labels.human,$labels.error,$labels.technical)
if (@($statusLabels | Sort-Object -Unique).Count -ne 8 -or
    @($statusLabels | Where-Object { $_ -notmatch '^[\w-]+$' }).Count) { throw 'Configure eight distinct workflow label names (letters, digits, underscores or hyphens).' }
if (!$cfg.PSObject.Properties['maxAgents']) { $cfg | Add-Member -NotePropertyName maxAgents -NotePropertyValue 5 }
if ([int]$cfg.maxAgents -notin 1..5 -or [int]$cfg.pollSeconds -lt 1 -or [int]$cfg.codex.maxFallbackAttempts -notin 0..5) { throw 'Invalid concurrency, polling interval or fallback count.' }
# Legacy configurations remain compatible; new/local configs choose the default.
$requestedProvider = Get-Variable -Name Provider -ValueOnly -ErrorAction SilentlyContinue
$selectedProvider = if ($requestedProvider) { [string]$requestedProvider } elseif ($cfg.PSObject.Properties['provider']) { [string]$cfg.provider } else { 'Codex' }
if ($selectedProvider -notin 'Codex','Ollama') { throw 'Provider must be Codex or Ollama.' }
$localModel = if ($cfg.PSObject.Properties['ollamaModel']) { [string]$cfg.ollamaModel } else { 'issuepilot-qwen3:4b' }
$modelRoutingPolicy=Get-ModelRoutingPolicy $cfg $requestedProvider
if($modelRoutingPolicy){
    $selectedProvider=$modelRoutingPolicy.Provider
    if($selectedProvider -ceq 'Ollama'){$localModel=(Get-ModelRoute $modelRoutingPolicy implementation).Model}
}
if ($selectedProvider -eq 'Ollama') {
    if ($localModel -notmatch '^[A-Za-z0-9][A-Za-z0-9_.:/-]*$' -or $localModel -match '(?i)(:cloud$|-cloud$)') { throw 'Configure an installed local Ollama model, not a cloud model.' }
}
$locks = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'IssuePilot/locks'
function Initialize-DispatcherLockDirectory {
    $null = New-Item -ItemType Directory -Path $locks -Force
}

function Assert-LocalModelReady([string]$Model) {
    try { $tags = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/tags' -TimeoutSec 5 }
    catch { throw 'Local Ollama is not reachable on 127.0.0.1:11434. Start Ollama or explicitly select -Provider Codex.' }
    if ($Model -notin @($tags.models | ForEach-Object { $_.name })) { throw "Local Ollama model '$Model' is not installed. Run ollama list, or configure an installed model." }
}
function Get-AgentArguments($Settings,$Sandbox,$OutputFile,$Worktree) {
    $argsList = @('-a','never')
    if ($selectedProvider -eq 'Ollama') {
        $argsList += @('--disable','apps','--disable','plugins','--disable','remote_plugin','--disable','multi_agent','--disable','external_agent_memory_import','-c','model_context_window=16384')
        $argsList += @('exec','--web-search','disabled','--oss','--local-provider','ollama','--ignore-user-config','--ephemeral','-c','approval_policy="never"')
        $argsList += @(Get-WindowsSandboxArguments $selectedProvider)
        $argsList += @('--sandbox',$Sandbox,'--json','-C',$Worktree,'-o',$OutputFile,'--model',$localModel)
    } else {
        if ($cfg.codex.profile) { $argsList += @('--profile',$cfg.codex.profile) }
        if ($Settings.reasoningEffort) {
            $effort = ConvertTo-Json -InputObject $Settings.reasoningEffort -Compress
            $argsList += @('-c',"model_reasoning_effort=$effort")
        }
        $argsList += @('exec')
        $argsList += @(Get-WindowsSandboxArguments $selectedProvider)
        $argsList += @('--sandbox',$Sandbox,'--json','-C',$Worktree,'-o',$OutputFile)
        if ($Settings.model) { $argsList += @('--model',$Settings.model) }
    }
    $argsList += '-'
    return ,$argsList
}
function Get-LocalAgentShell {
    if (!$IsWindows) { return (Get-Process -Id $PID).Path }
    # Microsoft Store app execution aliases cannot be launched by the Windows sandbox account.
    $desktopPwsh = Join-Path $env:ProgramFiles 'PowerShell/7/pwsh.exe'
    $systemPwsh = Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/powershell.exe'
    if (Test-Path -LiteralPath $desktopPwsh) { return $desktopPwsh }
    if (Test-Path -LiteralPath $systemPwsh) { return $systemPwsh }
    throw 'No desktop PowerShell executable available for the protected local agent.'
}
function Get-LocalAgentEnvironmentOverrides {
    # Do not reuse the signed-in cloud agent's home, MCP config or API keys.
    $homePath = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'IssuePilot/ollama-codex-home'
    $null = New-Item -ItemType Directory -Path $homePath -Force
    $values = @{
        CODEX_HOME = $homePath
        CODEX_OSS_BASE_URL = 'http://127.0.0.1:11434/v1'
        CODEX_OSS_PORT = '11434'
        OLLAMA_HOST = '127.0.0.1:11434'
        OLLAMA_NO_CLOUD = '1'
        OPENAI_API_KEY = $null
        AZURE_OPENAI_API_KEY = $null
        CODEX_API_KEY = $null
    }
    if ($IsWindows) { $values['CODEX_POWERSHELL_PATH'] = Get-LocalAgentShell }
    return $values
}
function Set-ProcessEnvironmentOverrides($Info,$Values) {
    foreach ($name in $Values.Keys) {
        if ($null -eq $Values[$name]) { [void]$Info.Environment.Remove($name) }
        else { $Info.Environment[$name] = $Values[$name] }
    }
}
function Set-LocalAgentEnvironment($Info) {
    if ($selectedProvider -ne 'Ollama') { return }
    Set-ProcessEnvironmentOverrides $Info (Get-LocalAgentEnvironmentOverrides)
}

# Drain both streams concurrently with fixed-size buffers and bounded retained
# output. Check limits during capture, not after an untrusted child exits.
function Read-BoundedSandboxOutput(
    [Diagnostics.Process]$Process,
    [ValidateRange(1,32768)][int]$Limit,
    [ValidateRange(1,1200)][int]$TimeoutSeconds,
    [scriptblock]$CheckCancellation,
    [ValidateRange(1,32768)][int]$DiagnosticLimit=$Limit
){
    $stdoutBuffer=[char[]]::new(1024)
    $stderrBuffer=[char[]]::new(1024)
    $stdout=[Text.StringBuilder]::new()
    $stderr=[Text.StringBuilder]::new()
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $drainClock=$null
    try{
        $outTask=$Process.StandardOutput.ReadAsync($stdoutBuffer,0,$stdoutBuffer.Length)
        $errTask=$Process.StandardError.ReadAsync($stderrBuffer,0,$stderrBuffer.Length)
        while($outTask -or $errTask -or !$Process.HasExited){
            if($CheckCancellation){& $CheckCancellation}
            if($clock.Elapsed.TotalSeconds -ge $TimeoutSeconds){throw 'MXC command timed out.'}
            if($Process.HasExited){
                if(!$drainClock){$drainClock=[Diagnostics.Stopwatch]::StartNew()}
                if($drainClock.Elapsed.TotalSeconds -ge 5){throw 'MXC command output was incomplete.'}
            }
            if($outTask -and $outTask.IsCompleted){
                $count=$outTask.GetAwaiter().GetResult()
                if(!$count){$outTask=$null}
                else{
                    if($stdout.Length+$count -gt $Limit){throw 'MXC command output limit exceeded.'}
                    $null=$stdout.Append($stdoutBuffer,0,$count)
                    $outTask=$Process.StandardOutput.ReadAsync($stdoutBuffer,0,$stdoutBuffer.Length)
                }
            }
            if($errTask -and $errTask.IsCompleted){
                $count=$errTask.GetAwaiter().GetResult()
                if(!$count){$errTask=$null}
                else{
                    if($stderr.Length+$count -gt $DiagnosticLimit){throw 'MXC command output limit exceeded.'}
                    $null=$stderr.Append($stderrBuffer,0,$count)
                    $errTask=$Process.StandardError.ReadAsync($stderrBuffer,0,$stderrBuffer.Length)
                }
            }
            $tasks=@(if($outTask){$outTask};if($errTask){$errTask})
            if($tasks.Count){$null=[Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]$tasks,100)}
            elseif(!$Process.HasExited){$null=$Process.WaitForExit(100)}
        }
        return [pscustomobject]@{ExitCode=$Process.ExitCode;Output=$stdout.ToString();Diagnostic=$stderr.ToString()}
    }catch{
        if(!$Process.HasExited){
            $Process.Kill($true)
            if(!$Process.WaitForExit(5000)){throw 'MXC command termination could not be confirmed.'}
        }
        throw
    }
}
function Invoke-SandboxProbeProcess([string] $ProviderName,[string[]] $Arguments,[int]$TimeoutSeconds=60,[scriptblock]$CheckCancellation,[scriptblock]$BeforeStart,[ValidateRange(0,32768)][int]$MaxOutputCharacters=0,[ValidateRange(0,32768)][int]$MaxDiagnosticCharacters=0) {
    # Use the dedicated validated child wrapper for Codex's
    # no-model sandbox command. Never alter the parent process environment.
    $cwdIndex=[array]::IndexOf($Arguments,'-C')
    if($cwdIndex -lt 0 -or $cwdIndex+1 -ge $Arguments.Count){throw 'Missing sandbox working directory.'}
    $excluded=@(
        foreach($name in 'root','state','locks','worktree'){
            $value=Get-Variable -Name $name -Scope Script -ValueOnly -ErrorAction SilentlyContinue
            if($value -is [string] -and $value){$value}
        }
        $Arguments[$cwdIndex+1]
    )
    $resolved=Get-Command $cfg.codex.executable -ErrorAction Stop
    if($resolved.CommandType -notin 'Application','ExternalScript'){throw 'Sandbox CLI must be the configured native executable or shim.'}
    $trustedExecutable=Get-TrustedSandboxProbeExecutable $resolved.Source $excluded
    $exeHash=(Get-FileHash -LiteralPath $trustedExecutable -Algorithm SHA256).Hash
    $probePayload=ConvertTo-Json -InputObject @{kind='sandbox-probe';executable=$trustedExecutable;executableHash=$exeHash;excludedRoots=$excluded;arguments=$Arguments;prompt=''} -Depth 5 -Compress
    $probeDigest=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($probePayload)))
    $proc = $null
    try {
        $info = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        $info.UseShellExecute=$false
        $info.CreateNoWindow=$true
        $info.WorkingDirectory=$PSScriptRoot
        $info.RedirectStandardOutput=$info.RedirectStandardError=$info.RedirectStandardInput=$true
        $info.StandardInputEncoding=[Text.UTF8Encoding]::new($false)
        if ($ProviderName -eq 'Ollama') { Set-ProcessEnvironmentOverrides $info (Get-LocalAgentEnvironmentOverrides) }
        foreach ($arg in @('-NoProfile','-File',"$PSScriptRoot/sandbox-probe.ps1",$probeDigest,$trustedExecutable,$exeHash)) { $info.ArgumentList.Add($arg) }
        if ($BeforeStart){& $BeforeStart}
        $proc=[Diagnostics.Process]::Start($info)
        $proc.StandardInput.Write($probePayload)
        $proc.StandardInput.Close()
        if($MaxOutputCharacters -or $MaxDiagnosticCharacters){
            if(!$MaxOutputCharacters){throw 'Standard output limit is required.'}
            $diagnosticLimit=if($MaxDiagnosticCharacters){$MaxDiagnosticCharacters}else{$MaxOutputCharacters}
            return (Read-BoundedSandboxOutput $proc $MaxOutputCharacters $TimeoutSeconds $CheckCancellation $diagnosticLimit)
        }
        $stdout=$proc.StandardOutput.ReadToEndAsync()
        $stderr=$proc.StandardError.ReadToEndAsync()
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while (!$proc.WaitForExit(250)) {
            if ($CheckCancellation) { & $CheckCancellation }
            if ($clock.Elapsed.TotalSeconds -ge $TimeoutSeconds) { throw 'MXC command timed out.' }
        }
        if (![Threading.Tasks.Task]::WaitAll(@($stdout,$stderr),5000)) { throw 'MXC command output was incomplete.' }
        return [pscustomobject]@{ExitCode=$proc.ExitCode;Output=$stdout.GetAwaiter().GetResult();Diagnostic=$stderr.GetAwaiter().GetResult()}
    } finally {
        if ($proc) {
            try {
                if (!$proc.HasExited) {
                    $proc.Kill($true)
                    if (!$proc.WaitForExit(5000)) { throw 'MXC command termination could not be confirmed.' }
                }
            } finally { $proc.Dispose() }
        }
    }
}
function Invoke-WindowsSandboxProbe([string] $ProviderName,[string] $PermissionProfile) {
    # Strict MXC uses the same explicit native backend and managed permissions
    # as real agents; never combine the local/hosted homes or fall back.
    $engine = Get-LocalAgentShell
    $sandboxArgs = @('sandbox','--permission-profile',$PermissionProfile,'--include-managed-config')
    $sandboxArgs += @(Get-WindowsSandboxArguments $ProviderName)
    if ($ProviderName -eq 'Codex' -and $cfg.codex.profile) { $sandboxArgs += @('-p',$cfg.codex.profile) }
    $sandboxArgs += @('-C',$PSScriptRoot,'--',$engine,'-NoProfile','-Command','Write-Output "ISSUEPILOT_SANDBOX_OK"')
    $failureMessage = "The strict Windows MXC sandbox could not be verified for $ProviderName ($PermissionProfile). No issues claimed. No legacy fallback attempted. Check Windows MXC compatibility and configured policy."
    try { $probe=Invoke-SandboxProbeProcess $ProviderName $sandboxArgs }
    catch { throw $failureMessage }
    if ($probe.ExitCode -ne 0 -or $probe.Output -notmatch 'ISSUEPILOT_SANDBOX_OK') {
        # Do not echo launcher diagnostics that may include environment data.
        throw "$failureMessage Exit code: $($probe.ExitCode)."
    }
}

function Assert-LocalSandboxReady([switch] $IncludeCodex) {
    if (!$IsWindows) { return }
    if ($windowsSandbox -eq 'mxc') {
        # Strict MXC has no legacy setup fallback. Verify both read-only and
        # workspace profiles for every provider that can be used in this run.
        $providers = @($selectedProvider)
        if ($selectedProvider -eq 'Ollama' -and $IncludeCodex) { $providers += 'Codex' }
        foreach ($providerName in $providers) {
            foreach ($profile in ':read-only',':workspace') { Invoke-WindowsSandboxProbe $providerName $profile }
        }
        Write-Host 'Strict Windows MXC sandbox verified.'
        return
    }
    if ($selectedProvider -ne 'Ollama') { return }
    # Existing legacy behavior: only the local provider's elevated preflight.
    $homePath = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'IssuePilot/ollama-codex-home'
    $null = New-Item -ItemType Directory -Path $homePath -Force
    $originalHome = [Environment]::GetEnvironmentVariable('CODEX_HOME','Process')
    $originalUrl = [Environment]::GetEnvironmentVariable('CODEX_OSS_BASE_URL','Process')
    try {
        $env:CODEX_HOME = $homePath
        $env:CODEX_OSS_BASE_URL = 'http://127.0.0.1:11434/v1'
        $engine = Get-LocalAgentShell
        $sandboxArgs = @('sandbox','--permission-profile',':read-only','--include-managed-config','-c','windows.sandbox="elevated"','-C',$PSScriptRoot,'--',$engine,'-NoProfile','-Command','Write-Output "ISSUEPILOT_SANDBOX_OK"')
        $probe = @(& $cfg.codex.executable @sandboxArgs 2>&1)
        $exit = $LASTEXITCODE
        if ($exit -ne 0 -or ($probe -join "`n") -notmatch 'ISSUEPILOT_SANDBOX_OK') {
            throw ("The Windows Codex sandbox could not be verified. No issues claimed. Provision the elevated sandbox for the local agent home and retry. Details: " + ($probe -join ' '))
        }
    } finally {
        [Environment]::SetEnvironmentVariable('CODEX_HOME',$originalHome,'Process')
        [Environment]::SetEnvironmentVariable('CODEX_OSS_BASE_URL',$originalUrl,'Process')
    }
}

# Windows can report a transient reader/antivirus sharing denial as either
# IOException or UnauthorizedAccessException. Never change ACLs or overwrite
# through a different path; retry the same atomic operation for a short bound.
function Move-StateFileWithRetry([string]$Source,[string]$Destination) {
    for($attempt=0;$attempt -lt 40;$attempt++){
        try {[IO.File]::Move($Source,$Destination,$true);return}
        catch {
            $cause=$_.Exception
            while($cause.InnerException -and $cause -isnot [IO.IOException] -and $cause -isnot [UnauthorizedAccessException]){$cause=$cause.InnerException}
            if(($cause -isnot [IO.IOException] -and $cause -isnot [UnauthorizedAccessException]) -or $attempt -eq 39){throw}
            Start-Sleep -Milliseconds 50
        }
    }
}
function Set-RunStage([string] $Value) {
    $path=Join-Path $runDir 'stage'
    $temp="$path.$PID.tmp"
    try {
        Set-Content -LiteralPath $temp -Value $Value
        Move-StateFileWithRetry $temp $path
    } finally { Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue }
}
function Get-GitHubRepository([string] $Url) {
    if ($Url -match '^(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?$') { return $Matches[1] }
}
function Assert-Repository([string] $Name) {
    if ($Name -notmatch '^[a-z0-9-]+/[\w.-]+$' -or $Name.Split('/')[1] -in '.','..') { throw "Invalid GitHub repository: $Name" }
}
function Get-Key($Name,$Number) {
    return ($Name.ToLowerInvariant().Replace('/','!') + "!$Number")
}
function Test-ImplementationKind([string]$Kind) {
    return $Kind -in 'implement','recover','repair','repair-recover','merge-conflict'
}
function Test-CloudTriageKind([string]$Kind) { return $Kind -in 'triage','cloud-review' }
function Test-JobCapacity([string]$Kind,[string[]]$ActiveKinds,[string]$Provider,[int]$MaxAgents,[int]$MaxTriageAgents) {
    if($Kind -in 'ci-gate','closed'){return $Kind -notin $ActiveKinds}
    $activeAI=@($ActiveKinds|Where-Object {$_ -notin 'ci-gate','closed'})
    if ($MaxAgents -notin 1..5 -or $activeAI.Count -ge $MaxAgents) {return $false}
    if (Test-CloudTriageKind $Kind) {return @($activeAI|Where-Object {Test-CloudTriageKind $_}).Count -lt $MaxTriageAgents}
    # The local executor remains serialized; paid reviews/triage share the total.
    if ($Provider -eq 'Ollama' -and (Test-ImplementationKind $Kind)) {
        return @($activeAI|Where-Object {Test-ImplementationKind $_}).Count -eq 0
    }
    return $true
}
function Test-IssueClaimed([string]$Key,[string]$LockDirectory) {
    try {
        $handle = [IO.File]::Open((Join-Path $LockDirectory "$Key.lock"),'Open','Read','ReadWrite')
        $handle.Dispose()
        return $false
    } catch [IO.FileNotFoundException] {
        return $false
    } catch [IO.IOException] {
        if (($_.Exception.HResult -band 0xffff) -in 11,32,33) { return $true }
        throw
    }
}
function Get-WorkflowPool([string]$Kind) {
    if($Kind -notin 'ci-gate','closed'){return 'agent'}
}
function Get-GlobalWorkflowCapacity([string]$Pool,[int]$MaxAgents,[string]$LockDirectory) {
    # Observation only; the worker atomically holds one shared slot across phases.
    if($Pool -ne 'agent' -or $MaxAgents -notin 1..5){return 0}
    return @(1..$MaxAgents | Where-Object {!(Test-IssueClaimed "ai-agent-$_" $LockDirectory) -and !(Test-ModelLeaseActive (Join-Path $LockDirectory "ai-agent-$_.lease.json"))}).Count
}
function Get-GlobalWorkflowDeferral([string]$Kind,[int]$MaxAgents,[string]$LockDirectory) {
    $pool=Get-WorkflowPool $Kind
    if($pool -and (Get-GlobalWorkflowCapacity $pool $MaxAgents $LockDirectory) -le 0){return 'machine-wide agent capacity occupied'}
}
function Get-AvailableWorkflowSlot([string]$Kind,[int]$MaxAgents) {
    if(!(Get-WorkflowPool $Kind) -or $MaxAgents -notin 1..5){return}
    foreach($slot in 1..$MaxAgents){
        $handle=Enter-Lock "ai-agent-$slot"
        if($handle){
            $lease=[IO.Path]::ChangeExtension($handle.Name,'lease.json')
            $guard=Enter-ModelLeaseLock $lease
            if(!$guard){$handle.Dispose();continue}
            try{
                if(Test-ModelLeaseActive $lease){$handle.Dispose();continue}
                # Revoke a reservation before releasing launch lock: even a
                # delayed old wrapper cannot start using the abandoned nonce.
                if(Test-Path -LiteralPath $lease){Remove-Item -LiteralPath $lease -ErrorAction Stop}
                return $handle
            }catch{$handle.Dispose();throw}finally{$guard.Dispose()}
        }
    }
}
function Enter-Lock($Key) {
    try { return [IO.File]::Open((Join-Path $locks "$Key.lock"),'OpenOrCreate','ReadWrite','None') }
    catch [IO.IOException] {
        if (($_.Exception.HResult -band 0xffff) -notin 11,32,33) { throw }
    }
}
# A single quota gate per local user, shared by dispatchers and workers.
$usagePauseFile = Join-Path $locks 'codex-usage-pause.json'
function Enter-UsageLock {
    $handle = $null
    while (!$handle) {
        $handle = Enter-Lock 'codex-usage'
        if (!$handle) { Start-Sleep -Milliseconds 50 }
    }
    return $handle
}
function Read-UsagePause {
    if (Test-Path -LiteralPath $usagePauseFile) {
        return (Get-Content -LiteralPath $usagePauseFile -Raw | ConvertFrom-Json)
    }
}
function Write-UsagePause($Record) {
    # Call under Enter-UsageLock; readers see only a complete record.
    $temp = "$usagePauseFile.$PID.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $Record | ConvertTo-Json -Compress | Set-Content -LiteralPath $temp -Encoding utf8
        Move-StateFileWithRetry $temp $usagePauseFile
    } finally { Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue }
}
function Test-UsageProbe($Record) {
    if (!$Record -or !$Record.probe) { return $false }
    $process = Get-Process -Id $Record.probePid -ErrorAction SilentlyContinue
    return ($process -and $process.StartTime.ToUniversalTime().Ticks -eq $Record.probeStarted)
}
function Test-UsagePause($Record) {
    return ($Record -and ($Record.resumeAt -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -or (Test-UsageProbe $Record)))
}
function Get-BlockingUsagePause([switch]$TerminalOnly) {
    $lock = Enter-UsageLock
    try {
        $record = Read-UsagePause
        if (Test-UsagePause $record) { return $record }
        if(!$TerminalOnly){return Get-ObservedQuotaHold $cfg -NotBefore $(if($record){[long]$record.resumeAt}else{0})}
    } finally { $lock.Dispose() }
}
function Get-UsagePauseNotice($Record) {
    if($Record.PSObject.Properties['reason'] -or ($Record -is [System.Collections.IDictionary] -and $Record.Contains('reason'))){
        if($Record.reason -eq 'unknown'){return 'Codex quota could not be verified; no new paid calls until a fresh usage read.'}
        if($Record.reason -eq 'headroom'){return "Codex remaining usage or permission insufficient; no new paid calls until verified headroom."}
    }
    return "Codex paused until $([DateTimeOffset]::FromUnixTimeSeconds($Record.resumeAt).ToLocalTime().ToString('f'))."
}
function New-UsagePauseError {
    $exception = [InvalidOperationException]::new('Codex usage paused; retry after quota reset.')
    $exception.Data['IssuePilotUsagePause'] = $true
    return $exception
}
function Test-UsagePauseError($ErrorRecord) {
    return [bool]$ErrorRecord.Exception.Data['IssuePilotUsagePause']
}
function Reserve-UsageProbe($Context=$null) {
    # Caller holds usage lock through process launch. After expiry exactly one
    # worker probes recovery; other workers defer until it finishes.
    $record = Read-UsagePause
    if (Test-UsagePause $record) { throw (New-UsagePauseError) }
    if(Get-ObservedQuotaHold $cfg -NotBefore $(if($record){[long]$record.resumeAt}else{0}) -Context $Context){throw (New-UsagePauseError)}
    if ($record) {
        $record.probe = [guid]::NewGuid().ToString('N')
        $record.probePid = $PID
        $record.probeStarted = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
        Write-UsagePause $record
        return $record.probe
    }
}
function Complete-UsageProbe($Probe) {
    if (!$Probe) { return }
    $lock = Enter-UsageLock
    try {
        $record = Read-UsagePause
        # Another worker may have reported a newer exhaustion meanwhile.
        if ($record -and $record.probe -eq $Probe) { Remove-Item -LiteralPath $usagePauseFile }
    } finally { $lock.Dispose() }
}
function Set-UsagePause([long]$ResumeAt) {
    $lock = Enter-UsageLock
    try {
        $record = Read-UsagePause
        if ($record -and $record.resumeAt -gt $ResumeAt) { $ResumeAt = $record.resumeAt }
        Write-UsagePause @{resumeAt=$ResumeAt;probe=$null;probePid=0;probeStarted=0}
        Remove-Item -LiteralPath (Join-Path $locks 'codex-quota-observation.json') -ErrorAction SilentlyContinue
    } finally { $lock.Dispose() }
    Write-Host "Codex quota exhausted; paused until $([DateTimeOffset]::FromUnixTimeSeconds($ResumeAt).ToLocalTime().ToString('f'))."
}
function Get-UsageLimit($Jsonl,$Stderr) {
    # Only inspect terminal error events/diagnostics, never agent messages or
    # tool-call output from JSONL. Exit code alone cannot distinguish quota.
    $diagnostics = @(foreach ($line in Get-Content -LiteralPath $Jsonl -ErrorAction SilentlyContinue) {
        try { $event = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($event -is [pscustomobject] -and $event.PSObject.Properties['type'] -and $event.type -in 'error','turn.failed') { $line }
    })
    $diagnostics += @(Get-Content -LiteralPath $Stderr -ErrorAction SilentlyContinue)
    $text = $diagnostics -join "`n"
    # Codex can return the structured error or wrap it in an error message.
    # Ordinary 429s, context-window errors and generic failures are not quota.
    if ($text -notmatch '(?i)\busage_limit_reached\b|you(?:''|\u2019|\\u0027)ve hit your usage limit|the usage limit has been reached') { return }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $resume = 0L
    foreach ($match in [regex]::Matches($text,'(?i)resets_at[\\"\s:]+(\d{9,11})')) {
        $value = [long]$match.Groups[1].Value
        if ($value -gt $now) { $resume = [Math]::Max($resume,$value) }
    }
    foreach ($match in [regex]::Matches($text,'(?i)resets_in_seconds[\\"\s:]+(\d{1,9})')) {
        $resume = [Math]::Max($resume,($now+[long]$match.Groups[1].Value))
    }
    # The noninteractive CLI sometimes exposes only a formatted local time.
    # Its protocol formats today's reset as h:mm tt, future dates as
    # MMM d{ordinal}, yyyy h:mm tt (English, in the host's local timezone).
    if ($resume -le $now) {
        $culture = [Globalization.CultureInfo]::GetCultureInfo('en-US')
        $pattern = '(?i)try again at\s+((?:[a-z]{3}\s+\d{1,2}(?:st|nd|rd|th),\s+\d{4}\s+)?\d{1,2}:\d{2}\s+(?:AM|PM))'
        foreach ($match in [regex]::Matches($text,$pattern)) {
            $display = $match.Groups[1].Value -replace '(?<=\d)(?:st|nd|rd|th)(?=,)',''
            $format = 'MMM d, yyyy h:mm tt'
            if ($display -notmatch ',') {
                $display = [DateTime]::Now.ToString('MMM d, yyyy ',$culture) + $display
            }
            $local = [datetime]::MinValue
            if ([datetime]::TryParseExact($display,$format,$culture,[Globalization.DateTimeStyles]::None,[ref]$local)) {
                $zone = [TimeZoneInfo]::Local
                if ($zone.IsInvalidTime($local)) { continue }
                $offsets = if ($zone.IsAmbiguousTime($local)) { $zone.GetAmbiguousTimeOffsets($local) } else { $zone.GetUtcOffset($local) }
                foreach ($offset in $offsets) {
                    # The CLI truncates seconds; wait until the next minute.
                    $value = [DateTimeOffset]::new($local,$offset).ToUnixTimeSeconds()+60
                    if ($value -gt $now) { $resume = [Math]::Max($resume,$value) }
                }
            }
        }
    }
    # No trustworthy timestamp: wait conservatively before a single probe.
    if ($resume -le $now) { $resume = $now + 900 }
    return @{resumeAt=$resume+1}
}

function Get-LiveBranchCommit([string]$Repository,[string]$Branch) {
    Assert-Repository $Repository
    if (!$Branch -or $Branch.StartsWith('-')) { throw 'Invalid branch name.' }
    $ref="refs/heads/$Branch"
    $null=Invoke-Checked git @('check-ref-format',$ref)
    $null=Invoke-Checked git @('check-ref-format','--branch',$Branch)
    $encoded=($Branch.Split('/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
    $record=Invoke-Checked gh @('api',"repos/$Repository/git/ref/heads/$encoded") | ConvertFrom-Json
    if ($record.ref -cne $ref -or $record.object.type -cne 'commit' -or
        $record.object.sha -isnot [string] -or $record.object.sha -cnotmatch '^[a-f0-9]{40}\z') { throw 'GitHub did not verify the named branch commit.' }
    return $record.object.sha
}
function Get-OpenPR($Name,$Number) {
    $fields = 'number,url,headRefOid,headRefName,baseRefName,baseRefOid,isDraft,isCrossRepository,state,mergeable,mergeStateStatus'
    $prs = @( (Invoke-Checked gh @('pr','list','-R',$Name,'--state','open','--head',"readypilot/issue-$Number",'--json',$fields) | ConvertFrom-Json) | Where-Object { -not $_.isCrossRepository })
    if (!$prs.Count) {
        $links = (Invoke-Checked gh @('issue','view',"$Number",'-R',$Name,'--json','closedByPullRequestsReferences') | ConvertFrom-Json).closedByPullRequestsReferences
        $prs = @(foreach ($link in $links) {
            if ($link.url -like "https://github.com/$Name/pull/*") {
                $pr = Invoke-Checked gh @('pr','view',$link.url,'--json',"$fields") | ConvertFrom-Json
                if ($pr.state -eq 'OPEN') { $pr }
            }
        })
    }
    if ($prs.Count -eq 1) { return $prs[0] }
    if ($prs.Count -gt 1) { throw "Multiple open PRs for $Name#$Number. Human selection required." }
}
# An open-only lookup loses the distinction between a merge and an abandoned PR.
function Get-TrackedPR($Name,$Number) {
    $record = Join-Path $locks "$(Get-Key $Name $Number).pr"
    if (Test-Path -LiteralPath $record) {
        $id = [int](Get-Content -LiteralPath $record -Raw)
        $tracked = Invoke-Checked gh @('pr','view',"$id",'-R',$Name,'--json','number,url,state,headRefOid,baseRefOid') | ConvertFrom-Json
        if ($tracked.state -ne 'OPEN') {
            # A replacement may have been opened since the previous scan.
            $replacement = Get-OpenPR $Name $Number
            if ($replacement) { return $replacement }
        }
        return $tracked
    }
    # Previously approved issues may predate tracking.
    $open = Get-OpenPR $Name $Number
    if ($open) { return $open }
    $history = Invoke-Checked gh @('pr','list','-R',$Name,'--head',"readypilot/issue-$Number",'--state','all','--json','number,url,state,isCrossRepository')
    $history | ConvertFrom-Json | Where-Object { !$_.isCrossRepository } | Sort-Object number -Descending | Select-Object -First 1
}

function Test-RecordedProcessIdentity($Owner) {
    if($Owner.pid -le 0 -or $Owner.started -le 0 -or
       ($Owner.PSObject.Properties['machine'] -and $Owner.machine -ine [Environment]::MachineName)){
        throw 'Recorded process identity unavailable.'
    }
    try{
        $process=Get-Process -Id $Owner.pid -ErrorAction Stop
        return ($process.StartTime.ToUniversalTime().Ticks -eq [long]$Owner.started)
    }catch{
        if($_.FullyQualifiedErrorId -like 'NoProcessFoundForGivenId,*'){return $false}
        # Inspection/access failures are not proof of death.
        throw 'Recorded process liveness could not be verified.'
    }
}
function Get-RecordedHeartbeatTime($Owner) {
    $heartbeat=[datetimeoffset]::MinValue
    if(!$Owner.PSObject.Properties['lastHeartbeatAt']){return $heartbeat}
    if($Owner.lastHeartbeatAt -is [datetime] -or $Owner.lastHeartbeatAt -is [datetimeoffset]){
        return [datetimeoffset]$Owner.lastHeartbeatAt
    }
    if([datetimeoffset]::TryParse([string]$Owner.lastHeartbeatAt,[ref]$heartbeat)){return $heartbeat}
    return [datetimeoffset]::MinValue
}
function Test-RecordedProcess($Path) {
    if (!(Test-Path -LiteralPath $Path)) { return $false }
    $owner = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -ErrorAction Stop
    $live=Test-RecordedProcessIdentity $owner
    if($live -and $owner.PSObject.Properties['lastHeartbeatAt'] -and
       ([datetimeoffset]::UtcNow-(Get-RecordedHeartbeatTime $owner)).TotalSeconds -ge 180){
        Write-Warning "Recorded agent heartbeat stale; exact PID/start remains live ($($owner.pid)). Recovery is not authorized."
    }
    return $live
}
function Test-PendingErrorRepair([string]$Key,[string]$Repository,[int]$IssueNumber,[switch]$Resume) {
    $path=Join-Path $locks "$Key.error-repair.json"
    if(!(Test-Path -LiteralPath $path)){return $false}
    try {
        $record=Get-Content -LiteralPath $path -Raw|ConvertFrom-Json -ErrorAction Stop
        if($record.state -ne 'pending'){return $false}
        $current=Get-OpenPR $Repository $IssueNumber
        $disposition=Get-AgentHandoffRecordDisposition $record 'error-repair' $Repository $IssueNumber $current -Resume:$Resume
        if($disposition -in 'stale','done','blocked'){
            $correctionPath=Join-Path $locks "$Key.correction.json"
            if(Test-Path -LiteralPath $correctionPath){
                $correction=Get-Content -LiteralPath $correctionPath -Raw|ConvertFrom-Json -ErrorAction Stop
                if((Get-AgentHandoffRecordDisposition $correction 'review-correction' $Repository $IssueNumber $current -Resume:$Resume) -eq 'current'){return $false}
            }
        }
        # Invalid/stale records without a verified replacement route to the
        # locked worker for explicit reconciliation, never ordinary implementation.
        return $true
    } catch {return $true}
}

# An exact code-review approval is independent of the asynchronous CI gate.
# This read-only record is written by the trusted worker under its issue lock.
function Read-CiReviewApproval([string]$Key) {
    $path=Join-Path $locks "$Key.ci-review.json"
    if(!(Test-Path -LiteralPath $path)){return}
    try {$record=Get-Content -LiteralPath $path -Raw|ConvertFrom-Json -ErrorAction Stop}catch{return}
    if(!$record -or @('verdict','pr','sha','base','url'|Where-Object {!$record.PSObject.Properties[$_]}).Count -or
        $record.verdict -cne 'APPROVED' -or $record.pr -notmatch '^[1-9][0-9]*$' -or
        $record.sha -isnot [string] -or !$record.sha -or $record.base -isnot [string] -or !$record.base -or
        $record.url -isnot [string] -or !$record.url){return}
    # Exact current-head merge gates also consume this reader directly. A
    # malformed derived receipt is not an approval, even without a refresh.
    if($record.PSObject.Properties['retainedFrom'] -and !(Get-ReviewApprovalOrigin $record)){return}
    return $record
}
function Test-CiReviewApproval($Record,$Pull) {
    return ($Record -and $Pull -and $Pull.state -ceq 'OPEN' -and $Record.pr -eq $Pull.number -and
        $Record.url -ceq $Pull.url -and $Record.sha -ceq $Pull.headRefOid -and $Record.base -ceq $Pull.baseRefOid)
}
# Retention is available only while the issue still has exactly the approved
# workflow disposition, never on a request for implementation or fresh review.
function Test-OnlyApprovedIssue($Item,$Labels) {
    if(!$Item -or $Item.state -ine 'open'){return $false}
    $names=@($Item.labels | ForEach-Object {$_.name})
    $workflow=@($Labels.implement,$Labels.inProgress,$Labels.review,$Labels.approved,$Labels.changes,$Labels.human,$Labels.error,$(if($Labels.PSObject.Properties['technical']){$Labels.technical}else{'technical-hold'}))
    $actual=@($names|Where-Object {$_ -in $workflow})
    return ($actual.Count -eq 1 -and $actual[0] -ceq $Labels.approved)
}
# The original independently reviewed pair must survive any number of derived
# receipts. Invalid provenance never becomes a new independent review origin.
function Get-ReviewApprovalOrigin($Record) {
    if(!$Record -or $Record.sha -isnot [string] -or $Record.base -isnot [string] -or
        $Record.sha -cnotmatch '^[a-f0-9]{40}$' -or $Record.base -cnotmatch '^[a-f0-9]{40}$' -or
        $Record.sha -ceq $Record.base){return}
    if(!$Record.PSObject.Properties['retainedFrom']){
        return [pscustomobject]@{sha=$Record.sha;base=$Record.base}
    }
    $origin=$Record.retainedFrom
    if(!$origin -or $origin -isnot [pscustomobject] -or
        @($origin.PSObject.Properties.Name).Count -ne 2 -or
        !$origin.PSObject.Properties['sha'] -or !$origin.PSObject.Properties['base'] -or
        $origin.sha -isnot [string] -or $origin.base -isnot [string] -or
        $origin.sha -cnotmatch '^[a-f0-9]{40}$' -or $origin.base -cnotmatch '^[a-f0-9]{40}$' -or
        $origin.sha -ceq $origin.base -or $origin.sha -ceq $Record.sha -or $origin.base -ceq $Record.base){return}
    return [pscustomobject]@{sha=$origin.sha;base=$origin.base}
}
function Get-RetainableReviewApproval([string]$Key,$Pull,$Item,$Labels,[string]$Sha,[string]$BaseSha) {
    if($Sha -cnotmatch '^[a-f0-9]{40}$' -or $BaseSha -cnotmatch '^[a-f0-9]{40}$' -or
        !(Test-OnlyApprovedIssue $Item $Labels) -or !$Pull -or $Pull.state -cne 'OPEN' -or
        $Pull.isCrossRepository -isnot [bool] -or $Pull.isCrossRepository -or $Pull.headRefOid -cne $Sha){return}
    $record=Read-CiReviewApproval $Key
    if(!$record -or $record.pr -ne $Pull.number -or $record.url -cne $Pull.url -or
        $record.sha -cne $Sha -or $record.base -cne $BaseSha -or
        !$record.PSObject.Properties['reviewedAt'] -or !$record.reviewedAt -or !(Get-ReviewApprovalOrigin $record)){return}
    # ConvertFrom-Json may deserialize the original ISO timestamp as DateTime.
    # Do not round-trip it through a culture-dependent string conversion.
    $reviewTime=[datetimeoffset]::MinValue
    if($record.reviewedAt -isnot [datetime] -and $record.reviewedAt -isnot [datetimeoffset] -and
        ($record.reviewedAt -isnot [string] -or
            ![datetimeoffset]::TryParse($record.reviewedAt,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::None,[ref]$reviewTime))){return}
    $marker=Join-Path $locks "$Key.approved"
    if(!(Test-Path -LiteralPath $marker) -or (Get-Content -LiteralPath $marker -Raw).Trim() -cne "$($Pull.number):$Sha"){return}
    return $record
}
function Get-IssuePriority([string[]]$IssueLabels) {
    $normalized = @($IssueLabels | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() })
    $high = 'priority-high' -cin $normalized
    $low = 'priority-low' -cin $normalized
    if ($high -and $low) { return 'conflict' }
    if ($high) { return 'high' }
    if ($low) { return 'low' }
    return 'normal'
}
function Get-PhaseRank([string]$Kind) {
    switch ($Kind) { 'triage' { return -3 }; 'repair' { return -2 }; 'repair-recover' { return -2 }; 'merge-conflict' { return -1.5 }; 'cloud-review' {return -1}; 'ci-gate' {return -0.5}; 'review' {return 0}; default { return 1 } }
}
function Get-IssuePriorityRank([string]$Priority) {
    return @('high','normal','low').IndexOf($Priority)
}
function Sort-IssueQueue($Candidates) {
    $Candidates | Sort-Object @{Expression={Get-IssuePriorityRank $_.Priority}},
        @{Expression={Get-PhaseRank $_.Kind}},Created,@{Expression={$_.Repo.ToLowerInvariant()}},Number
}
function Test-PendingPaidRecovery([string]$Kind,[string]$Provider,[bool]$AllowCloudFallback,[string]$LockDirectory,[string]$Key) {
    if ($Kind -ne 'recover' -or $Provider -ne 'Ollama' -or !$AllowCloudFallback) { return $false }
    if (!(Test-Path -LiteralPath (Join-Path $LockDirectory "$Key.cloud-fallback"))) { return $false }
    # A saved review correction uses the local provider. Its exact PR identity
    # is still verified by the worker under the issue lock before claim.
    $correctionPath = Join-Path $LockDirectory "$Key.correction.json"
    if (Test-Path -LiteralPath $correctionPath) {
        try {
            $correction = Get-Content -LiteralPath $correctionPath -Raw | ConvertFrom-Json -ErrorAction Stop
            if ($correction -and (!$correction.PSObject.Properties['state'] -or $correction.state -in 'pending','claimed')) { return $false }
        } catch { return $true }
    }
    return $true
}
function Test-JobUsesPaidModel([string]$Kind,[string]$Provider,[bool]$PendingCloudFallback=$false) {
    return ($Kind -notin 'ci-gate','closed' -and ($Provider -eq 'Codex' -or $Kind -in 'triage','review','cloud-review' -or ($Kind -eq 'recover' -and $PendingCloudFallback)))
}
function Get-StartDeferral($Candidate,$ActiveItems,[string]$Provider,[int]$MaxAgents,[int]$MaxTriageAgents,
    [bool]$QuotaPaused,[bool]$HigherPriorityWaiting,[bool]$AllowCloudFallback=$false,[string]$DiagnosisWaitingPriority) {
    $pendingFallback = $Candidate.PSObject.Properties['PendingCloudFallback'] -and $Candidate.PendingCloudFallback
    $paid = Test-JobUsesPaidModel $Candidate.Kind $Provider $pendingFallback
    if ($QuotaPaused -and $paid) { return 'Codex quota paused' }
    $activeKinds = @($ActiveItems | ForEach-Object Kind)
    if (!(Test-JobCapacity $Candidate.Kind $activeKinds $Provider $MaxAgents $MaxTriageAgents)) { return 'capacity occupied' }
    # Let diagnosis produce a repair before implementation at the same priority.
    if (!$QuotaPaused -and $Candidate.Kind -in 'implement','recover','merge-conflict' -and
        @($ActiveItems | Where-Object { $_.Kind -eq 'triage' -and $_.Priority -eq $Candidate.Priority }).Count) {
        return 'same-priority diagnosis active'
    }
    # Reserve the slot for an earlier implementation waiting on diagnosis.
    $activeCount = @($activeKinds | Where-Object {$_ -notin 'ci-gate','closed'}).Count
    $usesReservedSlot = (Test-ImplementationKind $Candidate.Kind) -or ((Get-WorkflowPool $Candidate.Kind) -and $activeCount -ge ($MaxAgents-1))
    if ($usesReservedSlot -and $DiagnosisWaitingPriority -and
        (Get-IssuePriorityRank $Candidate.Priority) -gt (Get-IssuePriorityRank $DiagnosisWaitingPriority)) {
        return 'higher-priority implementation waiting for diagnosis'
    }
    $mayFallback = $AllowCloudFallback -and $Candidate.Kind -in 'implement','recover'
    if ($Candidate.Priority -eq 'low' -and $HigherPriorityWaiting -and ($paid -or $mayFallback)) {
        return 'higher-priority work waiting for capacity'
    }
}
function Test-JobMode([string] $Kind,[string] $Mode) {
    $routing=Get-Variable -Name modelRoutingPolicy -ValueOnly -ErrorAction SilentlyContinue
    if($routing -and $Kind -cnotin 'ci-gate','closed','merge-conflict'){
        $route=Get-DispatcherModelRoute $routing (Get-ModelJobRole $Kind)
        if($route.State -cne 'selected'){return $false}
    }
    if ($Kind -eq 'ci-gate') { return $Mode -in 'Pipeline','Review','All' -and [bool](Get-Variable -Name AllowAutoMerge -ValueOnly -ErrorAction SilentlyContinue) }
    if ($Kind -eq 'merge-conflict') { return $Mode -in 'Pipeline','Implement','All' }
    if ($Kind -eq 'triage') { return [bool](Get-Variable -Name AllowErrorTriage -ValueOnly -ErrorAction SilentlyContinue) -and $Mode -in 'Pipeline','Implement','All' }
    if ($Kind -in 'repair','repair-recover') { return $Mode -in 'Pipeline','Implement','All' }
    $paidReview = Get-Variable -Name AllowPaidReview -ErrorAction SilentlyContinue
    if ($Kind -in 'review','cloud-review' -and $paidReview -and !$paidReview.Value) { return $false }
    if ($Kind -eq 'cloud-review') { return $Mode -in 'Pipeline','Review','All' }
    if ($Kind -eq 'closed') { return $true } # PR lifecycle housekeeping never uses a model.
    switch ($Mode) {
        'Implement' { return $Kind -in 'implement','recover' }
        'Review' { return $Kind -eq 'review' }
        'All' { return $Kind -in 'implement','recover','review' }
        'Pipeline' { return $Kind -in 'implement','recover','review' }
        default { throw "Invalid workflow mode: $Mode" }
    }
}
function Test-IntegrationPR($Pull,$Expected,[string]$Repository,[int]$IssueNumber) {
    return ($Pull -and $Pull.number -match '^[1-9][0-9]*\z' -and $Pull.number -eq $Expected.number -and
        $Pull.url -eq "https://github.com/$Repository/pull/$($Pull.number)" -and
        $Pull.state -ceq 'OPEN' -and $Pull.isCrossRepository -is [bool] -and !$Pull.isCrossRepository -and
        $Pull.headRefName -ceq "readypilot/issue-$IssueNumber" -and
        $Pull.baseRefName -and $Pull.baseRefName -ceq $Expected.baseRefName -and $Pull.baseRefName -cne $Pull.headRefName -and
        $Pull.headRefOid -cmatch '^[a-f0-9]{40}\z' -and $Pull.headRefOid -ceq $Expected.headRefOid)
}
function Test-ManagedIntegrationCandidate($Pull,[int]$Number,[string]$Repository) {
    if (!$Pull -or !$Pull.PSObject.Properties['mergeable'] -or $Pull.state -ne 'OPEN' -or
        $Pull.isCrossRepository -or $Pull.headRefName -cne "readypilot/issue-$Number") { return $false }
    if (!(Test-IntegrationPR $Pull $Pull $Repository $Number)) { throw 'Invalid managed PR identity.' }
    # Mergeability can be unknown, or lag behind the current branch tips.
    $baseTip=Get-LiveBranchCommit $Repository $Pull.baseRefName
    $headTip=Get-LiveBranchCommit $Repository $Pull.headRefName
    if ($headTip -cne $Pull.headRefOid) { throw 'The managed PR head changed during queue classification.' }
    if ($baseTip -ceq $headTip) { return $false }
    $comparison=Invoke-Checked gh @('api',"repos/$Repository/compare/$baseTip...${headTip}?per_page=1",
        '--jq','{base_commit, status, behind_by}') | ConvertFrom-Json
    $behind=$comparison.status -cin 'behind','diverged'
    if ($comparison.base_commit.sha -cne $baseTip -or $comparison.status -cnotin 'ahead','behind','diverged' -or
        $comparison.behind_by -notmatch '^[0-9]+\z' -or ($comparison.behind_by -gt 0) -ne $behind) {
        throw 'The exact branch comparison could not be verified.'
    }
    return $behind
}
function Get-JobKind($Item,$Name) {
    $names = @($Item.labels | ForEach-Object { $_.name })
    $key = Get-Key $Name $Item.number
    if ($Item.state -ne 'open') { return }
    if($names -contains (Get-TechnicalHoldLabel $labels) -or (Test-Path -LiteralPath (Get-IssueTechnicalHoldPath $locks $Name $Item.number))){return}
    # A retained integration continuation is neither implementation failure
    # nor permission to replay implementation; preserve it until the exact
    # guarded integration/verification continuation is available.
    if(Test-Path -LiteralPath (Join-Path $locks "$key.model-integration-deferred.json")){return}
    # A terminal local safety hold takes priority over stale remote labels.
    if ((Test-Path -LiteralPath (Join-Path $locks "$key.isolation-hold")) -or (Test-Path -LiteralPath (Join-Path $locks "$key.handoff-hold")) -or (Test-Path -LiteralPath (Join-Path $locks "$key.integration-hold"))) { return }
    if (Test-RecordedProcess (Join-Path $locks "$key.agent")) { return }
    if ($names -contains $labels.error -and (Get-Variable -Name AllowErrorTriage -ValueOnly -ErrorAction SilentlyContinue)) { return 'triage' }
    if ($names -contains $labels.inProgress) {
        $marker = Join-Path $locks "$key.running"
        if (!(Test-Path -LiteralPath $marker)) { return }
        if (Test-RecordedProcess $marker) { return }
        if (Test-PendingErrorRepair $key $Name $Item.number -Resume) { return 'repair-recover' }
        return 'recover'
    }
    if ($names -contains $labels.implement -and $names -notcontains $labels.review -and $names -notcontains $labels.human) {
        if (Test-PendingErrorRepair $key $Name $Item.number) { return 'repair' }
        # Pending implementation integrates its own base. The review path
        # retains post-publication branch integration as a safety net.
        return 'implement'
    }
    if ($names -contains $labels.human) {
        $reason = Join-Path $locks "$key.closed-pr"
        if (!(Test-Path -LiteralPath $reason)) { return }
        $id = [int](Get-Content $reason -Raw)
        $pr = Invoke-Checked gh @('pr','view',"$id",'-R',$Name,'--json','number,state') | ConvertFrom-Json
        if ($pr.state -eq 'OPEN' -and $pr.number -eq $id) { return 'review' }
        return
    }
    if ($names -contains $labels.review -or $names -contains $labels.approved -or $names -contains $labels.changes) {
        $pr = Get-TrackedPR $Name $Item.number
        if ($pr -and $pr.state -eq 'MERGED') { return }
        if ($pr -and $pr.state -eq 'CLOSED') { return 'closed' }
        $managed=Get-OpenPR $Name $Item.number
        if (Test-ManagedIntegrationCandidate $managed $Item.number $Name) { return 'merge-conflict' }
        if((Get-Variable -Name AllowAutoMerge -ValueOnly -ErrorAction SilentlyContinue) -and
            ($names -contains $labels.review -or $names -contains $labels.approved)){
            $codeApproval=Read-CiReviewApproval $key
            if(Test-CiReviewApproval $codeApproval $managed){return 'ci-gate'}
            if($codeApproval -and $managed){return 'review'}
        }
        $record = Join-Path $locks "$key.pr"
        if ($pr -and (Test-Path $record) -and $pr.number -ne [int](Get-Content $record -Raw)) { return 'review' }
        if ($names -contains $labels.review) {
            if ($pr -and (Get-Variable -Name AllowHybridReview -ValueOnly -ErrorAction SilentlyContinue)) { return 'cloud-review' }
            return 'review'
        }
        if ($pr -and $names -contains $labels.approved) {
            if (!(Test-CiReviewApproval (Read-CiReviewApproval $key) $pr)) { return 'review' }
        }
    }
}
function Test-Blocked($Item,$Name) {
    if ($Item.PSObject.Properties['issue_dependencies_summary'] -and $Item.issue_dependencies_summary) {
        return [int]$Item.issue_dependencies_summary.blocked_by -gt 0
    }
    $blocked = Invoke-Checked gh @('api',"repos/$Name/issues/$($Item.number)/dependencies/blocked_by",'--paginate','--jq','.[] | select(.state=="open") | .number')
    return [bool]$blocked
}

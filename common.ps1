function Invoke-Checked {
    param([string] $File, [string[]] $Arguments)
    Add-Content -LiteralPath $script:LogFile -Value ("[{0:o}] {1} {2}" -f [DateTime]::UtcNow, $File, ($Arguments -join ' '))
    $result = @(& $File @Arguments 2>> $script:LogFile)
    $exitCode = $LASTEXITCODE
    if ($result.Count) { Add-Content -LiteralPath $script:LogFile -Value $result }
    if ($exitCode -ne 0) { throw "$File exited with code $exitCode. See local run log." }
    return ($result -join [Environment]::NewLine)
}
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$configDir = Split-Path -Parent $ConfigPath
$state = [IO.Path]::GetFullPath($cfg.stateDirectory,$configDir)
$root = [IO.Path]::GetFullPath($cfg.cloneRoot,$configDir)
$labels = $cfg.labels
$statusLabels = @($labels.implement,$labels.inProgress,$labels.review,$labels.approved,$labels.changes,$labels.human,$labels.error)
if (@($statusLabels | Sort-Object -Unique).Count -ne 7 -or
    @($statusLabels | Where-Object { $_ -notmatch '^[\w-]+$' }).Count) { throw 'Configure seven distinct workflow label names (letters, digits, underscores or hyphens).' }
if ([int]$cfg.maxAgents -notin 1..5 -or [int]$cfg.pollSeconds -lt 1 -or [int]$cfg.codex.maxFallbackAttempts -notin 0..5) { throw 'Invalid concurrency, polling interval or fallback count.' }
$locks = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'IssuePilot/locks'
$null = New-Item -ItemType Directory -Path $locks -Force

function Get-GitHubRepository([string] $Url) {
    if ($Url -match '^(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?$') { return $Matches[1] }
}
function Assert-Repository([string] $Name) {
    if ($Name -notmatch '^[a-z0-9-]+/[\w.-]+$' -or $Name.Split('/')[1] -in '.','..') { throw "Invalid GitHub repository: $Name" }
}
function Get-Key($Name,$Number) {
    return ($Name.ToLowerInvariant().Replace('/','!') + "!$Number")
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
        [IO.File]::Move($temp,$usagePauseFile,$true)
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
function Get-BlockingUsagePause {
    $lock = Enter-UsageLock
    try {
        $record = Read-UsagePause
        if (Test-UsagePause $record) { return $record }
    } finally { $lock.Dispose() }
}
function New-UsagePauseError {
    $exception = [InvalidOperationException]::new('Codex usage paused; retry after quota reset.')
    $exception.Data['IssuePilotUsagePause'] = $true
    return $exception
}
function Test-UsagePauseError($ErrorRecord) {
    return [bool]$ErrorRecord.Exception.Data['IssuePilotUsagePause']
}
function Reserve-UsageProbe {
    # Caller holds usage lock through process launch. After expiry exactly one
    # worker probes recovery; other workers defer until it finishes.
    $record = Read-UsagePause
    if (Test-UsagePause $record) { throw (New-UsagePauseError) }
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

function Get-OpenPR($Name,$Number) {
    $fields = 'number,url,headRefOid,headRefName,baseRefName,isCrossRepository,state'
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
        $tracked = Invoke-Checked gh @('pr','view',"$id",'-R',$Name,'--json','number,url,state,headRefOid') | ConvertFrom-Json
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

function Test-RecordedProcess($Path) {
    if (!(Test-Path -LiteralPath $Path)) { return $false }
    $owner = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    $process = Get-Process -Id $owner.pid -ErrorAction SilentlyContinue
    return ($process -and $process.StartTime.ToUniversalTime().Ticks -eq $owner.started)
}
function Get-JobKind($Item,$Name) {
    $names = @($Item.labels | ForEach-Object { $_.name })
    $key = Get-Key $Name $Item.number
    if ($Item.state -ne 'open') { return }
    if (Test-RecordedProcess (Join-Path $locks "$key.agent")) { return }
    if ($names -contains $labels.inProgress) {
        $marker = Join-Path $locks "$key.running"
        if (!(Test-Path -LiteralPath $marker)) { return }
        if (Test-RecordedProcess $marker) { return }
        return 'recover'
    }
    if ($names -contains $labels.implement -and $names -notcontains $labels.review) { return 'implement' }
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
        $record = Join-Path $locks "$key.pr"
        if ($pr -and (Test-Path $record) -and $pr.number -ne [int](Get-Content $record -Raw)) { return 'review' }
        if ($names -contains $labels.review) { return 'review' }
        if ($pr -and $names -contains $labels.approved) {
            $record = Join-Path $locks "$key.approved"
            if (!(Test-Path $record) -or (Get-Content $record -Raw).Trim() -ne "$($pr.number):$($pr.headRefOid)") { return 'review' }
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

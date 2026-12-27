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
function Get-OpenPR($Name,$Number) {
    $fields = 'number,url,headRefOid,headRefName,baseRefName,isCrossRepository'
    $prs = @( (Invoke-Checked gh @('pr','list','-R',$Name,'--state','open','--head',"readypilot/issue-$Number",'--json',$fields) | ConvertFrom-Json) | Where-Object { -not $_.isCrossRepository })
    if (!$prs.Count) {
        $links = (Invoke-Checked gh @('issue','view',"$Number",'-R',$Name,'--json','closedByPullRequestsReferences') | ConvertFrom-Json).closedByPullRequestsReferences
        $prs = @(foreach ($link in $links) {
            if ($link.url -like "https://github.com/$Name/pull/*") {
                $pr = Invoke-Checked gh @('pr','view',$link.url,'--json',"$fields,state") | ConvertFrom-Json
                if ($pr.state -eq 'OPEN') { $pr }
            }
        })
    }
    if ($prs.Count -eq 1) { return $prs[0] }
    if ($prs.Count -gt 1) { throw "Multiple open PRs for $Name#$Number. Human selection required." }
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
    if ($names -contains $labels.review) { return 'review' }
    if ($names -contains $labels.implement) { return 'implement' }
    if ($names -contains $labels.approved) {
        $pr = Get-OpenPR $Name $Item.number
        $record = Join-Path $locks "$key.approved"
        if ($pr -and (!(Test-Path $record) -or (Get-Content $record -Raw).Trim() -ne "$($pr.number):$($pr.headRefOid)")) { return 'review' }
    }
}
function Test-Blocked($Item,$Name) {
    if ($Item.PSObject.Properties['issue_dependencies_summary'] -and $Item.issue_dependencies_summary) {
        return [int]$Item.issue_dependencies_summary.blocked_by -gt 0
    }
    $blocked = Invoke-Checked gh @('api',"repos/$Name/issues/$($Item.number)/dependencies/blocked_by",'--paginate','--jq','.[] | select(.state=="open") | .number')
    return [bool]$blocked
}

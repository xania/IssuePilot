# Run in a disposable pwsh process. Network and agent commands are replaced on PATH.
$ErrorActionPreference = 'Stop'
$env:FIXTURE = Join-Path ([IO.Path]::GetTempPath()) ("issuepilot-"+[guid]::NewGuid().ToString('N'))
$dir = $env:FIXTURE
$env:REAL_GIT = (Get-Command git -CommandType Application | Select-Object -First 1).Source
$env:PATH = "$PSScriptRoot/fixtures" + [IO.Path]::PathSeparator + $env:PATH
$env:GIT_AUTHOR_NAME=$env:GIT_COMMITTER_NAME='Test'
$env:GIT_AUTHOR_EMAIL=$env:GIT_COMMITTER_EMAIL='test@example.invalid'
if ((Get-Command gh).Source -notlike "*fixtures*") {throw 'Missing mock'}
$cfg = Get-Content "$PSScriptRoot/../implement.example.json" -Raw | ConvertFrom-Json
$cfg.cloneRoot = "$dir/clones"
$cfg.owners = @('fixture')
$cfg.codex.executable = "$PSScriptRoot/fixtures/agent-mock.ps1"
$null = New-Item -Type Directory $dir
$cfg | ConvertTo-Json -Depth 8 | Set-Content "$dir/config.json"
1..7 | ForEach-Object { 'implement' | Set-Content "$dir/$_" }
'agent-review' | Set-Content "$dir/6"
& $env:REAL_GIT init -q -b main "$dir/source"
& $env:REAL_GIT -C "$dir/source" commit -qm initial --allow-empty
& $env:REAL_GIT clone -q --bare "$dir/source" "$dir/remote"
Write-Host $dir
Push-Location $dir
try {
    & "$PSScriptRoot/../implement.ps1" -ConfigPath "$dir/config.json"
    $actual = (1..7 | ForEach-Object {Get-Content "$dir/$_"}) -join ','
    if ($actual -ne 'closed,human-review,agent-approved,changes-requested,agent-approved,human-review,implement') {throw $actual}
    if (@(& $env:REAL_GIT -C "$dir/clones/fixture/project" worktree list).Count -ne 1) {throw 'Leaked worktree'}
    if (& $env:REAL_GIT -C "$dir/clones/fixture/project" branch --list 'readypilot/*') {throw 'Unexpected branch'}
    function Invoke-Scan([int]$Number, [switch]$Preview) {
        & "$PSScriptRoot/../implement.ps1" -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber $Number -DryRun:$Preview
        if (!$?) { throw "Scan failed for #$Number" }
    }
    $pull = Get-Content "$dir/pr4" -Raw | ConvertFrom-Json
    if ($pull.body -notmatch 'Closes #4') { throw 'Missing closing reference' }
    $pull.state = 'CLOSED'
    $pull | ConvertTo-Json -Compress | Set-Content "$dir/pr4"
    Invoke-Scan 4 -Preview
    if ((Get-Content "$dir/4") -ne 'changes-requested' -or (Test-Path "$dir/comments4")) { throw 'Dry run mutated issue' }
    Invoke-Scan 4
    Invoke-Scan 4
    if ((Get-Content "$dir/4") -ne 'human-review' -or @(Get-Content "$dir/comments4").Count -ne 1) { throw 'Closure not handled exactly once' }
    $pull.state = 'OPEN'
    $pull.body = "Keep this text.`nCloses #42"
    $pull | ConvertTo-Json -Compress | Set-Content "$dir/pr4"
    Invoke-Scan 4
    $updated = Get-Content "$dir/pr4" -Raw | ConvertFrom-Json
    if ($updated.body -cne "$($pull.body)`n`nCloses #4" -or (Get-Content "$dir/4") -ne 'changes-requested') { throw 'Reopen or link repair failed' }
    $updated.state = 'MERGED'
    $updated | ConvertTo-Json -Compress | Set-Content "$dir/pr4"
    Invoke-Scan 4
    if (@(Get-Content "$dir/comments4").Count -ne 1 -or (Get-Content "$dir/4") -eq 'human-review') { throw 'Merge treated as abandonment' }
    $pull = Get-Content "$dir/pr5" -Raw | ConvertFrom-Json
    $pull.baseRefName = 'other'
    $pull | ConvertTo-Json -Compress | Set-Content "$dir/pr5"
    'agent-review' | Set-Content "$dir/5"
    Invoke-Scan 5
    Invoke-Scan 5
    if ((Get-Content "$dir/5") -ne 'human-review' -or @(Get-Content "$dir/comments5").Count -ne 1) { throw 'Unverified link was not escalated once' }
    if ((Get-Content "$dir/pr5" -Raw | ConvertFrom-Json).body -cne $pull.body) { throw 'Duplicated closing reference' }
    'implement' | Set-Content "$dir/8"
    & "$PSScriptRoot/../implement.ps1" -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 8
    if ($LASTEXITCODE -ne 1 -or (Get-Content "$dir/8") -ne 'error') {throw 'Missing failed status'}
    if ((& $env:REAL_GIT -C "$dir/clones/fixture/project" show readypilot/issue-8:unpublished.txt) -ne 'pending work') {throw 'Lost pending work'}
    if (& $env:REAL_GIT -C "$dir/remote" branch --list 'readypilot/issue-8') {throw 'Published a failed implementation'}
    $ConfigPath = "$dir/config.json"
    . "$PSScriptRoot/../common.ps1"
    $script:LogFile = "$dir/assertions.log"
    $name = 'fixture/project'
    $key = Get-Key $name 3
    $item = @{state='open';number=3;labels=@(@{name='agent-approved'})}
    if (Get-JobKind $item $name) { throw 'Unchanged approval was invalidated' }
    $pr = Get-Content "$dir/pr3" -Raw | ConvertFrom-Json
    $prior = $pr.PSObject.Copy()
    $prior.state = 'CLOSED'
    $prior | ConvertTo-Json -Compress | Set-Content "$dir/archived3"
    $replacement = $pr.PSObject.Copy()
    $replacement.number = 30
    $replacement | ConvertTo-Json -Compress | Set-Content "$dir/pr3"
    if ((Get-JobKind $item $name) -ne 'review') { throw 'Replacement PR was ignored' }
    Remove-Item -LiteralPath "$dir/archived3"
    $pr.headRefOid = 'new-head'
    $pr | ConvertTo-Json -Compress | Set-Content "$dir/pr3"
    if ((Get-JobKind $item $name) -ne 'review') { throw 'Changed PR was not requeued' }
    $held = Enter-Lock $key
    try {
        if (!$held -or (Enter-Lock $key)) { throw 'Duplicate claim allowed' }
        $item.labels[0].name = 'in-progress'
        $file = Join-Path $locks "$key.running"
        @{pid=$PID;started=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks} | ConvertTo-Json | Set-Content $file
        if (Get-JobKind $item $name) { throw 'Active session reclaimed' }
        @{pid=$PID;started=0} | ConvertTo-Json | Set-Content $file
        if ((Get-JobKind $item $name) -ne 'recover') { throw 'Abandoned session ignored' }
    } finally {
        Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue
        $held.Dispose()
    }
    'PASS'
} finally { Pop-Location }
if ($dir.StartsWith((Join-Path ([IO.Path]::GetTempPath()) 'issuepilot-')) -and (Resolve-Path -LiteralPath $dir).Path -eq $dir) {
    Remove-Item -LiteralPath $dir -Recurse -Force
}
exit 0

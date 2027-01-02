# Exercise the normal dispatcher entry point without network or model calls.
$ErrorActionPreference='Stop'
$dir=Join-Path ([IO.Path]::GetTempPath()) ("issuepilot-conflict-queue-"+[guid]::NewGuid().ToString('N'))
$env:FIXTURE=$dir
$null=New-Item -ItemType Directory $dir
$cfg=Get-Content "$PSScriptRoot/../implement.example.json" -Raw | ConvertFrom-Json
$cfg.provider='Codex';$cfg.cloneRoot="$dir/clones";$cfg.stateDirectory="$dir/state";$cfg.owners=@('fixture')
# One slot preserves the original saturation test. Three and five slots
# additionally prove conflicts precede implementation under the shared pool.
foreach($capacity in 1,3,5){
    $cfg.maxAgents=$capacity
    $cfg | ConvertTo-Json -Depth 8 | Set-Content "$dir/config-$capacity.json"
}
'agent-review','implement','human-review','agent-approved','changes-requested','agent-review','implement' | ForEach-Object -Begin {$i=0} -Process { $i++; $_ | Set-Content "$dir/$i" }
foreach ($id in 1,3,4,5,6,7) {
    $mergeable=if ($id -eq 6) {'UNKNOWN'} elseif ($id -in 4,5) {'MERGEABLE'} else {'CONFLICTING'}
    @{number=$id;body="Closes #$id";state='OPEN';headRefOid=("$id"*40);baseRefName='main';headRefName="readypilot/issue-$id";url="https://github.com/fixture/project/pull/$id";isCrossRepository=$false;mergeable=$mergeable;mergeStateStatus=$(if ($id -eq 4) {'BEHIND'} else {'UNKNOWN'})} | ConvertTo-Json -Compress | Set-Content "$dir/pr$id"
}
# Function resolution is inherited by implement.ps1 (no external gh here).
function gh {
    if ($args[1] -match '^repos/fixture/project/git/ref/heads/(main|readypilot/issue-(\d))$') {
        $sha=if ($Matches[1] -eq 'main') { 'a'*40 } else { $Matches[2]*40 }
        return @{ref="refs/heads/$($Matches[1])";object=@{type='commit';sha=$sha}} | ConvertTo-Json -Compress
    }
    if ($args[1] -match '^repos/fixture/project/compare/(a{40})\.\.\.(\d)') {
        $behind=$Matches[2] -ne '5'
        $status=if ($behind) { 'diverged' } else { 'ahead' }
        return @{base_commit=@{sha=$Matches[1]};status=$status;behind_by=[int]$behind} | ConvertTo-Json -Compress
    }
    & "$PSScriptRoot/fixtures/gh.ps1" @args
}
# The dry run now observes machine-wide locks; fixture state must not depend
# on a real watcher or another concurrent test.
$scripts=(New-Item -ItemType Directory "$dir/dispatcher").FullName
Copy-Item "$PSScriptRoot/../*.ps1","$PSScriptRoot/../coding-standards.json" $scripts
$commonFile="$scripts/common.ps1"
$source=Get-Content -LiteralPath $commonFile -Raw
$appData='([Environment]::GetFolderPath(''LocalApplicationData''))'
if(!$source.Contains($appData)){throw 'Could not isolate fixture capacity'}
$source.Replace($appData,'(Join-Path $env:FIXTURE appdata)')|Set-Content -LiteralPath $commonFile
$before=Get-ChildItem -LiteralPath $dir -File | Get-FileHash
foreach($capacity in 1,3,5){
    $output=(& "$scripts/implement.ps1" -ConfigPath "$dir/config-$capacity.json" -Repo fixture/project -Mode Pipeline -DryRun 6>&1 | Out-String)
    Write-Host $output
    $lines=$output -split '\r?\n'
    $conflict1=[array]::FindIndex([string[]]$lines,[Predicate[string]]{param($x)$x -match '^merge-conflict fixture/project#1\b'})
    $conflict4=[array]::FindIndex([string[]]$lines,[Predicate[string]]{param($x)$x -match '^merge-conflict fixture/project#4\b|^Deferred fixture/project#4\b.*phase=merge-conflict.*capacity occupied'})
    $behindUnknown=[array]::FindIndex([string[]]$lines,[Predicate[string]]{param($x)$x -match '^merge-conflict fixture/project#6\b|^Deferred fixture/project#6\b.*phase=merge-conflict.*capacity occupied'})
    $implementation=[array]::FindIndex([string[]]$lines,[Predicate[string]]{param($x)$x -match '^implement fixture/project#2\b|^Deferred fixture/project#2\b.*phase=implement.*capacity occupied'})
    if ($conflict1 -lt 0 -or $conflict4 -le $conflict1 -or $behindUnknown -le $conflict4 -or $implementation -le $behindUnknown){throw "Dispatcher did not prioritize all branch integrations at capacity $capacity."}
    if ($capacity -eq 1){
        if($lines[$conflict4] -notmatch '^Deferred ' -or $lines[$behindUnknown] -notmatch '^Deferred ' -or $lines[$implementation] -notmatch '^Deferred '){throw 'One-slot saturation allowed later work.'}
    }else{
        if($lines[$conflict4] -notmatch '^merge-conflict ' -or $lines[$behindUnknown] -notmatch '^merge-conflict '){throw "Available slots did not admit all prioritized conflicts at capacity $capacity."}
        if(($capacity -eq 3 -and $lines[$implementation] -notmatch '^Deferred ') -or ($capacity -eq 5 -and $lines[$implementation] -notmatch '^implement ')){throw "Normal implementation did not respect shared capacity $capacity."}
    }
    if ($output -match 'merge-conflict fixture/project#(3|5|7)\b') { throw 'Held, current, or blocked issue was queued.' }
}
$after=Get-ChildItem -LiteralPath $dir -File | Get-FileHash
if (Compare-Object $before $after -Property Hash,Path) { throw 'Dry run mutated fixture issues.' }
'PASS: real dispatcher dry run prioritizes confirmed conflicts, ignores holds and other blockers, no issue mutation.'

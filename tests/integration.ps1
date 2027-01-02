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
$cfg.provider = 'Codex' # Existing regression suite must exercise the original cloud quota logic, with mocks.
$cfg.cloneRoot = "$dir/clones"
$cfg.owners = @('fixture')
$cfg.codex.executable = "$PSScriptRoot/fixtures/agent-mock.ps1"
$null = New-Item -Type Directory $dir
$dispatcherFixture = (New-Item -ItemType Directory "$dir/dispatcher").FullName
Copy-Item "$PSScriptRoot/../*.ps1","$PSScriptRoot/../coding-standards.json" $dispatcherFixture
# Jobs dot-source this copy in separate processes. Keep fixture locks and
# sandbox homes separate from running dispatchers.
$fixtureCommon = "$dispatcherFixture/common.ps1"
$commonSource = Get-Content -LiteralPath $fixtureCommon -Raw
$appData = '([Environment]::GetFolderPath(''LocalApplicationData''))'
if (!$commonSource.Contains($appData)) { throw 'Dispatcher fixture could not isolate application data.' }
$commonSource.Replace($appData, '(Join-Path $env:FIXTURE appdata)') | Set-Content -LiteralPath $fixtureCommon
Get-Content -LiteralPath "$PSScriptRoot/fixtures/quota-source.ps1" | Add-Content -LiteralPath $fixtureCommon
@'
function Invoke-RestMethod {
    if (Test-Path -LiteralPath (Join-Path $env:FIXTURE 'ollama-unavailable')) {
        'request' | Add-Content -LiteralPath (Join-Path $env:FIXTURE 'ollama-unexpected-probe')
        throw 'Ollama is unavailable in the integration fixture.'
    }
    return @{models=@(@{name=$localModel})}
}
'@ | Add-Content -LiteralPath $fixtureCommon
$dispatcher = "$dispatcherFixture/implement.ps1"
$cfg | ConvertTo-Json -Depth 8 | Set-Content "$dir/config.json"
1..7 | ForEach-Object { 'implement' | Set-Content "$dir/$_" }
'agent-review' | Set-Content "$dir/6"
& $env:REAL_GIT init -q -b main "$dir/source"
& $env:REAL_GIT -C "$dir/source" commit -qm initial --allow-empty
& $env:REAL_GIT clone -q --bare "$dir/source" "$dir/remote"
Write-Host $dir
Push-Location $dir
try {
    & $dispatcher -Mode All -ConfigPath "$dir/config.json"
    $actual = (1..7 | ForEach-Object {Get-Content "$dir/$_"}) -join ','
    if ($actual -ne 'closed,human-review,agent-approved,changes-requested,agent-approved,technical-hold,implement') {throw $actual}
    if (@(& $env:REAL_GIT -C "$dir/clones/fixture/project" worktree list).Count -ne 1) {throw 'Leaked worktree'}
    if (& $env:REAL_GIT -C "$dir/clones/fixture/project" branch --list 'readypilot/*') {throw 'Unexpected branch'}
    function Invoke-Scan([int]$Number, [switch]$Preview) {
        & $dispatcher -Mode All -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber $Number -DryRun:$Preview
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
    if ((Get-Content "$dir/5") -ne 'technical-hold' -or @(Get-Content "$dir/comments5").Count -ne 1) { throw 'Unverified link was not escalated once' }
    if ((Get-Content "$dir/pr5" -Raw | ConvertFrom-Json).body -cne $pull.body) { throw 'Duplicated closing reference' }
    'implement' | Set-Content "$dir/8"
    & $dispatcher -Mode All -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 8
    if ($LASTEXITCODE -ne 1 -or (Get-Content "$dir/8") -ne 'error') {throw 'Missing failed status'}
    if ((& $env:REAL_GIT -C "$dir/clones/fixture/project" show readypilot/issue-8:unpublished.txt) -ne 'pending work') {throw 'Lost pending work'}
    if (& $env:REAL_GIT -C "$dir/remote" branch --list 'readypilot/issue-8') {throw 'Published a failed implementation'}
    $ConfigPath = "$dir/config.json"
    . $fixtureCommon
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
        # A zero start identity is ambiguous, not evidence of an abandoned
        # process. A reused PID with an actual positive differing start is.
        @{pid=$PID;started=0} | ConvertTo-Json | Set-Content $file
        $ambiguous=$false
        try{$null=Get-JobKind $item $name}catch{$ambiguous=$true}
        if(!$ambiguous){throw 'Ambiguous legacy marker allowed recovery'}
        $differentStart=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks-1L
        @{pid=$PID;started=$differentStart} | ConvertTo-Json | Set-Content $file
        if ((Get-JobKind $item $name) -ne 'recover') { throw 'Proven reused PID ignored' }
    } finally {
        Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue
        $held.Dispose()
    }
    # Quota must not invoke the configured fallback or mark a job failed.
    $cfg.codex.fallback.model = 'fixture-fallback'
    $cfg | ConvertTo-Json -Depth 8 | Set-Content "$dir/config.json"
    'implement' | Set-Content "$dir/9"
    Invoke-Scan 9
    $calls = @(Get-Content "$dir/codex9")
    if ($calls.Count -ne 3 -or $calls[0] -notlike 'implementation *' -or $calls[1] -notlike 'implementation *' -or $calls[2] -notlike 'review *') { throw "Unexpected quota retries: $calls" }
    if ([long]($calls[1] -split ' ')[1] -lt [long](Get-Content "$dir/limited9")) { throw 'Implementation ran before reset' }
    if ((Get-Content "$dir/9") -ne 'agent-approved' -or (Test-Path "$dir/comments9")) { throw 'Quota pause was treated as issue failure' }
    if ((& $env:REAL_GIT -C "$dir/remote" show readypilot/issue-9:paused.txt) -ne 'pending work') { throw 'Discarded paused implementation' }
    'implement' | Set-Content "$dir/10"
    Invoke-Scan 10
    $calls = @(Get-Content "$dir/codex10")
    if ($calls.Count -ne 3 -or $calls[0] -notlike 'implementation *' -or $calls[1] -notlike 'review *' -or $calls[2] -notlike 'review *') { throw "Review resumed incorrectly: $calls" }
    if ([long]($calls[2] -split ' ')[1] -lt [long](Get-Content "$dir/limited10")) { throw 'Review ran before reset' }
    if ((Get-Content "$dir/10") -ne 'agent-approved' -or (Test-Path "$dir/comments10")) { throw 'Review quota pause treated as failure' }
    if (Test-Path $usagePauseFile) { throw 'Recovery probe did not release the gate' }
    # A fresh dispatcher must obey a persisted pause; DryRun is non-mutating.
    'implement' | Set-Content "$dir/11"
    $reset = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 5
    Set-UsagePause $reset
    Invoke-Scan 11 -Preview
    if ((Get-Content "$dir/11") -ne 'implement' -or (Test-Path "$dir/codex11") -or !(Test-Path $usagePauseFile)) { throw 'DryRun modified paused state' }
    Invoke-Scan 11
    $first = @(Get-Content "$dir/codex11")[0]
    if ([long]($first -split ' ')[1] -lt $reset -or (Get-Content "$dir/11") -ne 'agent-approved') { throw 'Persisted pause not honored' }
    # Gate serialization: once eligible only one live probe can reserve it.
    $lock = Enter-UsageLock
    try {
        Write-UsagePause @{resumeAt=0;probe=$null;probePid=0;probeStarted=0}
        $probe = Reserve-UsageProbe
        $blocked = $false
        try { Reserve-UsageProbe } catch { $blocked = Test-UsagePauseError $_ }
        if (!$probe -or !$blocked) { throw 'Duplicate quota probe allowed' }
    } finally { $lock.Dispose() }
    Complete-UsageProbe $probe
    # A later pause is not cleared by an old in-flight probe.
    $lock = Enter-UsageLock
    try {
        Write-UsagePause @{resumeAt=0;probe=$null;probePid=0;probeStarted=0}
        $probe = Reserve-UsageProbe
    } finally { $lock.Dispose() }
    Set-UsagePause ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()+60)
    Complete-UsageProbe $probe
    if (!(Get-BlockingUsagePause)) { throw 'Newer reset was cleared by old probe' }
    Remove-Item -LiteralPath $usagePauseFile
    # Nonterminal text and unrelated errors must not trigger account pause.
    $jsonl = "$dir/diagnostic.jsonl"
    $stderr = "$dir/diagnostic.stderr"
    '{"type":"item.completed","item":{"text":"usage_limit_reached"}}','{"type":"turn.failed","error":{"message":"context window exceeded"}}' | Set-Content $jsonl
    'HTTP 429 temporary rate limit' | Set-Content $stderr
    if (Get-UsageLimit $jsonl $stderr) { throw 'Unrelated failure recognized as usage exhaustion' }
    '{"type":"turn.failed","error":{"message":"{\"type\":\"usage_limit_reached\",\"resets_at\":2000000000}"}}' | Set-Content $jsonl
    $limit = Get-UsageLimit $jsonl $stderr
    if (!$limit -or $limit.resumeAt -ne 2000000001) { throw 'Wrapped quota timestamp not detected' }
    $date = [datetime]::Now.AddDays(1)
    $culture = [Globalization.CultureInfo]::GetCultureInfo('en-US')
    $display = $date.ToString('MMM d',$culture)+'th, '+$date.ToString('yyyy h:mm tt',$culture)
    "ERROR: You've hit your usage limit. Try again at $display." | Set-Content $stderr
    '' | Set-Content $jsonl
    $limit = Get-UsageLimit $jsonl $stderr
    $rounded = $date.AddTicks(-($date.Ticks % [TimeSpan]::TicksPerMinute))
    $expected = ([DateTimeOffset]$rounded).ToUnixTimeSeconds()+61
    if (!$limit -or $limit.resumeAt -ne $expected) { throw 'Formatted quota retry time not detected' }
    # Independent dispatchers share the same gate, including already running
    # agents. A known quota pause interrupts the other agent and preserves edits.
    'implement' | Set-Content "$dir/12"
    'implement' | Set-Content "$dir/13"
    # Prepare issue 13's PR first. A cloud review and an implementation can overlap within the shared total.
    & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 13
    if ((Get-Content "$dir/13") -ne 'agent-review') { throw 'Parallel review fixture was not prepared' }
    $scriptPath = (Resolve-Path $dispatcher).Path
    $jobs = @(foreach ($number in 12,13) {
        Start-Job -ScriptBlock { param($path,$config,$number,$directory) Set-Location $directory; & $path -Mode All -ConfigPath $config -Repo fixture/project -IssueNumber $number } -ArgumentList $scriptPath,"$dir/config.json",$number,$dir
    })
    try {
        # The end-to-end bound includes real guarded Git, quota reset,
        # retries and both final reviews. Keep all strict assertions below.
        $finished = @($jobs | Wait-Job -Timeout 240)
        if ($finished.Count -ne 2) {
            foreach($job in $jobs){Receive-Job $job -Keep -ErrorAction Continue | Out-Host}
            throw "Parallel pause/resume timed out (12: $(Get-Content "$dir/12"); 13: $(Get-Content "$dir/13"))"
        }
        foreach ($job in $jobs) {
            Receive-Job $job -ErrorAction Stop | Out-Host
            if ($job.State -ne 'Completed') { throw 'Parallel dispatcher failed' }
        }
    } finally { $jobs | Remove-Job -Force }
    if (Test-Path "$dir/uninterrupted12") { throw 'Active agent continued through another worker quota pause' }
    foreach ($number in 12,13) {
        $calls = @(Get-Content "$dir/codex$number")
        $retryIndex=if($number -eq 13){2}else{1}
        if ($calls.Count -ne 3 -or [long]($calls[$retryIndex] -split ' ')[1] -lt [long](Get-Content "$dir/parallel-reset") -or (Get-Content "$dir/$number") -ne 'agent-approved') { throw "Parallel resume failed: $number $calls" }
    }
    if ((& $env:REAL_GIT -C "$dir/remote" show readypilot/issue-12:partial.txt) -ne 'pending parallel work') { throw 'Lost active worker edits' }
    'implement' | Set-Content "$dir/14"
    & $dispatcher -Mode All -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 14
    if ($LASTEXITCODE -ne 1 -or (Get-Content "$dir/14") -ne 'error' -or (Test-Path $usagePauseFile)) { throw 'Ordinary nonzero exit was incorrectly paused' }
    # Default mode publishes a draft without scheduling a review; the independent
    # reviewer picks up that exact draft and never implements unrelated queued work.
    'implement' | Set-Content "$dir/15"
    & $dispatcher -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 15
    if ((Get-Content "$dir/15") -ne 'agent-review' -or !(Test-Path "$dir/pr15")) { throw 'Default implementation did not defer review' }
    if (@(Get-Content "$dir/codex15").Count -ne 1 -or (Get-Content "$dir/codex15") -notlike 'implementation *') { throw 'Default implementation called a review agent' }
    & $dispatcher -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 15
    if (@(Get-Content "$dir/codex15").Count -ne 1) { throw 'Default implementation picked up deferred review' }
    'implement' | Set-Content "$dir/16"
    & $dispatcher -Mode Review -Provider Codex -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 16
    if ((Get-Content "$dir/16") -ne 'implement' -or (Test-Path "$dir/codex16")) { throw 'Review-only mode implemented an issue' }
    & $dispatcher -Mode Review -Provider Codex -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 15
    $calls = @(Get-Content "$dir/codex15")
    if ($calls.Count -ne 2 -or $calls[1] -notlike 'review *' -or (Get-Content "$dir/15") -ne 'agent-approved') { throw 'Independent review was not completed exactly once' }
    'PASS: default defer, review-only, and mode isolation'
    # An already approved, apparently CLEAN PR still needs the new base.
    $oldHead=& $env:REAL_GIT -C "$dir/remote" rev-parse refs/heads/readypilot/issue-15
    $oldBase=& $env:REAL_GIT -C "$dir/remote" rev-parse refs/heads/main
    $approvalPath=Join-Path $locks 'fixture!project!15.ci-review.json'
    $priorApproval=Get-Content -LiteralPath $approvalPath -Raw|ConvertFrom-Json
    if ($priorApproval.verdict -cne 'APPROVED' -or $priorApproval.pr -ne 15 -or
        $priorApproval.url -cne 'https://github.com/fixture/project/pull/15' -or
        $priorApproval.sha -cne $oldHead -or $priorApproval.base -cne $oldBase -or
        !$priorApproval.reviewedAt -or $priorApproval.PSObject.Properties['retainedFrom'] -or
        (Get-Content (Join-Path $locks 'fixture!project!15.approved')) -cne "15:$oldHead") {
        throw 'Expected original exact independent approval before base refresh'
    }
    $priorRequired=@(Get-Content "$dir/required15" -ErrorAction SilentlyContinue)
    $priorDelta=@(& $env:REAL_GIT -C "$dir/remote" diff --raw --no-abbrev --no-renames $oldBase $oldHead)
    if ($LASTEXITCODE -ne 0 -or !$priorDelta.Count) { throw 'Missing original feature delta' }
    & $env:REAL_GIT -C "$dir/source" commit -qm advance --allow-empty
    & $env:REAL_GIT -C "$dir/remote" fetch -q "$dir/source" refs/heads/main:refs/heads/main
    $tip=& $env:REAL_GIT -C "$dir/source" rev-parse HEAD
    $cfg.hybridReview=$true; $cfg.autoMerge=$true
    New-Item -ItemType File "$dir/ollama-unavailable" | Out-Null
    $cfg.provider='Ollama'
    $cfg | ConvertTo-Json -Depth 8 | Set-Content "$dir/config.json"
    & $dispatcher -Mode Pipeline -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 15
    if (Test-Path "$dir/ollama-unexpected-probe") { throw 'Clean integration or independent review probed an unused Ollama model' }
    Remove-Item -LiteralPath "$dir/ollama-unavailable"
    $cfg.provider='Codex'
    $integrated=& $env:REAL_GIT -C "$dir/remote" rev-parse refs/heads/readypilot/issue-15
    if ((& $env:REAL_GIT -C "$dir/remote" show -s --format=%P $integrated) -cne "$oldHead $tip") { throw 'Wrong integration parents' }
    $calls=@(Get-Content "$dir/codex15")
    $retainedApproval=Get-Content -LiteralPath $approvalPath -Raw|ConvertFrom-Json
    $refreshedDelta=@(& $env:REAL_GIT -C "$dir/remote" diff --raw --no-abbrev --no-renames $tip $integrated)
    if ($LASTEXITCODE -ne 0 -or ($refreshedDelta -join "`n") -cne ($priorDelta -join "`n")) {
        throw 'Integration changed the independently reviewed feature delta'
    }
    if ($calls.Count -ne 2 -or $calls[1] -notlike 'review *' -or
        $retainedApproval.verdict -cne 'APPROVED' -or $retainedApproval.pr -ne $priorApproval.pr -or
        $retainedApproval.url -cne $priorApproval.url -or $retainedApproval.sha -cne $integrated -or
        $retainedApproval.base -cne $tip -or $retainedApproval.reviewedAt -cne $priorApproval.reviewedAt -or
        $retainedApproval.retainedFrom.sha -cne $oldHead -or $retainedApproval.retainedFrom.base -cne $oldBase -or
        (Get-Content (Join-Path $locks 'fixture!project!15.approved')) -cne "15:$integrated") {
        throw 'Unchanged integration must retain the original exact independent approval without another paid review.'
    }
    $freshRequired=@(Get-Content "$dir/required15"|Select-Object -Skip $priorRequired.Count)
    if ($freshRequired.Count -lt 1 -or @($freshRequired|Where-Object {$_ -cne $integrated}).Count -or
        (Get-Content "$dir/merged15") -cne $integrated -or (Get-Content "$dir/15") -cne 'closed') {
        throw 'Integration must pass fresh required CI and merge normally on the exact published commit.'
    }
    'PASS: clean integration, retained original approval, fresh required CI and normal merge on the exact new head'
    $cfg.hybridReview=$false; $cfg.autoMerge=$false
    $cfg | ConvertTo-Json -Depth 8 | Set-Content "$dir/config.json"
    # Run only against the isolated copy whose Ollama preflights and agent process
    # environment are stubbed. The normal fixture uses the mock executable.
    if ($env:ISSUEPILOT_HYBRID_TEST -ne '0') {
        'implement' | Set-Content "$dir/17"
        $cfg.provider='Ollama'
        $cfg.cloudFallback=$true
        $cfg.workflowMode='Pipeline'
        $cfg.hybridReview=$true
        $cfg.autoMerge=$true
        $cfg | ConvertTo-Json -Depth 8 | Set-Content "$dir/config.json"
        New-Item -ItemType File "$dir/defer-correction17" | Out-Null
        & $dispatcher -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 17
        if ((Get-Content "$dir/17") -ne 'implement' -or (@(Get-Content "$dir/codex17") -join ',') -ne 'Ollama/implementation,Codex/review' -or (Test-Path "$dir/merged17")) { throw 'Correction was consumed or escalated during Ollama outage' }
        $recordPath=Join-Path $locks 'fixture!project!17.correction.json'
        $recordBefore=Get-Content $recordPath -Raw
        $commentPath="$dir/handoff-$((ConvertFrom-Json $recordBefore).commentId).json"
        $commentBefore=Get-Content $commentPath -Raw
        if ($commentBefore -notmatch 'state=pending') { throw 'Expected pending review handoff' }
        & $dispatcher -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 17
        if ((Get-Content "$dir/17") -ne 'implement' -or (Get-Content $recordPath -Raw) -cne $recordBefore -or (Get-Content $commentPath -Raw) -cne $commentBefore -or @(Get-Content "$dir/codex17").Count -ne 2) { throw 'Correction status or handoff changed despite unavailable model' }
        Remove-Item -LiteralPath "$dir/ollama-unavailable","$dir/defer-correction17"
        & $dispatcher -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 17
        $calls=@(Get-Content "$dir/codex17")
        if (($calls -join ',') -ne 'Ollama/implementation,Codex/review,Ollama/implementation,Codex/review') { throw "Unexpected hybrid pipeline calls: $calls" }
        if (!(Test-Path "$dir/merged17") -or (Get-Content "$dir/17") -ne 'closed') { throw 'Hybrid approved PR not merged' }
        'PASS: complete hybrid pipeline with separate correction session and gated merge'
        'implement'|Set-Content "$dir/24"
        & $dispatcher -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 24
        if ($LASTEXITCODE -ne 0 -or (Get-Content "$dir/24") -ne 'human-review' -or @(Get-Content "$dir/codex24").Count -ne 1 -or (Test-Path "$dir/pr24") -or !(Test-Path "$dir/comments24")) {throw 'Unavoidable shared state did not require human review without fallback'}
        'PASS: hard shared-state exception routed to human review without cloud fallback or PR'
    }
    if ($env:ISSUEPILOT_ERROR_TEST -ne '0') {
        $env:ISSUEPILOT_ERROR_TEST='1'
        'error'|Set-Content "$dir/18"
        'error'|Set-Content "$dir/19"
        'implement'|Set-Content "$dir/20"
        $cfg.provider=if($env:ISSUEPILOT_ERROR_PROVIDER -eq 'Codex'){'Codex'}else{'Ollama'};$cfg.cloudFallback=$true;$cfg.errorTriage=$true
        $cfg.workflowMode='Pipeline';$cfg.hybridReview=$true;$cfg.autoMerge=$true
        $cfg|ConvertTo-Json -Depth 8|Set-Content "$dir/config.json"
        if ($cfg.provider -eq 'Ollama') { New-Item -ItemType File "$dir/defer-repair18" | Out-Null }
        & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project
        if ($cfg.provider -eq 'Ollama') {
            if ((Get-Content "$dir/18") -ne 'implement' -or 'implement-18' -in @(Get-Content "$dir/error-order")) { throw 'Repair consumed or escalated during model outage' }
            $recordPath=Join-Path $locks 'fixture!project!18.error-repair.json'
            $recordBefore=Get-Content $recordPath -Raw
            $commentPath="$dir/handoff-$((ConvertFrom-Json $recordBefore).commentId).json"
            $commentBefore=Get-Content $commentPath -Raw
            if ($commentBefore -notmatch 'state=pending') { throw 'Expected pending error-repair handoff' }
            & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 18
            if ((Get-Content "$dir/18") -ne 'implement' -or (Get-Content $recordPath -Raw) -cne $recordBefore -or (Get-Content $commentPath -Raw) -cne $commentBefore -or 'implement-18' -in @(Get-Content "$dir/error-order")) { throw 'Error repair status or handoff changed during outage' }
            Remove-Item -LiteralPath "$dir/ollama-unavailable","$dir/defer-repair18"
            & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project
        }
        $order=@(Get-Content "$dir/error-order")
        if($order.Count -ne 4 -or 'triage-18' -notin $order -or 'triage-19' -notin $order -or $order[-1] -ne 'implement-20' -or [array]::IndexOf($order,'implement-18') -gt [array]::IndexOf($order,'implement-20')){throw "Incorrect priority order: $order"}
        if((Get-Content "$dir/18") -ne 'agent-review' -or (Get-Content "$dir/19") -ne 'technical-hold' -or (Get-Content "$dir/20") -ne 'agent-review'){throw 'Wrong recovery/human status'}
        $handoff=@(Get-ChildItem -LiteralPath $dir -File -Filter 'handoff-*.json'|ForEach-Object {Get-Content $_.FullName -Raw|ConvertFrom-Json}|Where-Object issue -eq 18)
        $repairText="Implement the fixture correction and verify the requested file. " + [char]0x2014 + " caf" + [char]0x00e9 + ", na" + [char]0x00ef + "ve."
        if($handoff.Count -ne 1 -or $handoff[0].body -notmatch 'state=done' -or !$handoff[0].body.EndsWith($repairText,[StringComparison]::Ordinal)){throw 'Repair did not produce exactly one completed Unicode comment'}
        'PASS: cloud error triage, prioritized local repair, human decision, completed handoff comment'
    }
    # A PR that was published successfully must retain its review status even
    # when a normal git worktree removal refuses the repository's submodules.
    $cfg.provider='Codex';$cfg.cloudFallback=$false;$cfg.errorTriage=$false
    $cfg.hybridReview=$false;$cfg.autoMerge=$false;$cfg.workflowMode='Implement'
    $cfg|ConvertTo-Json -Depth 8|Set-Content "$dir/config.json"
    'implement'|Set-Content "$dir/21"
    & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 21
    if ($LASTEXITCODE -ne 0 -or (Get-Content "$dir/21") -ne 'agent-review' -or !(Test-Path "$dir/pr21")) {throw 'Cleanup failure incorrectly overrode publication'}
    $retained=Join-Path $dir '.readypilot/worktrees/fixture_project/issue-21'
    if (!(Test-Path (Join-Path $retained 'file21')) -or @(Get-Content "$dir/cleanup-attempts21").Count -ne 1) {throw 'Published worktree not safely retained exactly once'}
    & $dispatcher -Mode Review -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 21
    if ($LASTEXITCODE -ne 0 -or (Get-Content "$dir/21") -ne 'agent-approved' -or @(Get-Content "$dir/cleanup-attempts21").Count -ne 2) {throw 'Review cleanup failure overrode review outcome'}
    # Resume the same retained issue branch, not a second clone or PR, then
    # allow normal cleanup to succeed.
    'implement'|Set-Content "$dir/21"; 'ok'|Set-Content "$dir/allow-cleanup21"
    & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 21
    if ($LASTEXITCODE -ne 0 -or (Get-Content "$dir/21") -ne 'agent-review' -or (Test-Path $retained)) {throw 'Retained branch did not resume and clean up safely'}
    'implement'|Set-Content "$dir/22"
    & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 22
    if ($LASTEXITCODE -ne 1 -or (Get-Content "$dir/22") -ne 'error' -or (Test-Path "$dir/pr22")) {throw 'Cleanup failure masked actual implementation failure'}
    $retainedFailure=Join-Path $dir '.readypilot/worktrees/fixture_project/issue-22'
    if (!(Test-Path (Join-Path $retainedFailure 'unpublished.txt')) -or @(Get-Content "$dir/cleanup-attempts22").Count -ne 1) {throw 'Failed worktree or original pending work was lost'}
    'implement'|Set-Content "$dir/23"
    & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 23
    if ($LASTEXITCODE -ne 0 -or (Get-Content "$dir/23") -ne 'agent-review' -or !(Test-Path "$dir/pr23")) {throw 'Published branch cleanup failure overrode publication'}
    if (!(& $env:REAL_GIT -C "$dir/clones/fixture/project" branch --list 'readypilot/issue-23')) {throw 'Failed published branch cleanup lost local branch'}
    'PASS: cleanup errors remain local warnings; published/review outcomes preserved; retained branch retried; real failure remains error'
    if ($env:ISSUEPILOT_MXC_TEST -eq '1') {
        $env:ISSUEPILOT_MXC_ACTIVE = '1'
        # Run only in the mock copy with isolated local home, locks and no actual
        # Ollama model readiness request. The sandbox subprocess is a fixture.
        $cfg.provider='Ollama';$cfg.windowsSandbox='mxc';$cfg.cloudFallback=$true
        $cfg.hybridReview=$false;$cfg.errorTriage=$false;$cfg.autoMerge=$false;$cfg.workflowMode='Implement'
        $cfg|ConvertTo-Json -Depth 8|Set-Content "$dir/config.json"
        $env:CODEX_HOME=Join-Path $dir 'mock-cloud-home'
        $env:OPENAI_API_KEY='test-key-not-real'
        $env:OLLAMA_NO_CLOUD=$null
        'implement'|Set-Content "$dir/26"
        & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 26
        if($LASTEXITCODE -ne 0 -or (Get-Content "$dir/26") -ne 'agent-review' -or !(Test-Path "$dir/pr26")){throw 'MXC preflight did not allow mock implementation'}
        if ((@(Get-Content "$dir/mxc-probes") -join ',') -cne 'Ollama/:read-only,Ollama/:workspace,Codex/:read-only,Codex/:workspace'){throw 'Actual mock child preflight did not verify both homes/profiles'}
        if($env:CODEX_HOME -ne (Join-Path $dir 'mock-cloud-home') -or $env:OPENAI_API_KEY -ne 'test-key-not-real'){throw 'Preflight altered caller environment'}
        'implement'|Set-Content "$dir/27"; 'fail'|Set-Content "$dir/mxc-probe-fail"
        $message='';try { & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 27 } catch {$message=$_.Exception.Message}
        if ($message -notmatch 'No issues claimed. No legacy fallback attempted.' -or (Get-Content "$dir/27") -ne 'implement' -or (Test-Path "$dir/pr27") -or @(Get-Content "$dir/mxc-probes").Count -ne 5) {throw 'Failed strict MXC preflight claimed work or used legacy'}
        'PASS: actual mocked MXC child preflight, per-child home isolation, fail-closed before claims'
    }
    'PASS'
} finally { Pop-Location }
if ($dir.StartsWith((Join-Path ([IO.Path]::GetTempPath()) 'issuepilot-')) -and (Resolve-Path -LiteralPath $dir).Path -eq $dir) {
    Remove-Item -LiteralPath $dir -Recurse -Force
}
exit 0

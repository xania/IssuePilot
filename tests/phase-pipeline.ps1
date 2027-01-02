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

& $env:REAL_GIT init -q -b main "$dir/source"
& $env:REAL_GIT -C "$dir/source" commit -qm initial --allow-empty
& $env:REAL_GIT clone -q --bare "$dir/source" "$dir/remote"
$locks=Join-Path $dir 'appdata/IssuePilot/locks'
Push-Location $dir
try {
    # Exercise the complete ordinary phase chain with the real dispatcher, mock
    # agent and GitHub fixture; no paid calls, no external JSON publication.
    $cfg.provider='Codex';$cfg.cloudFallback=$false;$cfg.errorTriage=$false
    $cfg.hybridReview=$true;$cfg.autoMerge=$false;$cfg.workflowMode='Pipeline'
    $cfg|Add-Member NoteProperty knowledgePilot 'retrieve' -Force
    $cfg|ConvertTo-Json -Depth 8|Set-Content "$dir/config.json"
    'implement'|Set-Content "$dir/45"
    & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 45
    if($LASTEXITCODE -or (Get-Content "$dir/45") -cne 'agent-review'){throw 'Normal phase implementation failed'}
    & $dispatcher -Mode Review -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 45
    if($LASTEXITCODE -or (Get-Content "$dir/45") -cne 'implement'){throw 'Normal phase review did not queue local correction'}
    $correction=Get-Content (Join-Path $locks 'fixture!project!45.correction.json') -Raw|ConvertFrom-Json
    if($correction.transport -cne 'local-v1' -or $correction.state -cne 'pending'){throw 'Local correction not persisted'}
    & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 45
    if($LASTEXITCODE -or (Get-Content "$dir/45") -cne 'agent-review'){throw 'Local review correction failed'}
    & $dispatcher -Mode Review -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 45
    if($LASTEXITCODE){throw 'Second exact-head review failed'}
    $kb=Join-Path $dir 'appdata/IssuePilot/knowledge-v1'
    $records=@(Get-ChildItem (Join-Path $kb 'phase-handovers') -Recurse -File -Filter '*.json' |ForEach-Object {Get-Content $_.FullName -Raw|ConvertFrom-Json}|Where-Object issue -eq 45)
    $plans=@($records|Where-Object phase -eq 'planning')
    $implementations=@($records|Where-Object phase -eq 'implementation')
    if($plans.Count -ne 2 -or $implementations.Count -ne 2 -or @($implementations|Where-Object {
        $_.version -ne 2 -or $_.pr -le 0 -or !$_.evidence.comparison -or $_.verification -eq 'unavailable' -or
        $_.agentSummary.changes -cne 'Preserve fixture isolation.'
    }).Count){throw 'Ordinary plan or exact candidate evidence missing'}
    $open=@($records|Where-Object phase -eq 'review'|ForEach-Object {$_.findings}|Where-Object state -eq 'open')
    $closed=@($records|Where-Object phase -eq 'review'|ForEach-Object {$_.findings}|Where-Object state -eq 'verified-closed')
    if($open.Count -ne 1 -or $closed.Count -ne 1 -or $open[0].id -cne $closed[0].id -or $open[0].head -ceq $closed[0].head){throw 'Stable finding evidence across distinct heads missing'}
    $corrected=@($implementations|ForEach-Object {$_.findings}|Where-Object state -eq 'corrected-pending-verification')
    $historyReceipts=@($implementations|Where-Object {$_.PSObject.Properties['reviewHistory'] -and $_.reviewHistory.identities.Count -gt 0})
    if($historyReceipts.Count -ne 1 -or $historyReceipts[0].reviewHistory.identities[0].origin -cne 'independent'){throw 'Dispatcher lost review discovery history across correction'}
    if($open[0].origin -cne 'independent' -or $closed[0].origin -cne 'independent' -or $corrected.Count -ne 1 -or $corrected[0].origin -cne 'independent'){throw 'Finding origin disappeared during correction or closure'}
    if(@(Get-Content "$dir/codex45").Count -ne 4 -or @(Get-Content "$dir/public-review45").Count -ne 2){throw 'Unexpected extra model or public review calls'}
    $trials=@(Get-ChildItem (Join-Path $kb 'trials') -File -Filter '*.json'|ForEach-Object {Get-Content $_.FullName -Raw|ConvertFrom-Json}|Where-Object issue -eq 45)
    if($trials.Count -ne 4 -or @($trials|Where-Object {$_.actualModelUsage.input -ne 200}).Count){throw 'Ordinary usage samples missing'}
    $invocations=@(Get-ChildItem (Join-Path $kb 'phase-invocations') -File -Filter '*.json'|ForEach-Object {Get-Content $_.FullName -Raw|ConvertFrom-Json}|Where-Object issue -eq 45)
    if($invocations.Count -ne 4 -or @($invocations|Where-Object {$_.usage.input -ne 200 -or $_.launched -ne $true -or !$_.usageComplete}).Count){throw 'Actual invocation boundary failed to record every ordinary model call'}
    $reviewStats=@($trials|Where-Object phase -ceq 'review')
    if(@($reviewStats|Where-Object {$_.reviewDiscovery.briefAvailable -and $_.reviewDiscovery.independentOnly -eq 1}).Count -ne 1 -or @($reviewStats|Where-Object {$_.reviewDiscovery.briefAvailable -and $_.reviewDiscovery.newTotal -eq 0}).Count -ne 1){throw 'Missing review discovery evidence'}
    # Exercise a real failed dispatcher attempt and a fresh retry for that issue.
    'implement'|Set-Content "$dir/46"
    & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 46
    if((Get-Content "$dir/46") -cne 'error'){throw 'Expected first implementation failure'}
    'implement'|Set-Content "$dir/46"
    & $dispatcher -Mode Implement -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 46
    if($LASTEXITCODE -or (Get-Content "$dir/46") -cne 'agent-review'){throw 'Failed attempt handover retry failed'}
    $attemptFiles=@(Get-ChildItem (Join-Path $kb 'implementation-attempts') -Recurse -File -Filter '*.json' | Where-Object Name -ne 'latest.json' |ForEach-Object {Get-Content $_.FullName -Raw|ConvertFrom-Json}|Where-Object issue -eq 46)
    if(@($attemptFiles|Sort-Object id -Unique).Count -ne 2 -or @($attemptFiles|Where-Object state -eq 'incomplete').Count -ne 1 -or !@($attemptFiles|Where-Object {$_.state -eq 'published' -and $_.pr -eq 46}).Count){throw 'Attempt outcomes not preserved independently'}
    $failedInvocations=@(Get-ChildItem (Join-Path $kb 'phase-invocations') -File -Filter '*.json'|ForEach-Object {Get-Content $_.FullName -Raw|ConvertFrom-Json}|Where-Object issue -eq 46)
    if($failedInvocations.Count -ne 2 -or @($failedInvocations|Where-Object {$_.launched -ne $true}).Count -or @($failedInvocations|Where-Object {$null -eq $_.usage}).Count -ne 1 -or @($failedInvocations|Where-Object {$_.usage.input -eq 175}).Count -ne 1){throw 'Failed and retried invocation usage did not survive independently'}
    $priorComments=if(Test-Path "$dir/comments46"){Get-Content "$dir/comments46" -Raw}else{''}
    & $dispatcher -Mode Review -ConfigPath "$dir/config.json" -Repo fixture/project -IssueNumber 46
    if((Get-Content "$dir/46") -cne 'error'){throw 'Expected invalid review to be a technical error without ledger pilot'}
    $afterComments=if(Test-Path "$dir/comments46"){Get-Content "$dir/comments46" -Raw}else{''}
    if($afterComments -cne $priorComments -or (Test-Path "$dir/public-review46")){throw 'Invalid review attempted public publication'}
    $invalidReview=@(Get-ChildItem (Join-Path $kb 'phase-invocations') -File -Filter '*.json'|ForEach-Object {Get-Content $_.FullName -Raw|ConvertFrom-Json}|Where-Object {$_.issue -eq 46 -and $_.role -ceq 'independent-review'})
    if($invalidReview.Count -ne 1 -or $invalidReview[0].usage.input -ne 90){throw 'Invalid review discarded measured usage'}
    'PASS: real dispatcher ordinary phase handover and exact-head review correction without extra model calls'

} finally { Pop-Location }
if ($dir.StartsWith((Join-Path ([IO.Path]::GetTempPath()) 'issuepilot-')) -and (Resolve-Path -LiteralPath $dir).Path -eq $dir) {
    Remove-Item -LiteralPath $dir -Recurse -Force
}
exit 0

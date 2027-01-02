$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../quota-guard.ps1"
function Assert($Condition,[string]$Message){if(!$Condition){throw $Message}}
$now=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
function New-Observation([int]$Short=30,[int]$Weekly=30,[long]$Observed=$now) {
    $bucket=[pscustomobject]@{limitId='codex';primary=[pscustomobject]@{usedPercent=$Short;windowDurationMins=300;resetsAt=$now+300};secondary=[pscustomobject]@{usedPercent=$Weekly;windowDurationMins=10080;resetsAt=$now+1000}}
    return @{observedAt=$Observed;response=[pscustomobject]@{accountId='fixture';ordinaryUsageAllowed=$true;rateLimits=$bucket;rateLimitsByLimitId=[pscustomobject]@{codex=$bucket}}}
}
Assert (!(Get-QuotaDecision (New-Observation 94 94) $now 5)) 'Above 5 percent blocked.'
Assert ((Get-QuotaDecision (New-Observation 95 30) $now 5).resumeAt -eq $now+300) 'Exactly 5 percent permitted.'
Assert ((Get-QuotaDecision (New-Observation 30 95) $now 5).resumeAt -eq $now+1000) 'Weekly hold missed.'
Assert ((Get-QuotaDecision (New-Observation 100 99) $now 5).resumeAt -eq $now+1000) 'Both holds did not use last reset.'
Assert ((Get-QuotaDecision (New-Observation 30 30 ($now-21)) $now 5).reason -eq 'unknown') 'Stale permitted.'
$bad=New-Observation;$bad.response.rateLimits.primary.resetsAt=$now
Assert ((Get-QuotaDecision $bad $now 5).reason -eq 'unknown') 'Elapsed reset used as proof.'
$bad=New-Observation;$bad.response.rateLimits.primary.usedPercent='3'
Assert ((Get-QuotaDecision $bad $now 5).reason -eq 'unknown') 'Wrong type accepted.'
$bad=New-Observation;$bad.response.rateLimits.secondary=$null
Assert ((Get-QuotaDecision $bad $now 5).reason -eq 'unknown') 'Missing weekly permitted.'
$bad=New-Observation;$bad.response.ordinaryUsageAllowed=$false
Assert ((Get-QuotaDecision $bad $now 5).reason -eq 'headroom') 'Provider ordinary usage denial ignored.'
$bad=New-Observation;$bad.response.ordinaryUsageAllowed=$null
Assert ((Get-QuotaDecision $bad $now 5).reason -eq 'unknown') 'Unknown provider permission permitted.'
$cfg=[pscustomobject]@{codex=[pscustomobject]@{executable='test-cli';profile=$null}}
Assert ((Get-QuotaThreshold $cfg) -eq 5) 'Threshold default.'
$cfg.codex|Add-Member -NotePropertyName minimumRemainingPercent -NotePropertyValue 4
$rejected=$false;try{$null=Get-QuotaThreshold $cfg}catch{$rejected=$true}
Assert $rejected 'Unsafe lower override allowed.'
$cfg.codex.minimumRemainingPercent=5
# Actual resolver context regression: same literal command, distinct PATHs/
# tool bytes/homes/profiles. Files are inert fixtures, never executed or read
# as credentials. Restrict this filesystem fixture to Windows CI.
if($IsWindows){
    $contextRoot=Join-Path ([IO.Path]::GetTempPath()) ('quota-context-'+[guid]::NewGuid().ToString('N'))
    $null=New-Item -Type Directory $contextRoot
    $savedPath=$env:PATH;$savedCodexHome=$env:CODEX_HOME
    try{
        foreach($name in 'bin1','bin2','home1','home2'){$null=New-Item -Type Directory (Join-Path $contextRoot $name)}
        foreach($name in 'bin1','bin2'){Set-Content -LiteralPath (Join-Path $contextRoot "$name/qp-fixture.exe") -Value "inert-$name"}
        foreach($name in 'home1','home2'){
            Set-Content -LiteralPath (Join-Path $contextRoot "$name/auth.json") -Value 'disposable metadata fixture'
            Set-Content -LiteralPath (Join-Path $contextRoot "$name/config.toml") -Value '# disposable fixture'
        }
        $resolverConfig=[pscustomobject]@{codex=[pscustomobject]@{executable='qp-fixture.exe';profile=$null}}
        $env:PATH=(Join-Path $contextRoot 'bin1')+[IO.Path]::PathSeparator+$savedPath
        $env:CODEX_HOME=Join-Path $contextRoot 'home1'
        $firstContext=Get-QuotaContext $resolverConfig
        $env:PATH=(Join-Path $contextRoot 'bin2')+[IO.Path]::PathSeparator+$savedPath
        $secondContext=Get-QuotaContext $resolverConfig
        Assert ($firstContext.scope -cne $secondContext.scope -and $firstContext.executable -cne $secondContext.executable) 'Different PATH tool identity reused.'
        $env:CODEX_HOME=Join-Path $contextRoot 'home2'
        $thirdContext=Get-QuotaContext $resolverConfig
        Assert ($thirdContext.scope -cne $secondContext.scope -and $thirdContext.home -cne $secondContext.home) 'Different home reused.'
        $resolverConfig.codex.profile='fixture-profile'
        Assert ((Get-QuotaContext $resolverConfig).scope -cne $thirdContext.scope) 'Different profile reused.'
        $beforeAuth=Get-QuotaContext $resolverConfig
        Add-Content -LiteralPath (Join-Path $env:CODEX_HOME 'auth.json') -Value 'metadata revision'
        Assert ((Get-QuotaContext $resolverConfig).scope -cne $beforeAuth.scope) 'Changed auth context metadata reused.'
        'PASS: actual absolute tool identity, PATH, home, profile and auth metadata bind cache scope.'
    }finally{
        $env:PATH=$savedPath;$env:CODEX_HOME=$savedCodexHome
        foreach($name in 'bin1','bin2'){Remove-Item -LiteralPath (Join-Path $contextRoot "$name/qp-fixture.exe");Remove-Item -LiteralPath (Join-Path $contextRoot $name)}
        foreach($name in 'home1','home2'){Remove-Item -LiteralPath (Join-Path $contextRoot "$name/auth.json"),(Join-Path $contextRoot "$name/config.toml");Remove-Item -LiteralPath (Join-Path $contextRoot $name)}
        Remove-Item -LiteralPath $contextRoot
    }
}
# Load actual central functions, no live config/files or locks.
$ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../common.ps1",[ref]$null,[ref]$null)
foreach($name in 'Get-BlockingUsagePause','New-UsagePauseError','Test-UsagePauseError','Reserve-UsageProbe','Test-JobUsesPaidModel','Get-StartDeferral'){
    $definition=$ast.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    . ([scriptblock]::Create($definition.Extent.Text))
}
function Enter-UsageLock {return [IO.MemoryStream]::new()}
function Move-StateFileWithRetry($Source,$Target){Move-Item -LiteralPath $Source -Destination $Target -Force}
$locks=Join-Path ([IO.Path]::GetTempPath()) ('quota-fixture-'+[guid]::NewGuid().ToString('N'));$null=New-Item -Type Directory $locks;try{
function Read-UsagePause {return $null}
function Test-UsagePause($Record){return $false}
function Test-JobCapacity {return $true}
function Get-WorkflowPool {return ''}
function Test-CloudTriageKind {return $false}
function Test-ImplementationKind {return $false}
$script:reads=0;$script:short=95;$script:weekly=30
function Get-QuotaContext($Config){return [pscustomobject]@{executable='test-cli';home='test-home';scope=$script:scope;profile=''}}
$script:scope='test-context-a'
function Read-CodexQuota($Config,$Context=$null){$script:reads++;return New-Observation $script:short $script:weekly}
$hold=Get-BlockingUsagePause
Assert ($hold.reason -eq 'headroom') 'Scheduler missed hold.'
Assert (!(Get-BlockingUsagePause -TerminalOnly)) 'Proactive hold interrupts active task.'
foreach($kind in 'implement','review','triage','cloud-review','recover','merge-conflict'){
    $rejected=$false;try{$null=Reserve-UsageProbe}catch{$rejected=Test-UsagePauseError $_}
    Assert $rejected "Paid $kind launch not blocked."
    Assert ((Get-StartDeferral ([pscustomobject]@{Kind=$kind;Priority='normal'}) @() 'Codex' 5 3 $true $false) -eq 'Codex quota paused') "Paid $kind scheduling not blocked."
}
Assert ($script:reads -eq 1) 'Repeated low observations were not rate limited.'
foreach($kind in 'ci-gate','closed'){
    Assert (!(Test-JobUsesPaidModel $kind 'Codex')) "Deterministic $kind classified paid."
    Assert (!(Get-StartDeferral ([pscustomobject]@{Kind=$kind;Priority='normal'}) @() 'Codex' 5 3 $true $false)) "Deterministic $kind blocked."
}
$script:short=20;Remove-Item -LiteralPath (Join-Path $locks 'codex-quota-observation.json')
Assert (!(Get-BlockingUsagePause)) 'Fresh verified headroom did not resume scheduling.'
$script:short=96
$null=Reserve-UsageProbe
Assert ($script:reads -eq 2) 'Launch did not reuse fresh scheduler observation.'
$cachePath=Join-Path $locks 'codex-quota-observation.json'
$cache=Get-Content -LiteralPath $cachePath -Raw|ConvertFrom-Json
Assert ($cache.observation.response.accountId -eq 'verified-account') 'Actual account identifier leaked.'
$cache.attemptedAt=$now-16
$cache|ConvertTo-Json -Depth 10|Set-Content -LiteralPath $cachePath
$rejected=$false;try{$null=Reserve-UsageProbe}catch{$rejected=Test-UsagePauseError $_}
Assert $rejected 'Expired positive observation authorized launch.'
Assert ($script:reads -eq 3) 'Expired observation not refreshed.'
$script:scope='test-context-b';$script:short=20
$null=Reserve-UsageProbe
Assert ($script:reads -eq 4) 'Different executable/home account context reused old cache.'
'PASS: central quota threshold, every paid phase, stale/unknown, terminal distinction, deterministic CI/status, verified recovery and shared cache refresh.'
}finally{Remove-Item -LiteralPath (Join-Path $locks 'codex-quota-observation.json') -ErrorAction SilentlyContinue;Remove-Item -LiteralPath $locks -ErrorAction SilentlyContinue}
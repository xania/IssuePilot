# Read-only Codex account usage. Never invoke a model, read credentials, use a
# transcript as an authority, or assume that elapsed time alone restored quota.
function Get-QuotaThreshold($Config) {
    $value=if($Config.codex.PSObject.Properties['minimumRemainingPercent']){$Config.codex.minimumRemainingPercent}else{5}
    if(($value -isnot [int] -and $value -isnot [long]) -or $value -lt 5 -or $value -gt 99){throw 'codex.minimumRemainingPercent must be an integer from 5 to 99.'}
    return [int]$value
}
function Resolve-QuotaCli([string]$Command) {
    $resolved=Get-Command $Command -ErrorAction Stop | Select-Object -First 1
    if($resolved.CommandType -eq 'Application' -and (!$IsWindows -or [IO.Path]::GetExtension($resolved.Source) -ieq '.exe')){return $resolved.Source}
    # The official Windows npm installation exposes a PowerShell/cmd shim.
    # Resolve its exact native sibling; no arbitrary script/launcher fallback.
    if($IsWindows -and [IO.Path]::GetFileName($resolved.Source) -in 'codex.ps1','codex.cmd'){
        $arch=[Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
        $triple=switch($arch){'x64'{'x86_64-pc-windows-msvc'};'arm64'{'aarch64-pc-windows-msvc'};default{throw 'Unsupported Codex CLI arch.'}}
        $native=Join-Path (Split-Path -Parent $resolved.Source) "node_modules/@openai/codex/node_modules/@openai/codex-win32-$arch/vendor/$triple/bin/codex.exe"
        if(Test-Path -LiteralPath $native -PathType Leaf){return $native}
    }
    throw 'No supported native Codex quota CLI.'
}
$script:quotaToolHashes=@{}
function Get-QuotaFileIdentity([string]$Path,[switch]$HashContent) {
    $item=Get-Item -LiteralPath $Path -ErrorAction Stop
    if($item.PSIsContainer -or $item.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)){throw 'Uncertain quota context file.'}
    $stamp=@($item.FullName,$item.Length,$item.CreationTimeUtc.Ticks,$item.LastWriteTimeUtc.Ticks)-join '|'
    if(!$HashContent){return $stamp}
    if(!$script:quotaToolHashes.ContainsKey($stamp)){
        # Hash executable/shim bytes ONLY. Never hash/read auth or config bytes.
        $script:quotaToolHashes[$stamp]=(Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash
    }
    return "$stamp|$($script:quotaToolHashes[$stamp])"
}
function Get-QuotaContext($Config) {
    # A quota source must match the exact tool and home used for exec. A
    # bare executable name is insufficient when dispatchers have different PATHs.
    $command=Get-Command $Config.codex.executable -ErrorAction Stop | Select-Object -First 1
    $source=(Resolve-Path -LiteralPath $command.Source -ErrorAction Stop).ProviderPath
    $native=(Resolve-Path -LiteralPath (Resolve-QuotaCli $Config.codex.executable) -ErrorAction Stop).ProviderPath
    $codexHomePath=if($env:CODEX_HOME){$env:CODEX_HOME}else{Join-Path ([Environment]::GetFolderPath('UserProfile')) '.codex'}
    if(![IO.Path]::IsPathFullyQualified($codexHomePath)){throw 'Codex home cannot be bound to an absolute path.'}
    $codexHomePath=(Resolve-Path -LiteralPath $codexHomePath -ErrorAction Stop).ProviderPath
    # If an alternate API-key environment is present, account usage cannot
    # be assumed to correspond to exec. Check only name existence, no value.
    foreach($variable in 'OPENAI_API_KEY','CODEX_API_KEY','AZURE_OPENAI_API_KEY','OPENAI_BASE_URL'){
        if(Test-Path -LiteralPath "Env:$variable"){throw 'Codex account context is not verifiable.'}
    }
    $auth=Get-QuotaFileIdentity (Join-Path $codexHomePath 'auth.json') # metadata only
    $configFile=Join-Path $codexHomePath 'config.toml'
    $settings=if(Test-Path -LiteralPath $configFile){Get-QuotaFileIdentity $configFile}else{'default-config'}
    $profile=if($Config.codex.PSObject.Properties['profile']){[string]$Config.codex.profile}else{''}
    $principal=if($IsWindows){[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}else{[Environment]::UserName}
    $identity=@((Get-QuotaFileIdentity $source -HashContent),(Get-QuotaFileIdentity $native -HashContent),$codexHomePath,$profile,$principal,$auth,$settings)|ConvertTo-Json -Compress
    $scope=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($identity)))
    return [pscustomobject]@{executable=$native;home=$codexHomePath;scope=$scope;profile=$profile}
}
function Read-QuotaRpc($Process,[int]$Id,$Clock) {
    # Absolute timeout for the whole exchange. Ignore notifications, don't
    # persist their payloads or respond to server-originated requests.
    for($n=0;$n -lt 64;$n++){
        $remaining=15000-[int]$Clock.ElapsedMilliseconds
        if($remaining -le 0){throw 'Quota RPC timeout.'}
        $line=$Process.StandardOutput.ReadLineAsync()
        if(!$line.Wait($remaining) -or !$line.Result -or $line.Result.Length -gt 262144){throw 'Quota RPC response unavailable.'}
        $reply=ConvertFrom-Json $line.Result -ErrorAction Stop
        if($reply.PSObject.Properties['id'] -and $reply.id -eq $Id){
            if(!$reply.PSObject.Properties['result'] -or $reply.PSObject.Properties['error']){throw 'Quota RPC rejected.'}
            return $reply.result
        }
    }
    throw 'Quota RPC response not received.'
}
function Read-CodexQuota($Config,$Context=$null) {
    if(!$Context){$Context=Get-QuotaContext $Config}
    $exe=$Context.executable
    $info=[Diagnostics.ProcessStartInfo]::new($exe)
    $info.UseShellExecute=$false;$info.CreateNoWindow=$true
    $info.RedirectStandardInput=$true;$info.RedirectStandardOutput=$true;$info.RedirectStandardError=$true
    $info.WorkingDirectory=$PSScriptRoot
    $info.Environment['CODEX_HOME']=$Context.home
    if($Context.profile){$info.ArgumentList.Add('--profile');$info.ArgumentList.Add([string]$Context.profile)}
    # Default provider is the same configured Codex profile as actual exec.
    foreach($arg in 'app-server','--listen','stdio://'){$info.ArgumentList.Add($arg)}
    $proc=[Diagnostics.Process]::Start($info)
    if(!$proc){throw 'Quota CLI startup failed.'}
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $stderr=$proc.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
    try{
        $proc.StandardInput.WriteLine('{"id":1,"method":"initialize","params":{"clientInfo":{"name":"issuepilot-quota","version":"1"}}}')
        $proc.StandardInput.Flush()
        $initialized=Read-QuotaRpc $proc 1 $clock
        if(!$initialized.PSObject.Properties['codexHome'] -or !(Test-Path -LiteralPath $initialized.codexHome -PathType Container) -or (Resolve-Path -LiteralPath $initialized.codexHome).ProviderPath -ne $Context.home){throw 'Codex initialized using a different home.'}
        $proc.StandardInput.WriteLine('{"method":"initialized"}')
        $proc.StandardInput.WriteLine('{"id":2,"method":"account/rateLimits/read","params":{"excludeResetCreditDetails":true,"supportsLunaReserve":false}}')
        $proc.StandardInput.Flush()
        $result=Read-QuotaRpc $proc 2 $clock
        return @{response=$result;observedAt=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()}
    }finally{
        try{$proc.StandardInput.Close();if(!$proc.WaitForExit(1000)){$proc.Kill($true);$null=$proc.WaitForExit(1000)}}finally{$proc.Dispose()}
    }
}
function Read-QuotaWindow($Window,[long]$Now,[int]$Threshold) {
    foreach($name in 'usedPercent','windowDurationMins','resetsAt'){
        if(!$Window -or !$Window.PSObject.Properties[$name] -or ($Window.$name -isnot [int] -and $Window.$name -isnot [long])){throw 'Missing quota window metadata.'}
    }
    if($Window.usedPercent -lt 0 -or $Window.usedPercent -gt 100 -or $Window.windowDurationMins -le 0 -or
       $Window.windowDurationMins -gt 43200 -or $Window.resetsAt -le $Now -or $Window.resetsAt -gt ($Now+60*$Window.windowDurationMins+120)){
        throw 'Uncertain quota window or reset.'
    }
    return @{duration=$Window.windowDurationMins;reset=$Window.resetsAt;low=(100-$Window.usedPercent -le $Threshold)}
}
function Get-QuotaDecision($Observation,[long]$Now,[int]$Threshold) {
    # This is the sole percentage policy used by both scheduler and paid launch.
    try{
        if(!$Observation -or ($Observation.observedAt -isnot [int] -and $Observation.observedAt -isnot [long]) -or $Observation.observedAt -gt $Now -or $Now-$Observation.observedAt -gt 20){throw 'Uncertain quota freshness.'}
        $response=$Observation.response
        if(!$response.PSObject.Properties['accountId'] -or $response.accountId -isnot [string] -or !$response.accountId -or
           !$response.PSObject.Properties['ordinaryUsageAllowed'] -or $response.ordinaryUsageAllowed -isnot [bool]){throw 'Uncertain account quota permission.'}
        $legacy=$response.rateLimits
        if(!$legacy -or $legacy.limitId -cne 'codex'){throw 'Canonical Codex bucket unavailable.'}
        $buckets=@($legacy)
        if($response.PSObject.Properties['rateLimitsByLimitId'] -and $response.rateLimitsByLimitId){
            $ids=$response.rateLimitsByLimitId.PSObject.Properties
            if(!$ids['codex']){throw 'Codex bucket missing.'}
            foreach($id in $ids){
                if($id.Name -cne $id.Value.limitId){throw 'Quota bucket identity mismatch.'}
                $buckets+=@($id.Value)
            }
        }
        $resume=0L
        foreach($bucket in $buckets){
            $windows=@()
            foreach($field in 'primary','secondary'){
                if($bucket.PSObject.Properties[$field] -and $bucket.$field){$windows+=@(Read-QuotaWindow $bucket.$field $Now $Threshold)}
            }
            if(!$windows.Count -or ($bucket.limitId -ceq 'codex' -and (300 -notin $windows.duration -or 10080 -notin $windows.duration))){throw 'Required short/weekly quota windows absent.'}
            foreach($window in $windows){if($window.low){$resume=[Math]::Max($resume,[long]$window.reset)}}
            if(($bucket.PSObject.Properties['spendControlReached'] -and $bucket.spendControlReached -eq $true) -or
               ($bucket.PSObject.Properties['rateLimitReachedType'] -and $bucket.rateLimitReachedType)){
                $resume=[Math]::Max($resume,[long]($Now+15))
            }
        }
        if(!$response.ordinaryUsageAllowed){$resume=[Math]::Max($resume,[long]($Now+15))}
        if($resume){return @{resumeAt=$resume;probe=$null;reason='headroom'}}
        return $null
    }catch{return @{resumeAt=$Now+15;probe=$null;reason='unknown'}}
}
function ConvertTo-MinimalQuotaSnapshot($Observation) {
    $r=$Observation.response
    function Copy-QuotaBucket($Bucket){
        $copy=[ordered]@{}
        foreach($field in 'limitId','spendControlReached','rateLimitReachedType'){
            if($Bucket.PSObject.Properties[$field]){$copy[$field]=$Bucket.$field}
        }
        foreach($field in 'primary','secondary'){
            if($Bucket.PSObject.Properties[$field] -and $Bucket.$field){
                $window=[ordered]@{}
                foreach($name in 'usedPercent','windowDurationMins','resetsAt'){
                    if($Bucket.$field.PSObject.Properties[$name]){$window[$name]=$Bucket.$field.$name}
                }
                $copy[$field]=[pscustomobject]$window
            }
        }
        return [pscustomobject]$copy
    }
    $result=[ordered]@{rateLimits=Copy-QuotaBucket $r.rateLimits}
    if($r.PSObject.Properties['accountId'] -and $r.accountId -is [string] -and $r.accountId){$result.accountId='verified-account';$result.accountContext=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($r.accountId)))}
    if($r.PSObject.Properties['ordinaryUsageAllowed']){$result.ordinaryUsageAllowed=$r.ordinaryUsageAllowed}
    if($r.PSObject.Properties['rateLimitsByLimitId'] -and $r.rateLimitsByLimitId){
        $map=[ordered]@{}
        foreach($bucket in $r.rateLimitsByLimitId.PSObject.Properties){$map[$bucket.Name]=Copy-QuotaBucket $bucket.Value}
        $result.rateLimitsByLimitId=[pscustomobject]$map
    }
    return @{response=[pscustomobject]$result;observedAt=$Observation.observedAt}
}
function Get-ObservedQuotaHold($Config,[long]$NotBefore=0,$Context=$null) {
    # Both scheduler and launch hold the same existing machine-wide usage
    # lock, and consume one bounded trusted observation. A cached response
    # may never become a positive result merely because time/reset elapsed.
    $now=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $threshold=Get-QuotaThreshold $Config
    $cachePath=Join-Path $locks 'codex-quota-observation.json'
    try{if(!$Context){$Context=Get-QuotaContext $Config};$scope=$Context.scope}catch{return @{resumeAt=$now+15;probe=$null;reason='unknown'}}
    $cache=$null
    try{
        if(Test-Path -LiteralPath $cachePath){$cache=Get-Content -LiteralPath $cachePath -Raw | ConvertFrom-Json -ErrorAction Stop}
        if($cache -and ($cache.scope -cne $scope -or $cache.attemptedAt -isnot [long] -or $now -lt $cache.attemptedAt -or
            $now-$cache.attemptedAt -ge 15 -or ($NotBefore -and $cache.attemptedAt -lt $NotBefore))){$cache=$null}
        if($cache -and $cache.observation){
            # Refresh immediately at either known window reset rather than
            # treating elapsed time as success or waiting out the cache TTL.
            $snapshot=$cache.observation.response
            if(!$snapshot.PSObject.Properties['accountContext'] -or $snapshot.accountContext -cnotmatch '^[A-F0-9]{64}$'){throw 'Cached account context invalid.'}
            $buckets=@($snapshot.rateLimits)
            if($snapshot.PSObject.Properties['rateLimitsByLimitId']){$buckets+=@($snapshot.rateLimitsByLimitId.PSObject.Properties.Value)}
            foreach($bucket in $buckets){
                foreach($field in 'primary','secondary'){
                    if($bucket.PSObject.Properties[$field] -and $bucket.$field -and $bucket.$field.resetsAt -le $now){$cache=$null}
                }
            }
        }
    }catch{$cache=$null}
    if(!$cache){
        $observation=$null
        try{
            $observation=ConvertTo-MinimalQuotaSnapshot (Read-CodexQuota $Config $Context)
            if((Get-QuotaContext $Config).scope -cne $Context.scope){$observation=$null}
        }catch{$observation=$null}
        $cache=[pscustomobject]@{scope=$scope;attemptedAt=$now;observation=$observation}
        $temp="$cachePath.$PID.$([guid]::NewGuid().ToString('N')).tmp"
        try{
            $cache|ConvertTo-Json -Depth 10 -Compress|Set-Content -LiteralPath $temp -Encoding utf8
            Move-StateFileWithRetry $temp $cachePath
        }catch{return @{resumeAt=$now+15;probe=$null;reason='unknown'}}finally{Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue}
    }
    return Get-QuotaDecision $cache.observation ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) $threshold
}
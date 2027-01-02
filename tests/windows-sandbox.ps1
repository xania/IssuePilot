# Unit tests for native Windows backend selection; no actual Codex or elevation.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$source=Join-Path $PSScriptRoot '../common.ps1'
$tokenList=$null;$parseErrors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($source,[ref]$tokenList,[ref]$parseErrors)
if($parseErrors.Count){throw ($parseErrors|Out-String)}
foreach($name in 'Get-ConfiguredWindowsSandbox','Get-WindowsSandboxArguments','Get-AgentArguments','Set-ProcessEnvironmentOverrides','Set-LocalAgentEnvironment','Invoke-WindowsSandboxProbe','Assert-LocalSandboxReady'){
    $function=$ast.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    if(!$function){throw "Missing function $name"}
    . ([scriptblock]::Create($function.Extent.Text))
}
if ((Get-ConfiguredWindowsSandbox ([pscustomobject]@{})) -ne '' -or (Get-ConfiguredWindowsSandbox ([pscustomobject]@{windowsSandbox=$null})) -ne '') {throw 'Legacy/default configuration changed'}
foreach($backend in 'mxc','elevated'){
    if ((Get-ConfiguredWindowsSandbox ([pscustomobject]@{windowsSandbox=$backend})) -cne $backend) {throw 'Supported explicit backend rejected'}
}
foreach($backend in @('unelevated','danger-full-access','',42,$false)){
    $failed=$false
    try { $null=Get-ConfiguredWindowsSandbox ([pscustomobject]@{windowsSandbox=$backend}) } catch { $failed=$true }
    if(!$failed){throw 'Unsafe or invalid backend accepted'}
}
$cfg=[pscustomobject]@{codex=[pscustomobject]@{executable='not-a-real-codex';profile=$null}}
$settings=[pscustomobject]@{model='fixture';reasoningEffort='medium'}
$localModel='fixture-local:4b'
$windowsSandbox='mxc'
foreach($selectedProvider in 'Ollama','Codex'){
    foreach($sandbox in 'read-only','workspace-write'){
        $arguments=Get-AgentArguments $settings $sandbox 'report' 'worktree'
        $joined=$arguments -join ' '
        if($joined -notmatch "-a never" -or $joined -notmatch "--sandbox $sandbox" -or $joined -match 'danger-full-access') {throw 'Approval or permission profile changed'}
        if($IsWindows -and @($arguments|Where-Object {$_ -ceq 'windows.sandbox="mxc"'}).Count -ne 1){throw 'Strict MXC not passed to both providers'}
        if(!$IsWindows -and $joined -match 'windows.sandbox'){throw 'Windows option leaked onto another OS'}
        if($selectedProvider -eq 'Ollama' -and ($joined -notmatch '--oss --local-provider ollama --ignore-user-config' -or $joined -notmatch '--web-search disabled')){throw 'Local-only settings changed'}
        if($selectedProvider -eq 'Codex' -and $joined -match '--oss'){throw 'Hosted inference was redirected'}
    }
}
if($IsWindows){
    $windowsSandbox=''
    $selectedProvider='Ollama'
    if('windows.sandbox="elevated"' -cnotin (Get-AgentArguments $settings 'workspace-write' 'report' 'worktree')){throw 'Legacy local elevated default lost'}
    $selectedProvider='Codex'
    if((Get-AgentArguments $settings 'workspace-write' 'report' 'worktree') -match 'windows.sandbox'){throw 'Legacy hosted config unexpectedly overridden'}
}
# Per-child environment overrides must not modify the parent process or share auth.
function Get-LocalAgentEnvironmentOverrides {
    return @{CODEX_HOME='fixture-local-home';CODEX_OSS_BASE_URL='http://127.0.0.1:11434/v1';OLLAMA_NO_CLOUD='1';OPENAI_API_KEY=$null;AZURE_OPENAI_API_KEY=$null;CODEX_API_KEY=$null}
}
$selectedProvider='Ollama'
$parentHome=[Environment]::GetEnvironmentVariable('CODEX_HOME','Process')
$info=[Diagnostics.ProcessStartInfo]::new('not-started')
$info.Environment['CODEX_HOME']='fixture-hosted-home'
foreach($key in 'OPENAI_API_KEY','AZURE_OPENAI_API_KEY','CODEX_API_KEY'){ $info.Environment[$key]='fixture-secret-not-real' }
Set-LocalAgentEnvironment $info
if($info.Environment['CODEX_HOME'] -ne 'fixture-local-home' -or $info.Environment['OLLAMA_NO_CLOUD'] -ne '1'){throw 'Local home isolation lost'}
foreach($key in 'OPENAI_API_KEY','AZURE_OPENAI_API_KEY','CODEX_API_KEY'){if($info.Environment.ContainsKey($key)){throw 'Cloud key was not removed from child'}}
if([Environment]::GetEnvironmentVariable('CODEX_HOME','Process') -ne $parentHome){throw 'Parent process environment was changed'}
function Get-LocalAgentShell { return 'fixture-shell' }
$script:calls=@()
$script:failProbe=$false
function Invoke-SandboxProbeProcess([string] $ProviderName,[string[]] $Arguments){
    $script:calls += [pscustomobject]@{Provider=$ProviderName;Profile=$Arguments[[array]::IndexOf($Arguments,'--permission-profile')+1];Args=$Arguments}
    if($script:failProbe){return [pscustomobject]@{ExitCode=1000002;Output='';Diagnostic='fixture'}}
    return [pscustomobject]@{ExitCode=0;Output='ISSUEPILOT_SANDBOX_OK';Diagnostic=''}
}
if($IsWindows){
    $windowsSandbox='mxc'
    $selectedProvider='Ollama'
    Assert-LocalSandboxReady -IncludeCodex
    if(($calls|ForEach-Object {"$($_.Provider)/$($_.Profile)"}) -join ',' -cne 'Ollama/:read-only,Ollama/:workspace,Codex/:read-only,Codex/:workspace'){throw 'Not all possible provider/profile combinations preflighted'}
    foreach($call in $calls){if('windows.sandbox="mxc"' -cnotin $call.Args -or '--include-managed-config' -notin $call.Args -or 'windows.sandbox="elevated"' -in $call.Args){throw 'MXC probe did not fail closed'}}
    $script:calls=@()
    Assert-LocalSandboxReady
    if($calls.Count -ne 2 -or @($calls|Where-Object Provider -ne 'Ollama').Count){throw 'Strict local run probed the hosted home'}
    $script:calls=@();$selectedProvider='Codex'
    Assert-LocalSandboxReady
    if($calls.Count -ne 2 -or @($calls|Where-Object Provider -ne 'Codex').Count){throw 'Hosted-only preflight selected a local provider'}
    $script:calls=@();$selectedProvider='Ollama';$script:failProbe=$true
    $message='';try{Assert-LocalSandboxReady -IncludeCodex}catch{$message=$_.Exception.Message}
    if($calls.Count -ne 1 -or $message -notmatch 'No issues claimed. No legacy fallback attempted.'){throw 'Failed MXC probe proceeded or silently fell back'}
}
'PASS: explicit native backend config, both provider/profile flags, isolated child auth, fail-closed strict preflight'
# Exercise the real dispatcher child-launcher in an isolated native process.
# The executable is a harmless fixture, never Codex or a sandbox replacement.
& {
    . (Join-Path $PSScriptRoot '../sandbox-probe-policy.ps1')
    foreach($name in 'Read-BoundedSandboxOutput','Invoke-SandboxProbeProcess'){
        $definition=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
        . ([scriptblock]::Create($definition.Extent.Text.Replace('$PSScriptRoot','$dispatcherRoot')))
    }
    $fixtureDir=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-no-model-probe-'+[guid]::NewGuid().ToString('N'))
    $null=New-Item -ItemType Directory $fixtureDir
    try{
        $shim=Join-Path $fixtureDir 'probe-fixture.ps1'
        $candidateDir=(New-Item -ItemType Directory (Join-Path $fixtureDir 'candidate')).FullName
        $marker=Join-Path $fixtureDir 'invoked.txt'
        $markerLiteral="'"+$marker.Replace("'","''")+"'"
        @"
[IO.File]::AppendAllText($markerLiteral,'invoked'+[Environment]::NewLine)
if(`$args[0] -cne 'sandbox'){throw 'Unexpected fixture command'}
if(`$args[2] -cnotin ':read-only',':workspace'){throw 'Missing fixture profile'}
if(`$args -cnotcontains '--include-managed-config' -or `$args -cnotcontains 'windows.sandbox="mxc"'){throw 'Missing fixture strict flags'}
'ISSUEPILOT_SANDBOX_OK'
exit 0
"@|Set-Content -LiteralPath $shim
        $cfg=[pscustomobject]@{codex=[pscustomobject]@{executable=$shim;profile=$null}}
        $dispatcherRoot=(Resolve-Path (Join-Path $PSScriptRoot '..')).Path

        $shell=(Get-Process -Id $PID).Path
        $argsList=@('sandbox','--permission-profile',':read-only','--include-managed-config','-c','windows.sandbox="mxc"','-C',$candidateDir,'--',$shell,'-NoProfile','-Command','Write-Output "ISSUEPILOT_SANDBOX_OK"')
        $request=[pscustomobject]@{head='fixture-outer-request'}
        $script:callbackCount=0
        $result=Invoke-SandboxProbeProcess Codex $argsList -TimeoutSeconds 30 -MaxOutputCharacters 4096 -MaxDiagnosticCharacters 4096 -BeforeStart {
            if($request.head -cne 'fixture-outer-request'){throw 'Caller Request was shadowed by temporary path'}
            $script:callbackCount++
        }
        if($result.ExitCode -ne 0 -or $result.Output.Trim() -cne 'ISSUEPILOT_SANDBOX_OK' -or $script:callbackCount -ne 1 -or @(Get-Content -LiteralPath $marker).Count -ne 1){throw ('Real no-model probe transport or callback failed: '+$result.Output+' '+$result.Diagnostic)}
        $invalid=@()
        $invalid+=,(@('exec')+$argsList[1..($argsList.Count-1)])
        $invalid+=,(@($argsList[0..3])+@('--model','fixture')+@($argsList[4..($argsList.Count-1)]))
        foreach($bad in $invalid){
            $rejected=$false
            try{$r=Invoke-SandboxProbeProcess Codex ([string[]]$bad) -TimeoutSeconds 30;$rejected=$r.ExitCode -ne 0}catch{$rejected=$true}
            if(!$rejected -or @(Get-Content -LiteralPath $marker).Count -ne 1){throw 'No-model path accepted model or untrusted override'}
        }
        $modelRequest=Join-Path $fixtureDir 'model-without-lease.json'
        @{kind='sandbox-probe';executable=$shim;arguments=$argsList;prompt=''}|ConvertTo-Json -Depth 5|Set-Content -LiteralPath $modelRequest
        & $shell -NoProfile -File (Join-Path $dispatcherRoot 'agent.ps1') $modelRequest 2>&1|Out-Null
        if($LASTEXITCODE -eq 0 -or @(Get-Content -LiteralPath $marker).Count -ne 1){throw 'Agent wrapper bypassed model lease via probe kind'}
        # Child launch consumes only bound pipe bytes, never a reopened JSON path.
        $hash=(Get-FileHash -LiteralPath $shim -Algorithm SHA256).Hash
        $payload=@{kind='sandbox-probe';executable=$shim;executableHash=$hash;excludedRoots=@($candidateDir);arguments=$argsList;prompt=''}|ConvertTo-Json -Depth 5 -Compress
        $digest=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($payload)))
        function Invoke-TamperedProbe($body,$expectedDigest,$exe,$exeHash){
            $si=[Diagnostics.ProcessStartInfo]::new($shell)
            $si.UseShellExecute=$false;$si.CreateNoWindow=$true
            $si.RedirectStandardInput=$si.RedirectStandardOutput=$si.RedirectStandardError=$true
            $si.StandardInputEncoding=[Text.UTF8Encoding]::new($false)
            foreach($a in '-NoProfile','-File',(Join-Path $dispatcherRoot 'sandbox-probe.ps1'),$expectedDigest,$exe,$exeHash){$si.ArgumentList.Add($a)}
            $proc=[Diagnostics.Process]::Start($si)
            try{
                $proc.StandardInput.Write($body);$proc.StandardInput.Close()
                $out=$proc.StandardOutput.ReadToEndAsync();$err=$proc.StandardError.ReadToEndAsync()
                if(!$proc.WaitForExit(15000)){throw 'Rejected probe did not exit'}
                if(!$out.Wait(5000) -or !$err.Wait(5000)){throw 'Rejected probe output incomplete'}
                return [pscustomobject]@{code=$proc.ExitCode;diagnostic=$err.Result}
            }finally{if(!$proc.HasExited){$proc.Kill($true);$proc.WaitForExit()};$proc.Dispose()}
        }
        $tampered=Invoke-TamperedProbe ($payload+' ') $digest $shim $hash
        if($tampered.code -eq 0 -or $tampered.diagnostic -notmatch 'digest did not match'){throw 'Tampered request was not rejected by binding'}
        $candidateShim=Join-Path $candidateDir 'candidate-cli.ps1'
        Copy-Item -LiteralPath $shim -Destination $candidateShim
        $cfg.codex.executable=$candidateShim
        $denied=$false
        try{$null=Invoke-SandboxProbeProcess Codex $argsList -TimeoutSeconds 30}catch{$denied=$_.Exception.Message -match 'inside mutable'}
        if(!$denied){throw 'Dispatcher accepted candidate-controlled executable'}
        # Even a well-formed digest cannot approve a mutable candidate CLI.
        $badHash=(Get-FileHash -LiteralPath $candidateShim -Algorithm SHA256).Hash
        $candidatePayload=@{kind='sandbox-probe';executable=$candidateShim;executableHash=$badHash;excludedRoots=@($candidateDir);arguments=$argsList;prompt=''}|ConvertTo-Json -Depth 5 -Compress
        $candidateDigest=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($candidatePayload)))
        $bad=Invoke-TamperedProbe $candidatePayload $candidateDigest $candidateShim $badHash
        if($bad.code -eq 0 -or $bad.diagnostic -notmatch 'inside mutable'){throw 'Child accepted candidate-controlled executable'}
        $cfg.codex.executable=$shim
        $changed=Invoke-SandboxProbeProcess Codex $argsList -TimeoutSeconds 30 -BeforeStart {Add-Content -LiteralPath $shim '# changed after identity snapshot'}
        if($changed.ExitCode -eq 0 -or $changed.Diagnostic -notmatch 'CLI changed'){throw 'Executable identity changed after prelaunch validation but was invoked'}
        if(@(Get-Content -LiteralPath $marker).Count -ne 1){throw 'Rejected probe invoked fixture executable'}
        'PASS: actual native no-model wrapper, bound stdin, trusted CLI identity and callback request identity; tamper, candidate CLI, model/no-lease and unsafe probe flags rejected'
    }finally {
        foreach($name in 'probe-fixture.ps1','invoked.txt','model-without-lease.json'){
            $file=Join-Path $fixtureDir $name
            if(Test-Path -LiteralPath $file){Remove-Item -LiteralPath $file}
        }
        if($candidateDir){
            $candidateShim=Join-Path $candidateDir 'candidate-cli.ps1';if(Test-Path -LiteralPath $candidateShim){Remove-Item -LiteralPath $candidateShim}
            Remove-Item -LiteralPath $candidateDir
        }
        Remove-Item -LiteralPath $fixtureDir
    }
}

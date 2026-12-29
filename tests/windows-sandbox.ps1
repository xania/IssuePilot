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
$resumeSettings=[pscustomobject]@{
    PSTypeName='ReadyPilot.Resume'; threadId=[guid]::NewGuid()
    model=$settings.model; reasoningEffort=$settings.reasoningEffort
}
$selectedProvider='Codex'
$resumeArgs=Get-AgentArguments $resumeSettings 'workspace-write' 'report' 'worktree'
$freshArgs=Get-AgentArguments $settings 'workspace-write' 'report' 'worktree'
if (($resumeArgs -join ' ') -cne (($freshArgs[0..($freshArgs.Count-2)] -join ' ') + " resume $($resumeSettings.threadId) -")) {
    throw 'Compatible Resume must keep the same sandbox, approvals, worktree and model and target the explicit thread'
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

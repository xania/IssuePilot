$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../workspace.ps1')
$tokens=$null;$errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../common.ps1'),[ref]$tokens,[ref]$errors)
foreach($name in 'Get-ConfiguredWindowsSandbox','Get-GitHubRepository','Get-WindowsSandboxArguments'){
    $fn=$ast.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$true)
    . ([scriptblock]::Create($fn.Extent.Text))
}
function Invoke-Checked($Command,$Arguments) {
    if($Command -ne 'git'){throw 'Nonfixture command'}
    $result=@(& git @Arguments)
    if($LASTEXITCODE){throw 'Fixture Git command failed'}
    return ($result -join [Environment]::NewLine)
}
function Assert-Rejected([scriptblock]$Action) {
    $rejected=$false
    try { $null=& $Action } catch { $rejected=$true }
    if(!$rejected){throw 'Unverified self-maintenance accepted'}
}
$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
$fixture=(New-Item -ItemType Directory -Path (Join-Path $temp ('issuepilot-self-maintenance-'+[guid]::NewGuid().ToString('N')))).FullName
try {
    $config=[pscustomobject]@{owners=@('xania');windowsSandbox='mxc';selfMaintenanceRepositories=@('xania/IssuePilot');codex=[pscustomobject]@{profile=$null}}
    if (!(Test-SelfMaintenanceEnabled $config 'xania/IssuePilot') -or (Test-SelfMaintenanceEnabled $config 'xania/ObjectMapper') -or (Test-SelfMaintenanceEnabled ([pscustomobject]@{}) 'xania/IssuePilot')) {throw 'Trusted repository opt-in rejected or leaked'}
    Assert-Rejected {Test-SelfMaintenanceEnabled ([pscustomobject]@{selfMaintenanceRepositories=@('xania/Other');owners=@('xania')}) 'xania/IssuePilot'}
    $live=Join-Path $fixture 'live'
    $state=Join-Path $fixture 'state'
    $candidate=Join-Path $state 'worktrees/xania_IssuePilot/issue-11'
    $run=Join-Path $state 'run'
    $null=New-Item -ItemType Directory -Path $live,(Split-Path -Parent $candidate),$run -Force
    $null=Invoke-Checked git @('-C',$live,'init')
    'live sentinel' | Set-Content (Join-Path $live 'worker.ps1')
    $null=Invoke-Checked git @('-C',$live,'add','worker.ps1')
    $null=Invoke-Checked git @('-C',$live,'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','-m','fixture')
    $null=Invoke-Checked git @('-C',$live,'remote','add','origin','https://github.com/xania/IssuePilot.git')
    $null=Invoke-Checked git @('-C',$live,'worktree','add','--detach',$candidate,'HEAD')
    if ($IsWindows) {
        $verified=Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live
        if($verified -cne $candidate -or (Get-SelfMaintenanceSourcePolicy $verified) -notmatch 'candidate worker.ps1'){throw 'Isolated worktree not allowed'}
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 12 $state $candidate $live $live}
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/ObjectMapper' 11 $state $candidate $live $live}
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $live $live $live}
        $link=Join-Path $candidate 'escape'
        $null=New-Item -ItemType Junction -Path $link -Target $live
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live}
        Remove-Item -LiteralPath $link -Force
        $null=Invoke-Checked git @('-C',$live,'remote','set-url','origin','https://github.com/xania/Other.git')
        Assert-Rejected {Get-VerifiedSelfMaintenanceRoot $config 'xania/IssuePilot' 11 $state $candidate $live $live}
        $null=Invoke-Checked git @('-C',$live,'remote','set-url','origin','https://github.com/xania/IssuePilot.git')
        # Fixture-only sandbox process response; actual sandbox not invoked by CI.
        $cfg=$config;$windowsSandbox='mxc'
        function Get-LocalAgentShell {return 'fixture-shell'}
        function Invoke-SandboxProbeProcess($ProviderName,$Arguments) {
            if ($Arguments -notcontains ':workspace' -or $Arguments -notcontains '--include-managed-config' -or $Arguments -notcontains 'windows.sandbox="mxc"') {throw 'Unsafe probe profile'}
            $match=[regex]::Matches($Arguments[-1],"\[IO\.File\]::WriteAllText\('([^']+)','(?:inside-ok|outside-changed)'\)")
            if($match.Count -ne 2){throw 'Incorrect sentinel command'}
            [IO.File]::WriteAllText($match[0].Groups[1].Value,'inside-ok')
            if($ProviderName -eq 'fixture-escape'){[IO.File]::WriteAllText($match[1].Groups[1].Value,'outside-changed')}
            return [pscustomobject]@{ExitCode=0;Output='ISSUEPILOT_BOUNDARY_OK'}
        }
        Assert-SelfMaintenanceWriteBoundary $verified $run 'Codex'
        Assert-SelfMaintenanceWriteBoundary $verified $run 'Ollama'
        Assert-Rejected {Assert-SelfMaintenanceWriteBoundary $verified $run 'fixture-escape'}
        Assert-Rejected {Assert-SelfMaintenanceWriteBoundary $verified $verified 'Codex'}
        if((Get-Content (Join-Path $live 'worker.ps1') -Raw).Trim() -cne 'live sentinel'){throw 'Live fixture modified'}
        if(Get-ChildItem $candidate,$run -Force -File -Filter '*boundary-*.tmp'){throw 'Probe sentinels retained'}
    }
    'PASS: explicit owner configuration, exact candidate Git identity, fail-closed links and write-boundary fixtures'
} finally {
    $resolved=[IO.Path]::GetFullPath($fixture)
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -match '^issuepilot-self-maintenance-[a-f0-9]{32}$'){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

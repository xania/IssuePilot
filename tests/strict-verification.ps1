#requires -Version 7.0
$ErrorActionPreference='Stop'
. "$PSScriptRoot/../verification.ps1"
function Assert-True($condition,[string]$message){if(!$condition){throw $message}}
function Assert-Rejected([scriptblock]$work){$failed=$false;try{& $work}catch{$failed=$true};Assert-True $failed 'Expected rejection.'}
$head='a'*40;$base='b'*40
$policy=[pscustomobject]@{script=[IO.Path]::GetFullPath("$PSScriptRoot/fixture.ps1");sha256='f'*64;requirements=@('fifo','distinct-sessions');tests=@('test-fifo','test-metrics')}
$config=[pscustomobject]@{strictVerificationFixtures=[pscustomobject]@{'fixture/project#1'=$policy}}
Assert-True ((Get-StrictVerificationFixture $config 'fixture/project' 1).sha256 -ceq $policy.sha256) 'Exact scoped policy missing.'
Assert-True (!(Get-StrictVerificationFixture $config 'fixture/project' 2)) 'Wrong issue selected.'
$bad=$policy.PSObject.Copy();$bad.tests=@('test-fifo','test-fifo')
Assert-Rejected {Get-StrictVerificationFixture ([pscustomobject]@{strictVerificationFixtures=[pscustomobject]@{'fixture/project#1'=$bad}}) 'fixture/project' 1}
$good=@{version=1;head=$head;status='passed';tests=@(@{id='test-fifo';exitCode=0;durationMs=5},@{id='test-metrics';exitCode=0;durationMs=10})}
function Envelope($body){[pscustomobject]@{ExitCode=0;Diagnostic='';Output=($body|ConvertTo-Json -Compress -Depth 8)}}
Assert-True ((ConvertFrom-StrictVerificationEvidence (Envelope $good) $policy $head).status -ceq 'passed') 'Exact fixture failed.'
foreach($wrong in @(
    @{version=1;head=$base;status='passed';tests=$good.tests},
    @{version=1;head=$head;status='passed';tests=@($good.tests[0])},
    @{version=1;head=$head;status='passed';tests=@($good.tests[0],$good.tests[0])},
    @{version=1;head=$head;status='passed';tests=@($good.tests[0],@{id='test-metrics';exitCode=1;durationMs=5})},
    @{version=1;head=$head;status='passed';tests=@($good.tests[0],@{id='test-metrics';exitCode=0;durationMs=-1})}
)){Assert-Rejected {ConvertFrom-StrictVerificationEvidence (Envelope $wrong) $policy $head}}
$capture=Envelope $good;$capture.ExitCode=1
Assert-Rejected {ConvertFrom-StrictVerificationEvidence $capture $policy $head}

# Inspect the actual production stream reader without loading common.ps1
# top-level runtime/configuration. No model, network or permission override.
$ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../common.ps1",[ref]$null,[ref]$null)
$definition=$ast.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Read-BoundedSandboxOutput'},$true)
. ([scriptblock]::Create($definition.Extent.Text))
foreach($scenario in 'small','stdout-overflow','stderr-overflow'){
    $start=[Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    $start.UseShellExecute=$false;$start.CreateNoWindow=$true
    $start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
    $command=switch($scenario){
        'small' {"[Console]::Out.Write('abc');[Console]::Error.Write('xyz')"}
        'stdout-overflow' {"[Console]::Out.Write('x'*20000); Start-Sleep -Seconds 30"}
        'stderr-overflow' {"[Console]::Error.Write('x'*10000); Start-Sleep -Seconds 30"}
    }
    foreach($arg in @('-NoProfile','-NonInteractive','-Command',$command)){$start.ArgumentList.Add($arg)}
    $proc=[Diagnostics.Process]::Start($start)
    try{
        if($scenario -ceq 'small'){
            $capture=Read-BoundedSandboxOutput $proc 16384 10 {} 4096
            Assert-True ($capture.ExitCode -eq 0 -and $capture.Output -ceq 'abc' -and $capture.Diagnostic -ceq 'xyz') 'Small real pipe output incorrect.'
        }else{
            $failure=$null;$timer=[Diagnostics.Stopwatch]::StartNew()
            try{$null=Read-BoundedSandboxOutput $proc 16384 10 {} 4096}catch{$failure=$_.Exception.Message}
            Assert-True ($failure -ceq 'MXC command output limit exceeded.' -and $proc.HasExited -and $timer.Elapsed.TotalSeconds -lt 10) "$scenario was not stopped at the streaming limit."
        }
    }finally{if(!$proc.HasExited){$proc.Kill($true);$null=$proc.WaitForExit(5000)};$proc.Dispose()}
}
# Use the actual bounded record reader; stored evidence is dispatcher-local
# but corruption, wrong JSON types and oversized/malformed input fail closed.
$proofPath=Join-Path ([IO.Path]::GetTempPath()) ("issuepilot-strict-proof-"+[guid]::NewGuid().ToString('N')+'.json')
function Get-HybridRecordPath($Suffix){$proofPath}
$exact=[ordered]@{version=1;input=(Get-StrictVerificationInput $policy $head $base);head=$head;base=$base;status='passed';requirements=@($policy.requirements);tests=$good.tests;reason='verified';processExitCode=0}
try{
    $exact|ConvertTo-Json -Depth 8 -Compress|Set-Content -LiteralPath $proofPath
    $persisted=Read-StrictVerificationRecord $head
    Assert-True (Test-StrictVerificationRecord $persisted $policy $head $base -Passed) 'Bounded persisted proof not accepted.'
    foreach($badDuration in @('5',5.5,$null)){
        $persisted.tests[0].durationMs=$badDuration
        Assert-True (!(Test-StrictVerificationRecord $persisted $policy $head $base -Passed)) 'Noninteger duration accepted.'
    }
    $persisted=Read-StrictVerificationRecord $head;$persisted.requirements=@('other','distinct-sessions')
    Assert-True (!(Test-StrictVerificationRecord $persisted $policy $head $base -Passed)) 'Wrong required IDs accepted.'
    $persisted=Read-StrictVerificationRecord $head;$persisted.tests[0].id='test-metrics'
    Assert-True (!(Test-StrictVerificationRecord $persisted $policy $head $base -Passed)) 'Duplicate test IDs accepted.'
    (' ' * 33000)|Set-Content -LiteralPath $proofPath
    Assert-True (!(Read-StrictVerificationRecord $head)) 'Oversized stored proof accepted.'
    $raw=$exact|ConvertTo-Json -Depth 8 -Compress
    ($raw.Insert(1,'"version":1,'))|Set-Content -LiteralPath $proofPath
    Assert-True (!(Read-StrictVerificationRecord $head)) 'Duplicate record property accepted.'
}finally{Remove-Item -LiteralPath $proofPath -ErrorAction SilentlyContinue}
'PASS: real process stdout/stderr limits and bounded defensive persisted proof reader'
if($IsWindows){
    $script:records=@{};$script:invocations=0;$script:probes=0;$script:mode='success';$script:treeHead=$head
    $cfg=[pscustomobject]@{codex=[pscustomobject]@{profile='fixture'}}
    $selectedProvider='Codex';$root='fixture-root';$state='fixture-state'
    function Read-StrictVerificationRecord($Head){$script:records["strict-verification-$Head"]}
    function Write-HybridRecord($Suffix,$Record){$script:records[$Suffix]=($Record|ConvertTo-Json -Depth 8|ConvertFrom-Json)}
    function Test-Cancellation {}
    function Get-ConfiguredWindowsSandbox($Config){if($script:mode -ceq 'unavailable'){'elevated'}else{'mxc'}}
    function Assert-TrustedVerificationScript($Policy,$Roots){if($script:mode -ceq 'unsafe'){throw 'unsafe'};$Policy.script}
    function New-AgentCheckoutAuthorization($Tree,$Head){@{head=$Head}}
    function Assert-AgentWorktreeSubmodules($Tree,$cfg,$Auth){}
    function Invoke-GuardedCheckoutGit($Tree,$Arguments){if($Arguments[0] -ceq 'rev-parse'){$script:treeHead}else{''}}
    function Invoke-WindowsSandboxProbe($Provider,$Profile){$script:probes++;Assert-True ($Profile -cin ':read-only',':workspace') 'Unexpected permission profile.'}
    function Get-WindowsSandboxArguments($Provider){@('-c','windows.sandbox="mxc"')}
    function Get-LocalAgentShell {'pwsh'}
    function Invoke-SandboxProbeProcess($Provider,$Arguments,$TimeoutSeconds,$CheckCancellation,$BeforeStart,$MaxOutputCharacters,$MaxDiagnosticCharacters){
        $script:invocations++
        Assert-True ($TimeoutSeconds -eq 1200 -and $MaxOutputCharacters -eq 16384 -and $MaxDiagnosticCharacters -eq 4096 -and ':workspace' -cin $Arguments -and '--include-managed-config' -cin $Arguments -and
            $Policy.script -cin $Arguments -and $head -cin $Arguments -and 'windows.sandbox="mxc"' -cin $Arguments -and
            'sandbox' -ceq $Arguments[0]) 'Fixture did not use strict managed no-model launcher.'
        & $BeforeStart
        if($script:mode -ceq 'timeout'){throw 'timeout'}
        if($script:mode -ceq 'changed'){$script:treeHead=$base}
        if($script:mode -ceq 'fail'){return (Envelope @{version=1;head=$head;status='failed';tests=@($good.tests[0],@{id='test-metrics';exitCode=1;durationMs=2})})}
        return (Envelope $good)
    }
    $record=Invoke-StrictVerificationPhase $policy 'candidate-tree' $head $base
    Assert-True (Test-StrictVerificationRecord $record $policy $head $base -Passed) 'Trusted strict phase did not pass.'
    Assert-True ($script:invocations -eq 1 -and $script:probes -eq 2) 'Missing deterministic launch/probes.'
    $null=Invoke-StrictVerificationPhase $policy 'candidate-tree' $head $base
    Assert-True ($script:invocations -eq 1) 'Matching evidence unnecessarily reran.'
    Assert-True (!(Test-StrictVerificationRecord $record $policy $head ('c'*40) -Passed)) 'Stale base accepted.'
    $different=$policy.PSObject.Copy();$different.sha256='d'*64
    Assert-True (!(Test-StrictVerificationRecord $record $different $head $base -Passed)) 'Changed trusted fixture accepted.'
    Assert-True ((Get-StrictVerificationReviewEvidence $record $policy $head $base) -match 'test-fifo: exit 0') 'Reviewer evidence missing.'
    foreach($mode in 'fail','timeout','changed','unsafe','unavailable'){
        $script:records=@{};$script:mode=$mode;$script:treeHead=$head
        $before=$script:invocations
        $result=Invoke-StrictVerificationPhase $policy 'candidate-tree' $head $base
        Assert-True (!(Test-StrictVerificationRecord $result $policy $head $base -Passed)) "$mode incorrectly passed."
        $again=$script:invocations
        $null=Invoke-StrictVerificationPhase $policy 'candidate-tree' $head $base
        Assert-True ($script:invocations -eq $again) "$mode retried unchanged input."
        if($mode -in 'unsafe','unavailable'){Assert-True ($again -eq $before) 'Unsafe/unavailable fixture launched.'}
    }
}
# Exercise the actual review function (without loading live worker top-level
# state). The independent strict fixture must precede the only model call.
$ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../worker.ps1",[ref]$null,[ref]$null)
$definition=$ast.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-Review'},$true)
. ([scriptblock]::Create($definition.Extent.Text))
$strictVerificationPolicy=$policy
$AllowPaidReview=$true;$AllowHybridReview=$true
$pr=[pscustomobject]@{number=4;headRefOid=$head;baseRefName='main';baseRefOid=$base}
$local='fixture-local';$runDir=[IO.Path]::GetTempPath();$cfg=@{};$issue=@{title='Fixture';body='Scope'};$n=1;$codingStandards='fixture rules'
$script:reviewCalls=0;$script:humans=0;$script:strictStatus='failed';$script:stageNames=[Collections.Generic.List[string]]::new()
function Test-Cancellation {}
function Invoke-GuardedCheckoutGit($Tree,$Arguments){if($Arguments[0] -ceq 'rev-parse'){$base}else{''}}
function Invoke-Checked($File,$Arguments){$base}
function Open-GuardedDetachedWorktree($Local,$Tree,$Head,$Config){}
function New-AgentCheckoutAuthorization($Tree,$Head){@{head=$Head}}
function Set-RunStage($Stage){$script:stageNames.Add($Stage)}
function Request-Human($Reason){throw 'Technical verification failure escalated to human'}
function Request-TechnicalHold($Code,$Reason){$script:humans++}
function Get-HybridPR {$pr}
function Test-ReviewCheckSnapshot($Current,$Sha,$BaseSha,[switch]$ReadOnly){$true}
function Remove-WorktreeSafely($Local,$Tree){}
function Invoke-StrictVerificationPhase($Policy,$Tree,$Head,$BaseSha){
    [pscustomobject]@{version=1;input=(Get-StrictVerificationInput $Policy $Head $BaseSha);head=$Head;base=$BaseSha;status=$script:strictStatus;requirements=@($Policy.requirements);reason='verified';processExitCode=0;tests=(ConvertFrom-StrictVerificationEvidence (Envelope $good) $Policy $Head).tests}
}
function Invoke-HybridReview($Text,$Sha,$BaseSha,[switch]$CloudOnly,$DiffBase){
    Assert-True ($Text -match 'Dispatcher strict MXC verification passed') 'Review received no dispatcher verification evidence.'
    Assert-True ($script:stageNames[0] -ceq 'independent strict verification') 'Review ran before strict verification.'
    $script:reviewCalls++
}
Invoke-Review
Assert-True ($script:reviewCalls -eq 0 -and $script:humans -eq 1) 'Failing fixture reached the paid review.'
$script:strictStatus='passed'
Invoke-Review
Assert-True ($script:reviewCalls -eq 1 -and $script:humans -eq 1) 'Successful fixture did not allow exactly one review.'
'PASS: strict independent fixture policy, bounded evidence, retry safety and actual review gate'
# Actual merge entry point must stop before CI or GitHub calls when strict
# evidence is absent, stale, or failed; valid evidence leaves existing CI gate.
$ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../hybrid-review.ps1",[ref]$null,[ref]$null)
$definition=$ast.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-HybridAutoMerge'},$true)
. ([scriptblock]::Create($definition.Extent.Text))
$locks=[IO.Path]::GetTempPath();$key='strict-verification-fixture-'+[guid]::NewGuid().ToString('N')
$approval=Join-Path $locks "$key.approved"
$pr|Add-Member NoteProperty url 'https://example.invalid/pr/4'
$script:ciCalls=0
function Read-CiReviewApproval($Key){@{sha=$head;base=$base;pr=4;url=$pr.url}}
function Read-StrictVerificationRecord($Head){$script:mergeEvidence}
function Get-ExactReviewChecks($Sha,$BaseSha){$script:ciCalls++;@{State='failed'}}
function Set-ReviewCiFailure {}
try{
    "4:$head"|Set-Content -LiteralPath $approval
    foreach($mode in 'missing','failed','stale'){
        $script:mergeEvidence=if($mode -ceq 'missing'){$null}else{Invoke-StrictVerificationPhase $policy 'fixture-tree' $head $base}
        if($mode -ceq 'failed'){$script:mergeEvidence.status='failed'}
        if($mode -ceq 'stale'){$script:mergeEvidence.head=$base}
        Invoke-HybridAutoMerge $head $base
        Assert-True ($script:ciCalls -eq 0) "$mode evidence reached CI merge gate."
    }
    $script:mergeEvidence=Invoke-StrictVerificationPhase $policy 'fixture-tree' $head $base
    Invoke-HybridAutoMerge $head $base
    Assert-True ($script:ciCalls -eq 1) 'Valid strict evidence bypassed or failed to reach existing CI gate.'
}finally{Remove-Item -LiteralPath $approval -ErrorAction SilentlyContinue}
'PASS: actual merge entry point keeps CI gate and denies absent, failed or stale strict verification evidence'
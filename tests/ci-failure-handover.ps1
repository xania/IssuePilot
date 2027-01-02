$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../ci-failure-handover.ps1"
$root=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-ci-failure-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory $root
$repo='fixture/project';$sha='a'*40;$base='b'*40;$n=1;$runDir=$root;$script:LogFile=Join-Path $root 'run.log'
$pr=[pscustomobject]@{number=9;url='https://github.com/fixture/project/pull/9';isCrossRepository=$false}
$cfg=[pscustomobject]@{executionStatePilot=$true};$labels=[pscustomobject]@{approved='agent-approved';implement='implement'}
$script:case='code';$script:queued=0;$script:held=0;$script:stale=0;$script:record=$null;$script:prior=$null
$check=[pscustomobject]@{name='build';head_sha=$sha;status='completed';conclusion='failure';id=11;suite=12;app=15368;details_url='https://github.com/fixture/project/actions/runs/13/job/14'}
function Get-ExactReviewRunLinks($Repository,$Sha,$Runs){$Runs[0].details_url}
function Get-ExactCommitCheckRuns($Repository,$Sha){if($script:case -ceq 'rerun'){$changed=$check.PSObject.Copy();$changed.id=99;$changed}else{$check}}
function Invoke-Checked($File,$ArgsList){
    if($File -cne 'gh'){throw 'Unexpected fixture call'}
    switch -Wildcard ($ArgsList[1]){
        '*/actions/runs/13' { @{id=13;head_sha=$sha;run_attempt=1;repository=$repo;head_repository=$repo;suite=12;path='.github/workflows/ci.yml'}|ConvertTo-Json -Compress }
        '*/actions/jobs/14' { @{id=14;run_id=13;run_attempt=1;head_sha=$sha;status='completed';conclusion=$check.conclusion;steps=@(@{number=4;status='completed';conclusion='failure'})}|ConvertTo-Json -Depth 5 -Compress }
        '*/check-runs/11/annotations?per_page=20' {
            if($ArgsList[-1] -notmatch 'capture' -or $ArgsList[-1] -match 'message:.message'){throw 'Raw annotation forwarded'}
            $path=if($script:case -ceq 'malicious'){'../escape.cs'}else{'src/Example.cs'}
            $code=if($script:case -ceq 'unknown'){$null}else{'CS1002'}
            ConvertTo-Json -InputObject @(@{level='failure';path=$path;line=3;code=$code}) -Compress
        }
        '*/contents/src/Example.cs?ref=*' {
            if($script:case -ceq 'missing-file'){throw 'No such tracked file'}
            @{type='file';path='src/Example.cs';sha=('c'*40)}|ConvertTo-Json -Compress
        }
        default{throw 'Unexpected endpoint'}
    }
}
foreach($name in 'Get-ReviewRunIdentity','Set-ReviewCiFailure'){
    $ast=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot/../hybrid-review.ps1",[ref]$null,[ref]$null)
    $definition=$ast.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name},$true)
    . ([scriptblock]::Create($definition.Extent.Text))
}
function Get-ExactReviewChecks($Sha,$BaseSha,[switch]$IncludeRunRecords){[pscustomobject]@{State=$(if($script:case -ceq 'stale'){'stale'}else{'failed'});Runs=@($check);Current=$pr}}
function Get-HybridPR{$pr}
function Test-ReviewCheckSnapshot($Current,$Sha,$BaseSha){$true}
function Requeue-StaleReview($Current,$Sha,$BaseSha){$script:stale++}
function Set-RunStage($Stage){}
function Write-HybridRecord($Suffix,$Record){if($Suffix -ceq 'ci-failure'){$script:record=$Record}}
function Read-HybridRecord($Suffix){if($Suffix -ceq 'error-repair'){$script:prior}}
function Get-Issue($Number){[pscustomobject]@{state='open';labels=@([pscustomobject]@{name='agent-approved'})}}
function Publish-LocalErrorRepair($Sha,$Base,$Pull,$Text){if($Text -notmatch 'CS1002 src/Example.cs:3' -or $Sha -cne $sha -or $Base -cne $base){throw 'Unexpected repair evidence'};$script:queued++;$script:prior=@{state='pending'}}
function Set-IssueStatus($Label,$Color){if($Label -cne 'implement'){throw 'Unexpected status'}}
function Request-TechnicalHold($Code,$Reason){$script:held++}
try{
    Set-ReviewCiFailure $sha $base
    if($script:queued -ne 1 -or $script:record.classification -cne 'code' -or $script:record.head -cne $sha -or $script:record.base -cne $base -or !$script:record.fingerprint){throw ('Concrete CI repair not queued exactly: '+(ConvertTo-Json -InputObject $script:record -Depth 5 -Compress))}
    Set-ReviewCiFailure $sha $base
    if($script:queued -ne 1 -or $script:held -ne 1){throw 'Repeated failure queued another repair'}
    $script:prior=$null
    foreach($case in 'unknown','malicious','missing-file','rerun'){
        $script:case=$case;Set-ReviewCiFailure $sha $base
        if($script:record.classification -cne 'unknown' -or $script:record.resumeCondition -cne 'changed-exact-check-snapshot-or-trusted-technical-diagnosis' -or !$script:record.checkFingerprint -or $script:queued -ne 1){throw "Unsafe $case classification"}
    }
    $script:case='infra';$check.conclusion='startup_failure'
    Set-ReviewCiFailure $sha $base
    if($script:record.classification -cne 'infrastructure' -or $script:queued -ne 1){throw 'Startup infrastructure was not retained without paid repair'}
    $script:case='stale';Set-ReviewCiFailure $sha $base
    if($script:stale -ne 1){throw 'Stale base/head not delegated to existing reconciliation'}
    'PASS: deterministic exact CI failure evidence and real routing handler; bounded repair, unknown, infrastructure, stale, rerun and replay.'
}finally{
    $resolved=[IO.Path]::GetFullPath($root);$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if(!$resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($resolved) -cnotmatch '^issuepilot-ci-failure-[a-f0-9]{32}$'){throw 'Unsafe fixture cleanup'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
#requires -Version 7.0
[CmdletBinding()]
param(
    [string]$ConfigPath=(Join-Path $PSScriptRoot 'implement.local.json'),
    [Parameter(Mandatory)][string]$Repository,
    [Parameter(Mandatory)][ValidateRange(1,2147483647)][int]$Issue,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{32}$')][string]$TaskId,
    [Parameter(Mandatory)][string]$DependencyRepository,
    [Parameter(Mandatory)][ValidateRange(1,2147483647)][int]$DependencyPull,
    [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{40}$')][string]$DependencyHead
)
# Run only from the trusted installed dispatcher, by its operator. This is
# not a model command and does not start an agent, update labels or release work.
$ConfigPath=(Resolve-Path -LiteralPath $ConfigPath -ErrorAction Stop).Path
. "$PSScriptRoot/common.ps1"
Initialize-DispatcherLockDirectory
. "$PSScriptRoot/issue-execution.ps1"
. "$PSScriptRoot/issue-execution-dispatch.ps1"
if(!$cfg.PSObject.Properties['executionStatePilot'] -or $cfg.executionStatePilot -isnot [bool] -or !$cfg.executionStatePilot){throw 'Filesystem execution ledger must be enabled.'}
Assert-Repository $Repository
Assert-Repository $DependencyRepository
$logDirectory=Join-Path $state "runs/technical-dependency-$([guid]::NewGuid().ToString('N'))"
$null=New-Item -ItemType Directory -Path $logDirectory -Force
$script:LogFile=Join-Path $logDirectory 'enrollment.log'
$dependency=[pscustomobject]@{repository=$DependencyRepository;pull=$DependencyPull;head=$DependencyHead}
Register-IssueTechnicalDependency $Repository $Issue $TaskId $dependency $locks (Split-Path $locks -Parent) $labels @($cfg.owners)|ConvertTo-Json -Depth 5
#requires -Version 7.0
param([string] $Request)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $OutputEncoding
. "$PSScriptRoot/capacity-lease.ps1"
$inputData = Get-Content -LiteralPath $Request -Raw | ConvertFrom-Json
$lease=$inputData.modelLease
if(!$lease -or !$lease.path -or !$lease.nonce){throw 'Missing model execution lease.'}
$deadline=[datetime]::UtcNow.AddSeconds(10)
$guard=$null
while(!$guard -and [datetime]::UtcNow -lt $deadline){$guard=Enter-ModelLeaseLock $lease.path;if(!$guard){Start-Sleep -Milliseconds 50}}
if(!$guard){throw 'Model execution lease busy.'}
try {
    $record=Read-ModelLease $lease.path
    if(!$record -or $record.nonce -cne $lease.nonce -or $record.state -cne 'reserved'){throw 'Model execution lease revoked.'}
    $self=[Diagnostics.Process]::GetCurrentProcess()
    try{$record.wrapper=Get-ModelProcessIdentity $self}finally{$self.Dispose()}
    if($IsWindows){
        $job="Global\IssuePilotModel-$($record.nonce)"
        try{[IssuePilotModelJob]::Contain($job)}
        catch {
            # Containment failed before native process start; safe terminal.
            $record.state='terminal';Write-ModelLease $lease.path $record
            throw
        }
        $record.job=$job;$record.state='contained'
    }else{$record.state='launching'}
    Write-ModelLease $lease.path $record
}finally{$guard.Dispose()}
# Preserve the existing PowerShell-native invocation (including npm shims).
$arguments = $inputData.arguments
$inputData.prompt | & $inputData.executable @arguments
$exit=$LASTEXITCODE
$guard=Enter-ModelLeaseLock $lease.path
if($guard){
    try{
        $current=Read-ModelLease $lease.path
        if($current.nonce -ceq $lease.nonce){$current.state='terminal';Write-ModelLease $lease.path $current}
    }finally{$guard.Dispose()}
}
exit $exit

# Repository adapter helper. Inputs come from the adapter's structured restore
# logger and process capture, never from model text or a search of console output.
function Get-NuGetRestoreDisposition($Restore,[switch]$LocalRetry) {
    if (!$Restore -or @('complete','exitCode','diagnostics' | Where-Object {!$Restore.PSObject.Properties[$_]}).Count -or
        $Restore.complete -isnot [bool] -or !$Restore.complete -or
        ($Restore.exitCode -isnot [int] -and $Restore.exitCode -isnot [long]) -or
        $Restore.diagnostics -isnot [array]) { return 'failed' }
    if (!$Restore.diagnostics.Count) {
        if ($Restore.exitCode -eq 0 -and !$LocalRetry) { return 'passed' }
        return 'failed'
    }
    $severity=if ($LocalRetry) { 'warning' } else { 'error' }
    foreach ($diagnostic in $Restore.diagnostics) {
        if (!$diagnostic -or @('code','severity','category' | Where-Object {!$diagnostic.PSObject.Properties[$_]}).Count -or
            $diagnostic.code -cne 'NU1900' -or $diagnostic.severity -cne $severity -or
            $diagnostic.category -cne 'advisory-source-unavailable') { return 'failed' }
    }
    if ($LocalRetry -and $Restore.exitCode -eq 0) { return 'audit-pending' }
    if (!$LocalRetry -and $Restore.exitCode -ne 0) { return 'retry-eligible' }
    return 'failed'
}

function New-NuGetVerificationResult([string]$Head,[string]$StrictDisposition,[string]$RetryDisposition,[bool]$BuildPassed,[bool]$TestsPassed) {
    $status=if ($StrictDisposition -ceq 'passed' -and !$RetryDisposition) { 'passed' }
    elseif ($StrictDisposition -ceq 'retry-eligible' -and $RetryDisposition -cin 'passed','audit-pending') { $RetryDisposition }
    if ($Head -cnotmatch '^[0-9a-f]{40}\z' -or !$status -or !$BuildPassed -or !$TestsPassed) {
        throw 'NuGet repository verification did not complete successfully.'
    }
    return [pscustomobject]@{version=1;head=$Head;status=$status}
}

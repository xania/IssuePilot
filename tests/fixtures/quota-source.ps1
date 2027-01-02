# Deterministic account snapshot for disposable dispatcher tests only.
function Get-QuotaContext($Config) {
    $source=(Get-Command $Config.codex.executable).Source
    $codexHomePath=if($env:CODEX_HOME){$env:CODEX_HOME}else{Join-Path ([IO.Path]::GetTempPath()) 'issuepilot-mock-cloud-home'}
    return [pscustomobject]@{executable=$source;home=$codexHomePath;scope='fixture-only';profile=''}
}
function Read-CodexQuota($Config,$Context=$null) {
    $now=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $snapshot=[pscustomobject]@{limitId='codex';primary=[pscustomobject]@{usedPercent=30;windowDurationMins=300;resetsAt=$now+600};secondary=[pscustomobject]@{usedPercent=40;windowDurationMins=10080;resetsAt=$now+3600}}
    return @{observedAt=$now;response=[pscustomobject]@{accountId='test-account';ordinaryUsageAllowed=$true;rateLimits=$snapshot;rateLimitsByLimitId=[pscustomobject]@{codex=$snapshot}}}
}

# Deterministic account snapshot for disposable dispatcher tests only.
function Read-CodexQuota($Config) {
    $now=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $snapshot=[pscustomobject]@{limitId='codex';primary=[pscustomobject]@{usedPercent=30;windowDurationMins=300;resetsAt=$now+600};secondary=[pscustomobject]@{usedPercent=40;windowDurationMins=10080;resetsAt=$now+3600}}
    return @{observedAt=$now;response=[pscustomobject]@{accountId='test-account';ordinaryUsageAllowed=$true;rateLimits=$snapshot;rateLimitsByLimitId=[pscustomobject]@{codex=$snapshot}}}
}

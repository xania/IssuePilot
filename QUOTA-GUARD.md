# Proactive Codex budget guard

The shared Codex usage lock protects both the dispatcher scheduling decision and
the final paid process launch. A single read-only usage decision checks all
returned quota windows, including the required Codex short (300 minutes) and
weekly (10080 minutes) windows. By default, at **5% or less remaining**, no
new quota-consuming Codex task is admitted. Operators can increase
codex.minimumRemainingPercent (integer 5–99), not lower it below 5%.

The installed Codex CLI app-server protocol supports initialize followed by
account/rateLimits/read on stdio. The adapter makes only that usage request,
with no model prompts or account/auth reads, no reserve fallback, and no
reset-credit lookup. It uses the configured CLI/profile and native executable;
unsupported custom wrappers, missing windows or permission, invalid/stale
observations, transport failures and unresolved reset times fail closed.
A fresh response is required after a known reset. A short-lived (15-second)
observation is shared under the existing lock, scoped to executable/profile/
Codex home; the cache omits account identifier, balance and credentials.
The scope binds the resolved shim/native executable paths and tool hashes, absolute
effective Codex home (confirmed by initialize), profile, local principal and
auth/config file metadata only. The exact native executable and absolute home
are also used for paid exec, with unchanged sandbox/model/profile arguments.
The cached backend account context is a digest, never the raw account ID.
Alternate API-key environments, unavailable auth-file context or unrecognized
CLI launchers fail closed. A login switch with unchanged metadata within the
15-second TTL cannot be independently observed; a new read is required after it.
Positive cached decisions are not reused past reset/expiry. Terminal provider
exhaustion invalidates that cache and retains the existing single recovery probe.

Proactive hold does not interrupt any active paid invocation. Actual terminal
provider exhaustion retains the previous handling. CI/status/merge-only
tasks continue through normal safety checks and are scanned during a hold;
local-only Ollama is unaffected, but its paid fallback/review uses the same
central gate. Dry-run remains a non-mutating workflow preview, not authorization.
An unknown usage read is retried after the bounded freshness interval, not by
sending a paid test prompt. The quota rule reduces risk; it cannot guarantee
the remaining quota won't be consumed by an already active task or another
external client between observations.

No deployment was performed by this change. An external launcher should keep
dispatchers running during a hold rather than preventing their deterministic
work; only the centralized paid gate decides admission.

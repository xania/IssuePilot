# IssuePilot

`implement` searches GitHub for actionable issues, runs isolated local Ollama or cloud Codex agent sessions and leaves draft pull requests open for independent review and human merge. By default it scans all non-archived repositories owned by `xania`, regardless of the current directory.

## Setup

Use PowerShell 7 with Git, GitHub CLI and Codex CLI on PATH. Sign in with `gh auth login` and `codex login`, configure your Git identity, and check that you can clone, push, edit issues and comment on PRs. Copy [implement.example.json](implement.example.json) to `implement.local.json` beside the script. Keep credentials out of the configuration.

Run `pwsh -File C:\dev\IssuePilot\implement.ps1 -DryRun` or use the installed `implement` launcher. Keep the helper scripts together. Check the owners and dry-run output before running unattended. Only include repositories where you trust the people who apply workflow labels.

| Command | Scope |
| --- | --- |
| `implement -DryRun` | Preview the ordered queue and blocked issues without cloning, starting workers or changing GitHub |
| `implement` | Implement queued issues; stop after publishing draft PRs |
| `implement -Mode Review -Provider Codex` | Review queued PRs with cloud Codex; do not implement issues |
| `implement -Mode Review -Provider Ollama` | Review queued PRs locally (static review only; runtime verification remains manual) |
| `implement -Mode All` | Explicitly run both phases in the same invocation |
| `implement -Watch` | Rescan every 60 seconds and fill free slots from the queue |
| `implement -Local` | Use the current Git checkout's GitHub origin |
| `implement -Repo xania/view` | Only this repository |
| `implement -Repos 'xania/ServiceHub,xania/IssuePilot,xania/ObjectMapper,xania/Xania.IoC'` | One global queue across exactly these repositories |
| `implement -Repo xania/view -IssueNumber 35` | Only this issue, subject to the same labels and dependencies |

Apply `priority-high` or `priority-low` to an issue to change its scheduling priority. Issues with neither label have normal priority. IssuePilot trims whitespace and matches these labels case-insensitively. An issue carrying both labels is deferred until the conflict is resolved. Verification warnings and nonblocking review follow-ups use `priority-low`.

The dispatcher ranks eligible issues across all repositories in the approved scope by issue priority first, then by the existing phase preference within each priority. For example, a high-priority implementation precedes a normal review, and a high-priority review precedes a normal implementation. Within the same priority and phase, the oldest issue goes first, with repository name and issue number breaking ties. Open dependencies and existing workflow checks can defer work at any priority. Compatible work can still start while a slot is occupied. An eligible implementation waiting on active diagnosis keeps its slot ahead of lower-priority work. Low-priority work that can use a paid model waits while a high-priority start is waiting for capacity. During a Codex quota pause, paid reviews and triage wait even when Ollama handles implementation. Local work and eligible model-free CI and PR maintenance can continue. Active jobs continue under the existing quota rules. `-DryRun` shows priority, phase and deferral reasons without starting agents.

An issue number alone implies `-Local`. The scope flags work with either watch or dry-run mode. All AI phases share a machine-wide pool of at most five worker slots across dispatchers, including implementation, fallback, repair, review, triage and conflict repair. A worker retains its slot through inline phases; model-free CI gates are not counted. `maxAgents` sets the total admitted slots (default 5); `maxTriageAgents` (default 3, range 1-5) limits cloud-only error-triage and final-review workers within that dispatcher, not additional slots. Ollama model execution remains globally serialized. The shared pool applies to processes of the same Windows user (the existing lock directory); different dispatcher maxAgents values may use different prefixes of the same five slots, never more than five total. Durable model leases fence an abandoned launch and, on Windows, require a kill-on-close native Job Object before invoking the existing model shim so descendants cannot survive the wrapper. Unknown liveness retains the affected slot, issue and local-model gate rather than guessing. On non-Windows, an interrupted native launch without a terminal receipt is conservatively retained. Stop all old-version dispatchers and drain workers and their model descendants before upgrading to this shared lock namespace. Implementation is the default mode. `-Mode Review` processes review jobs only, and `-Mode All` runs both phases through the same queue. The terminal shows each active task and elapsed time. In an interactive console, press Ctrl+C once to drain active workers or twice to request cancellation. Cancellation is cooperative during Git and GitHub operations.

## Workflow

Apply `implement` to a trusted, approved issue. Use `agent-review` to request an independent review of an existing PR. The worker creates destination labels on demand and replaces only workflow labels. Rename a legacy `review` label to `agent-review` in repositories that used the old workflow.

| Label | Meaning |
| --- | --- |
| `implement` | Queued for implementation or revision |
| `in-progress` | Implementation claimed |
| `agent-review` | Waiting for or running an independent review |
| `agent-approved` | Automated review passed for the recorded PR head |
| `changes-requested` | Read the PR findings and reapply `implement` to request fixes |
| `human-review` | A decision or PR link is needed. Respond and reapply the appropriate queue label |
| `error` | Inspect the run log. Retry explicitly by reapplying a queue label |

The issue and repository guidance determine what to do and how to check it. The shared rules in `coding-standards.json` are validated and rendered by `review-policy.ps1` into every implementation and review prompt, including corrections and cloud fallback. Rules marked hard remain mandatory; advisory rules are nonblocking deterministic design signals. They require explicit composition across functions, classes, services, modules and processes, and prohibit new global/shared mutable state without explicit human approval. Dependencies intrinsic to a component's contract and intentional orchestration remain valid. A mandatory workflow envelope applies to hard rules only: inability to comply means implementation returns `REVIEW`, not `NEEDS_CLOUD` or `COMPLETE`; confirmed violations or unapproved exceptions require `HUMAN_REVIEW` from the reviewer. Ordinary non-policy defects use `CHANGES_REQUESTED`. Only an explicit owner decision can approve a specific exception. No toolchain or verification sequence is assumed. A completed task without a diff or open PR closes as completed. An implementation needing human input posts its question and keeps the issue open. Errors are isolated to their worker.

When changes are published, the worker creates or reuses a draft PR, applies `agent-review`, verifies the closing link and returns in the default implementation mode. A separate `-Mode Review -Provider Codex` invocation starts the independent read-only review session. In `All` and `Pipeline` mode the review returns to the queue after implementation. Select `-Provider Codex` explicitly for hosted inference. Without it, the configured provider is used. The reviewer examines the PR commit in a separate detached worktree, comments on the PR and sets the outcome label. A review-only job finds an open PR by the issue branch or GitHub's linked closing PRs. A missing PR goes to `technical-hold`. New commits invalidate approval on the next scan. Automatic merge is opt-in.

### Pull request lifecycle

New drafts include `Closes #N`. Before review, IssuePilot checks GitHub's closing links for the exact PR. For an existing PR it appends a missing reference while preserving the description and any other issue links. A link that cannot be verified after retries goes to `technical-hold`. Check the base branch and permissions before reapplying `agent-review`. GitHub interprets closing keywords on PRs targeting the default branch.

- **Merged** � GitHub closes the linked issue. This works even when IssuePilot is offline.
- **Closed without merging** � the next scan keeps the issue open, posts a single explanation and switches to `human-review`.
- **Reopened** � the next scan requests a fresh review only if IssuePilot recorded that same PR's closure as the reason for `human-review`. Other human decisions stay pending.

Review mode (or explicit combined mode) checks pending reviews, approvals and requested changes. Implementation mode does not start a review agent; PR lifecycle housekeeping can still detect closed PRs. Dry runs preview actions without editing GitHub. These are snapshots, so a close and reopen between scans can go unseen. Tracking uses per-issue PR numbers and closure markers in the user's local lock directory. Run successive scans under the same account on the same machine.

## Editing coding and review standards

The checked-in `coding-standards.json` is the single source of rule content. Edit its ordered `rules` array without modifying the runner. Schema version 1 requires these fields for each rule:

- `id`: unique stable lowercase identifier (letters, digits and hyphens, starting with a letter).
- `title`: nonempty single-line title; `level`: `hard` or `advisory`. Only a hard-rule exception requires explicit human approval.
- `instructions`: nonempty array of nonempty strings, including any behavior/status requirements.
- `examples`: array of objects with nonempty string `label` and `code`; use `[]` when no examples are needed.

A fixed mandatory workflow envelope renders once, followed by hard rules in array order (instructions and then examples), each exactly once. Invalid syntax, schema version, fields/types, empty text or duplicate IDs are rejected before the dispatcher starts work and before each worker claims a task. Each worker snapshots the rendered rules for its session. Run `pwsh -NoProfile -File validate-coding-standards.ps1` to validate wording-only edits or additions to the existing schema without making AI calls or running the workflow regression suite. If changing rule behavior, decision/status routing or the schema/renderer, also run the relevant targeted tests. A model still evaluates the rules; schema validation is not a proof of code compliance.

## Windows sandbox selection

On compatible Windows devices, the native MXC sandbox avoids the legacy elevated sandbox's machine-wide account provisioning conflicts when the local and hosted agents use separate Codex homes. IssuePilot accepts `"windowsSandbox": "mxc"` in its local configuration (strict selection for both providers), `"windowsSandbox": "elevated"` for explicit legacy selection, or `null`/missing for the existing behavior. It never weakens or disables the sandbox, changes UAC, or combines credentials.

Verify device and policy compatibility before switching: consult the [official Windows sandbox guide](https://learn.chatgpt.com/docs/windows/windows-sandbox). After any active IssuePilot runs have drained, run the documented no-model compatibility probe in the appropriate Codex home. MXC must support the required filesystem/network permission profiles. When explicitly configured, IssuePilot checks read-only and workspace profiles before claiming an issue, including the hosted provider if the configured fallback, review, or error triage may use it. If MXC is blocked or fails, the run stops rather than silently reverting to legacy provisioning or weaker permissions. Keep the local agent's dedicated `CODEX_HOME` and credential isolation. No changes are made to your Codex desktop settings.

## Local issue execution state (filesystem pilot)

Enable `executionStatePilot: true` in the trusted local configuration only after
existing dispatcher/worker runs drain. Each repository/issue has one local JSON
ledger under the configured state root, with task history, events, a persistent
cursor, a compact open-task projection, and an exclusive actor claim. The
dispatcher processes only events after that issue's cursor. It schedules scoped
tasks while the worker receives only the selected task envelope and relevant
handover, not other issue histories. No database is required.

Issue claims use short filesystem locks, atomic replacement, revision/fence
checks, and verified same-machine process identity for recovery. The existing
worker issue lock and exact live eligibility checks still apply. GitHub supplies
human issue content, explicit priority, dependency/PR/CI state and high-level
workflow labels; machine repair/review handover details stay local when possible.
A completed local dispatch records its observed remote milestone; this is not
an approval or a merge receipt. Existing legacy handoff comments remain readable.
No model receives the global dispatcher queue. Handoff metrics distinguish actual
retrieved/selected bytes, estimated selected tokens and remote reads. The default
remains off for controlled rollout; no safety, review or CI gate is bypassed.

## Configuration and recovery

- `errorTriage: true` enables a paid, read-only Codex diagnosis of `error` issues. It emits `REPAIR` or `HUMAN_REVIEW`. A concrete repair uses the selected implementation provider, with at most one automatic repair before escalation. Diagnosis and repair keep the issue's explicit priority. The implementation agent receives one machine-marked GitHub issue comment, selected deterministically by authenticated author, issue, PR and pending flag. The original commit ID is informative only; it does not determine whether a comment is selected. The hidden marker moves pending → claimed → done after successful publish (or blocked on failure). All eligible pending comments for that issue and PR are included in ID order, subject to bounded context. The per-issue lock serializes claims on this computer; interrupted jobs can resume claimed comments. Do not run the same issue on multiple computers concurrently. Cloud review corrections use the same handoff format. Raw run logs are not transmitted by triage; only fixed diagnostic categories. `-NoCloudFallback` prevents new paid triage.

- Branch integration uses Git without a model when conflict-free. Actual conflicts honor the selected implementation provider: Codex uses the configured implementation model and effort and shared quota gate; explicitly local Ollama runs use only the installed local model. Existing scope, retained-work, CI and review checks remain required.
- `workflowMode: Pipeline` dispatches implementation and review as distinct worker jobs. Reviews use paid Codex independently of the implementation provider. `hybridReview: true` enables a separate, exact-head paid review with bounded correction handoffs and CI-gated merge support. Paid review can send up to two correction rounds back to the selected implementation provider as new jobs. Invalid/missing verdicts or unchanged correction heads require human review. `autoMerge: true` separately enables exact-head squash merge only after paid approval, successful required CI checks and normal branch rules; draft remains unmerged if checks are absent, failed, pending beyond the bounded wait, or the head/base changes. No admin overrides or branch deletion. `-NoCloudFallback` disables all automatic cloud steps and automatic merge. Defaults remain off in the example; enable only for repositories you trust.

- Set `cloudFallback` to `true` in your local configuration to explicitly authorize a hosted Codex implementation retry after an incomplete local Ollama attempt. It is off by default. `-NoCloudFallback` overrides it for a strictly local run. Genuine human decisions use `human-review`, not cloud fallback. An implementation model may return `NEEDS_CLOUD` or `CODE_FAILURE` for a substantive code problem; a confirmed unresolved local code-verification failure can also trigger the configured fallback. A generic `BLOCKED` or unknown failure does not establish model incapacity. Known infrastructure, permission, sandbox, authentication, network, or dispatcher-owned publication/CI failures do not trigger a stronger-model implementation retry, even if the agent requested one. Work is preserved and follows the existing bounded error-triage or human-review route. Quota pauses remain unchanged. Attempt logs record the reason and available input, cached-input and output token metrics. Existing work is retained. Codex uses the configured `codex.fallback` model/reasoning effort (or its normal model when unspecified); a quota pause waits locally and resumes the same fallback, without restarting the local model. There is no automatic review fallback.

- `owners` accepts GitHub users and organizations. `maxAgents` is 1–5 and `pollSeconds` controls watch mode.
- The launcher reuses matching origins in the current checkout, directly under `cloneRoot`, or under its owner directory. Missing repositories are cloned into `C:\dev\<owner>\<repo>` by default and kept. Leave `baseBranch` null to use each repository's default branch.
- Each issue gets an isolated worktree under `stateDirectory`. New tasks start detached. Only committed changes need a new `readypilot/issue-N` branch. Existing branches resume with fast-forward updates only. A branch checked out outside the managed workspace must be released before use.
- On failure or a clarification request, the worker attempts to preserve pending changes locally before normal Git worktree removal; an unsuccessful commit or save retains the worktree. After a successful publish, cleanup no longer makes additional commits. A removal failure (for example, an initialized submodule) is a local cleanup warning, not a failed implementation or review. The retained issue worktree and its branch are reused on retries when they belong to the same repository and branch; mismatched checkouts are preserved for inspection. Review and triage worktrees with removal errors are retained at their logged run paths. Only successfully removed worktrees allow local published branch cleanup, only when the remote tip matches. No forced worktree deletion, reset, or forced push is used. Remote branches supporting PRs stay available.
- Exclusive per-issue locks, process identities and approved commit IDs live in the current user's local application data under `IssuePilot/locks`. Invocations under the same account share these locks, not their concurrency limits. Abandoned locally recorded implementations can resume. Unknown `in-progress` issues are left alone. Avoid scheduling the same issues across machines.
- When Codex reports exhausted usage (not a generic command error), IssuePilot records the reset time in the local user's shared lock directory. It stops launching AI tasks and defers any running AI workers, keeping unpublished changes and the issue's current implementation or review state. Both `implement` and `implement -Watch` wait locally without spending model tokens, including across concurrent invocations. At the reset time, one worker attempts to resume; additional workers wait for that probe. If Codex reports a later reset, the pause extends. If no reset time is available, wait 15 minutes before one probe. Real errors still follow the existing error/fallback path. The local pause survives closing the application or rebooting; run the same command again to continue. IssuePilot does not register a Windows scheduled task automatically, so leave the dispatcher running for unattended resume (or configure Task Scheduler yourself). `-DryRun` still previews without starting agents or changing the pause.
- The dispatcher prints the run directory. Each task has its own command log, agent reports and session output. Treat this directory as sensitive. A worktree does not isolate credentials or the OS. Use a restricted account and only trusted repositories.

### Repository verification adapters

Add an entry to `verificationAdapters` in the trusted dispatcher configuration to opt a repository into independent local verification. Omit the entry to retain the existing workflow. Each entry is keyed by the full repository name and has four fields.

| Field | Value |
| --- | --- |
| `script` | Absolute path to an owner-installed PowerShell verifier outside the clone, worktree and dispatcher state roots. The existing MXC profile must already give the sandbox read-only access to this script and its trusted dependencies. |
| `sha256` | SHA-256 of the installed script. Update it through trusted configuration when the script changes. |
| `requiredCheck` | Unique name of the protected CI check that runs the full build, tests and strict audit on the exact candidate head. |
| `checkAppId` | Numeric GitHub App ID of the trusted producer of that check. Require this check from that producer in normal branch protection, including for human merges. Protect its definition and execution policy from candidate changes. |

The verifier receives the candidate directory and full commit SHA as positional arguments. It runs without a model in strict MXC, with the existing managed permissions and a twenty-minute limit. Keep the verifier and its dependencies out of candidate-controlled locations. Use the candidate's files only inside the sandbox and keep build artifacts ignored. The verifier returns exit zero and one JSON object on stdout with `version: 1`, `head` equal to the supplied SHA, and `status` equal to `passed` or `audit-pending`. Return nonzero on any other outcome. Capture command output within the verifier and keep stderr empty for either successful result.

For NuGet, `adapters/nuget-audit.ps1` supplies the evidence classifier for an owner-installed repository verifier. Start with a fresh strict restore that actually runs audit, with `NuGetAudit=true`, `NuGetAuditMode=all`, `NuGetAuditLevel=low` and NU1900–NU1904 treated as errors. Supply the classifier a completed restore record with `complete`, integer `exitCode` and a `diagnostics` array of structured objects with `code`, `severity` and `category`. The trusted logger must account for every warning and error and certify completion, including audit execution. Use `advisory-source-unavailable` only for a confirmed advisory-source availability failure. Missing packages, permissions, incomplete logs, unexpected output and findings must fail verification.

Use a fresh strict retry if trusted infrastructure can validate the official public advisory data with a bounded refresh and expose the verified snapshot through an existing read-only cache path. IssuePilot has no native verified read-only NuGet cache handoff. Where that path is unavailable, retry only a strict `retry-eligible` result, retaining every audit setting and making only NU1900 nonfatal through the local restore command's `WarningsNotAsErrors` policy. Pass that retry's evidence to the classifier with `-LocalRetry`. A clean result under this retry policy requires a fresh strict restore to certify `passed`. Run the full build and tests against that restore without implicit restore. Produce the JSON result only after both succeed. An explicitly local verifier may instead treat only NU1900 as nonfatal from the start and conservatively return audit-pending for every local success; this is not evidence of a passed audit. The ServiceHub verifier uses this simpler policy. Configure an independent CI run with the strict settings and no NU1900 exception.

Version 2 adds a bounded warnings array (maximum 20 entries) and warningsDropped count to the legacy fields. Each warning has code, a safe description as message, and a repository-relative location. The dispatcher validates warning data, fingerprints repository/code/location, and creates or updates an issue in that same repository with verification-warning, priority-low, and implement. Warning follow-ups stay low priority across workflow phases. The verifier does not contact GitHub; it must never emit executable instructions, secrets, raw logs or absolute local paths. Repeated observations of the same warning on the same candidate are idempotent; reporting failures preserve verification evidence and are retried at review without blocking actual work. Ordinary warnings can be nonfatal while actual failures and mandatory review/CI/audit requirements remain strict. Repositories without a verifier remain unchanged.


### Independent review follow-ups

An independent review may append a single `FOLLOW_UPS_JSON: [...]` line to its ordinary verdict. Each entry has `code`, `location`, and `message`; only bounded, public-safe maintainability, composition, naming, documentation, or test-clarity improvements are permitted. Functional defects, security/privacy concerns, failed acceptance criteria, missing evidence, and hard-rule violations remain blocking. A plain advisory observation need not create an issue. A valid optional finding does not change the review verdict or force a new review. The dispatcher deduplicates low-priority follow-ups in the same repository, records the source issue and exact reviewed commit, and creates a real dependency on the source issue before enabling implementation. Publication failures retain local reporting evidence and can be retried without another model call. CI and independent exact-head approval are unchanged.
The dispatcher stores verification by candidate head and reuses matching local evidence. An `audit-pending` result permits draft publication. Exact-head independent approval, all existing CI gates and a fresh success from the configured required check are mandatory before automatic merge. Failed or missing CI leaves the draft gated and preserves independent approval for the same head. A later successful check can clear the merge gate without another implementation or review job. Configure and deploy the adapter only through the normal trusted deployment process.

## Tests

### Independent strict MXC fixture verification

A trusted owner-installed fixture may be required for a specific repository and issue, independently of the ordinary repository verification adapter. Add a key like "owner/project#123" under strictVerificationFixtures in trusted dispatcher configuration. The value has four fields: script (absolute .ps1 path outside the checkout, candidate and state roots), sha256 (the trusted script's hash), requirements (array of stable requirement IDs), tests (array of exact expected test IDs). IDs use lowercase letters, digits and hyphens; choose at most 32 per array. The implementation agent is told not to attempt nested sandbox verification. Never treat an issue or agent-supplied shell command as fixture authorization.

Before model review, the dispatcher opens the exact guarded candidate, performs the existing strict :read-only and :workspace no-model readiness probes, verifies the fixture path/hash, and launches the fixed script inside strict MXC :workspace using existing managed permissions. The script receives candidate path and exact SHA as positional arguments. It returns one bounded JSON object with version: 1, head, status: passed or failed, and tests (one object per expected test ID, carrying id, integer exitCode and durationMs). Return zero from the fixture envelope producer when the evidence is complete; nonzero, unexpected stderr, timeout or malformed evidence fail closed. Both process streams are drained concurrently with streaming limits (16,384 stdout characters, 4,096 stderr characters); overflow terminates the active process tree before buffering more output. Candidate-provided executable code must remain inside the sandbox. Do not execute it in the trusted dispatcher or launch nested sandboxes from the verifier.

The dispatcher alone persists evidence bound to head, base, trusted script hash/path, requirements and test identifiers. Stored evidence is bounded to 32 KiB and accepted only with its exact typed shape and configured identifiers; malformed records fail closed. A passed result is separately required for review and automatic merge, in addition to all existing gates. Failed or unavailable verification retains the candidate, stops review, and does not repeat the fixture on unchanged inputs; an explicitly requeued readiness failure can retry after successful probes. Review receives only bounded sanitized test identifiers, exit codes and elapsed milliseconds. No model call is needed for this deterministic phase. The fixture protocol itself does not manufacture live model-session metrics: a real Fresh session validation requires separately trusted orchestration of independently launched agent sessions; probe success alone does not prove the live fixture passed.

Run tests/strict-verification.ps1 for deterministic protocol, failure, retry and review/merge entrypoint regression fixtures. These mocks are distinct from actual device readiness.

Run `pwsh -NoProfile -File tests/windows-sandbox.ps1` for mock-only native sandbox selection and credential isolation checks. This does not verify device MXC capability; use the official no-model probe for that.

Run `pwsh -NoProfile -File tests/coding-standards.ps1` when changing the schema or renderer; it verifies rule data edits/additions and rejection of invalid data before work starts.

Run `pwsh -NoProfile -File tests/integration.ps1` in a separate process. It uses a temporary local Git remote and substitutes GitHub and Codex commands. Run `pwsh -NoProfile -File tests/worktree-cleanup.ps1` for the real-Git submodule and retained-worktree regression; it uses only disposable local repositories.

Configure `submoduleOwner` in trusted dispatcher configuration as an account login and numeric GitHub user ID, for example `{"login":"your-account","id":123456}`. A repository without submodules needs no policy. Each HTTPS GitHub source (including nested modules) must resolve to that account. For each exact gitlink, validate the complete range above that repository's current default-branch tip using GitHub metadata, and require an owner-attributable verified signature and matching owner author and committer for every new commit. GitHub web-flow signature alone is insufficient for an unmerged commit; trusted dispatcher receipts are deferred to #28. Existing default-branch history is excluded. Fail closed before fetching or checking out an unverifiable pin. The dispatcher disables recursive implicit pulls, executable hooks and untrusted filters, verifies the actual pins again immediately before agent handover and publication, and preserves work on failure. Full PR provenance, including trusted dispatcher receipts, follows in issue #28. The isolated Git fixture and provenance tests cover these boundaries.

Automatic parent PR merge also requires every exact gitlink, including recursively nested submodules, to be reachable from the corresponding repository's actual current default branch. An older default-branch ancestor qualifies; a pin published only to another branch does not. This additional gate is checked only at final merge, not independent review. An approved PR waits for the pin to enter default history and retries through the status-only merge path without another model review. The dispatcher rechecks the observed remote default tips immediately before the existing exact PR/CI/review merge controls. This is a point-in-time check, not an atomic transaction across repositories. Repositories with no gitlinks incur no additional remote lookup. The deterministic regression fixture is `tests/submodule-merge-gate.ps1`.

Run `tests/merge-conflict-queue.ps1`, `tests/merge-conflict.ps1` and
`tests/hybrid-workflow.ps1` separately with `pwsh -NoProfile -File` to check
dispatch priority, real Git integration, and the independent review and CI gates.

### Prioritized branch integration

In Implement, All, and Pipeline mode, eligible managed PRs that need base
integration are queued ahead of ordinary implementation, after error triage and
repair. Integration uses the shared AI-agent slot and honors
human-review holds and open dependencies.

IssuePilot compares the named base and head on GitHub even when a mergeable
PR reports `CLEAN`. Both tips must match the fetched Git commits. The PR's
base SHA must match the live tip or the Git common ancestor. Git integrates
the verified base in an isolated worktree. Conflict-free integration needs no
model call. If Git leaves unresolved paths, IssuePilot uses the selected
implementation provider in a workspace-write session scoped to those paths.
Both providers must pass the sandbox preflight. Codex uses the configured
implementation model and reasoning effort and waits at the shared quota gate
during a quota pause. Ollama alone requires a local model preflight, defaults
to `gpt-oss:20b` when `ollamaModel` is omitted, and has a 20-minute conflict
repair timeout. Conflict repair does not switch providers.

The dispatcher checks the merge parents, issue eligibility, PR identity, and
live refs before publishing normally to the existing PR. Publication clears the
previous approval. Automatic merge requires a fresh independent cloud review
and passing required CI checks on the new head. Any queued implementation
work remains pending.

Failed or interrupted integrations retain their isolated worktree and
`merge-conflict.json` attempt record. An unresolved record blocks another
integration even when a branch has moved. Inspect both before clearing the
record for a deliberate retry. Never force-delete or force-push a repair.

### Isolated IssuePilot self-maintenance

The trusted local dispatcher configuration may explicitly set
    "selfMaintenanceRepositories": ["xania/IssuePilot"]
to permit issue-relevant source edits, including candidate worker.ps1, only in
the exact managed linked worktree. The default is disabled, and other
repositories retain their existing restrictions. Issue text cannot enable it.
Strict Windows MXC, verified repository/branch identity and non-linked
candidate paths are required. Effective Git hook directories must be
verifiable, plain, and disjoint from the writable candidate; relative hook
overrides or overlapping/linked hook locations are rejected, not disabled.
An enabled Git filesystem monitor is also held for human review, rather than
executing an unverified monitor command. The monitor must be unset or false.
Configured executable filters, diff/merge drivers and common Git helpers
are checked against the narrow self-maintenance command policy (standard
Git LFS, Git Credential Manager and the standard Windows text converter).
Unverified custom commands cause a human hold; no configuration is rewritten.
Before a workspace-write model invocation,
a no-model sandbox probe must demonstrate allowed candidate writes and denied
writes to a disposable file outside the candidate. It never touches live
source. If isolation cannot be proved, implementation stops without fallback
or permission changes. The dispatcher owns publication and deployment; the
agent must not install or execute candidate code as a new dispatcher.
Review and required exact-head CI remain mandatory.

Self-maintenance uses the existing verified installation checkout directly;
it never clones a missing installation or searches other checkouts. Fresh
self-maintenance worktrees are registered without checkout, verified using
their effective Git configuration, then populated only after verification. A
retained detached worktree must be at or behind the trusted remote base,
never at an unrelated or ahead commit. The separate conflict-worktree
route is deliberately held for human review for opted-in self-maintenance
until it has equivalent isolation; ordinary repository conflict handling
remains unchanged.

### Error-triggered local knowledge pilot

The optional local configuration property `"knowledgePilot": "experiment"` selects a deterministic observe/retrieve cohort for each eligible error triage. `off` (default) disables it; `observe` records matching candidates without loading them, while `retrieve` supplies at most three matching advisory records. Normal successful phases only retrieve relevant indexed facts and exact local handovers, never the full knowledge base. Known error signatures index repository/environment-scoped JSON, and code observations require source commit and matching blob hashes; stale evidence is excluded on the inspected commit.

The agent may return optional bounded local observation/feedback JSON. The dispatcher strips those sections from public handoffs, records found, loaded, used, helpful, harmful, unused and unknown separately, estimates added prompt tokens, captures the actual model turn usage when available, and records elapsed time and triage verdict. A triage verdict is not proof of a completed repair; recovery remains unknown until a matching trusted handoff response can be correlated. The report can also correlate existing repair-attempt token metrics, without treating a completed handoff as a merged PR. Repeatedly harmful records are deprioritized or omitted. All observations and feedback are advisory and cannot weaken security, testing, or review gates. No extra paid calls collect telemetry.

For the local JSON report, run `. ./knowledge.ps1; Get-KnowledgePilotReport (Join-Path $env:LOCALAPPDATA 'IssuePilot/knowledge-v1') (Join-Path $PWD '.readypilot/runs') | ConvertTo-Json -Depth 5`. Compare like error signatures/environments across observe/retrieve cohorts, including usage sample counts and missing measurements; do not infer causal savings without evidence.

### PR-driven CI selection (opt-in)

Full regression remains the default. Add `ci:targeted` (minimum required groups), `ci:integration`, `ci:implementation-base`, `ci:merge-conflict`, `ci:parallel-review`, `ci:remaining`, or `ci:full-regression` to the pull request, not the issue. The planner reads live PR labels and exact head/base, uses the trusted base's conservative changed-path mapping, and unions requested groups with the minimum. Unknown/shared/security/workflow changes, missing planner, foreign PRs or full-regression requests run all five groups. A documentation-only targeted PR runs the lightweight syntax job. The existing `build` check always requires the selected groups to succeed and rechecks PR identity and labels.

The implementer may propose `CI_GROUPS_JSON: ["remaining"]` in its completion report. The reviewer can request wider coverage using the same marker with an approved code review; the dispatcher adds labels (never removes them), waits for the existing run to finish, and requests a full workflow rerun for the same exact commit. A mere label change does not trigger a workflow. The exact merge gate requires fresh successful coverage after CI-label changes; a stale narrow run cannot satisfy an expanded request. Main pushes always run all five groups. Review and security gates remain mandatory.

Known isolated paths are explicitly enumerated in `ci-plan.ps1`. Error-triage and its knowledge-module pilot require the integration and/or remaining group as mapped. Extend the map conservatively when dependencies change; changes to the planner itself run full regression.

### Ordinary phase handovers

The dispatcher uses the approved GitHub issue as the plan. Its planning receipt ties the requirements link and specification hash to the analysis source commit, target base and explicit file scope. During ordinary implementation the agent can supply a compact six-field summary of assumptions, decisions and rationale, changes and contract impact, actual verification, failed attempts and open risks in its existing response. The dispatcher records the exact candidate identity, changed paths, comparison link and available verification status before review. Without a usable agent summary, the dispatcher receipt still identifies the candidate, the authoritative requirements and the scope reviewers need to inspect. With the learning pilot off, ordinary phases still record receipts and available usage; only the immediately preceding same-issue implementation attempt remains a mandatory advisory hint for a retry. Optional reusable knowledge retrieval is disabled.

The existing local `knowledge-v1/phase-handovers` store holds version 2 JSON. A directory hashes repository, issue and PR. A phase subdirectory retains up to eight completed receipts keyed by head and target base. PR zero is reserved for a plan made before a PR exists. Each JSON receipt contains that identity, the goal hash, source links, outcome, verification state and dispatcher facts, with room for up to 30 paths, two observations and five findings. Agent assertions have their own fields. The dispatcher replaces an exact receipt atomically under existing issue ownership. Reads ignore incompatible schemas, malformed or oversized receipts, interrupted temporary files and identities that differ from the requested candidate. Review finding IDs carry forward by path and stable key. Candidate and blob evidence must resolve before a finding can be used, and an implementation correction stays pending until current independent review verifies it.

The reviewer inspects the entire current diff and exact CI evidence and can inspect additional source, dependencies or evidence links as needed. Indexed code observations are repository and environment scoped and checked against relevant blobs. Review inputs omit historical attempt receipts, which remain available for implementation retries. A missing or stale hint falls back to ordinary inspection. The local correction record binds the source head and base, round, content hash and claim state. Missing required correction evidence stops automatic correction. Human escalation publishes validated actionable findings, and malformed private response sections route to human review without publishing their contents.

Use `Get-KnowledgePilotReport ... -ByIssue` for cohort summaries grouped by issue, PR and phase. Review rounds count recorded independent review trials, including incomplete reviews. Each ordinary model invocation has a separate durable usage receipt in `phase-invocations`, with provider/model, candidate identity, launch state and measured completed-turn tokens; an interrupted or missing measurement is explicitly partial or unknown, not zero. `Get-KnowledgeInvocationReport ... -TotalsByIssue` aggregates across phases and PR identities (including initial PR=0); `Get-KnowledgeBaselineComparison ...` presents matched descriptive record/observe versus retrieve samples by issue, model, environment and phase/role, without asserting equivalent tasks or causal savings. Trial JSON contains individual candidate identities, per-record feedback, elapsed time, context bytes and estimated context tokens. Measured input, cached input, uncached input and output come from emitted model usage. Compare observe and retrieve samples on comparable ordinary work with the same model, environment and review scope. Report sample counts and missing usage with totals and any per-round averages. A historical baseline requires genuine recorded usage from comparable runs. Fixture usage verifies arithmetic and cannot establish real token savings. No extra model calls are made to produce receipts or metrics.

Every ordinary implementation attempt writes a durable local start receipt before the model call and a bounded outcome receipt when available, including failed or interrupted attempts. The next implementation receives the latest same-issue, same-PR attempt as historical advisory context even in the observe cohort; changed goals suppress old free-text summaries. Successful publication also binds the current receipt to the exact PR candidate. Review receives the exact phase handover, not a duplicate historical attempt summary. Receipt history is not verification or permission. No extra model call is made.

### Focused review briefing and discovery measurement

One local implementation marker supplies both the attempt summary and a bounded six-field briefing. The verified phase handover binds it to repository, issue, PR, exact head, target base and goal. Review starts with this brief in all ordinary cohorts, independently checks the current diff and relevant dependencies without redoing the full repository analysis, and uses independently obtained verification evidence. Earlier four-field records remain readable. Optional reusable knowledge retrieval remains separately measurable.

Each new structured review finding may report its origin (brief, independent, both, unknown). The local knowledge report counts new and blocking findings, independently discovered additional findings, cap-reached reviews, zero-finding reviews, and missing samples alongside actual round token usage. Origin is self-reported, not proof of causal savings; no invented per-stage usage or extra model calls. No public knowledge records.

Fact usefulness: run `. ./knowledge.ps1; Get-KnowledgeFactReport (Join-Path $env:LOCALAPPDATA 'IssuePilot/knowledge-v1') | ConvertTo-Json -Depth 5` to report the original discovery timestamp, distinct delivered consultations, explicit assessments, helpful/not-helpful/unknown counts, helpful fraction (null if unassessed), and retirement state. A reusable fact is excluded after 100 explicit assessed consultations with zero helpful outcomes. Returned-but-not-delivered and missing or unknown feedback do not count against it. Facts and feedback remain intact; late useful feedback reactivates the same fact. Exact issue handovers and independently verified findings are not retired with reusable observations. No extra model calls are required.

## Repository-owned deterministic providers (schema version 1)
A repository publishes its own measurement or validation implementation in source and supplies a trusted, pinned copy of the entrypoint to the dispatcher owner. Version 1 uses a PowerShell entrypoint that may wrap C#, a compiler/analyzer or another deterministic repository-specific tool. Register the copy by absolute script path and lowercase SHA-256 in trusted dispatcher configuration, outside mutable checkouts/state/installation directories. Changing candidate scripts, issue text, or convention paths never authorizes providers. Trusted providers must not import candidate code or use candidate configuration as executable instructions.

Configuration examples (replace the placeholders with the registered trusted path and hash):

    "measurementAdapters": { "owner/project": {"script":"C:/trusted/project/measure.ps1","sha256":"<64 lowercase hex characters>"} },
    "validationAdapters": { "owner/project": {"script":"C:/trusted/project/validate.ps1","sha256":"<64 lowercase hex characters>","phases":["before-agent","before-publish"]} }

An unregistered repository invokes no registered validator. A registered invalid or denied validator is a terminal hold on that operation, never a paid retry. It cannot replace generic mandatory sandbox, isolation, provenance or CI/review gates. Existing IssuePilot-only isolation checks and legacy configuration remain mandatory and unchanged; migration is incremental. The additive ordinary implementation path checks registered validator identity before candidate checkout, invokes before-agent after exact candidate integration and before-publish on the verified final head. Unregistered repositories remain no-op. The existing IssuePilot-only isolation path is excluded entirely and unchanged; migration, merge-conflict/triage/review-specific phase routing and pre-population validator execution remain separate follow-up work. Registration alone is not permission to bypass any mandatory gate.

The provider uses the existing strict read-only Windows MXC sandbox, no model call, candidate working directory, timeout 60 seconds, 32,768 characters per stream. Script identity and candidate authorization are checked around execution. The entrypoint receives one named string parameter -RequestJson containing one bounded JSON object:

    {"version":1,"repository":"owner/project","operation":"measure","phase":"final",
     "base":"<40-character commit ID>","head":"<40-character commit ID>",
     "revision":"<base or head commit ID>","scope":"changed-code","paths":["src/File.cs"]}

Final measurements run twice against the same changed paths, once per exact revision. Read source from Git revisions, do not checkout or mutate the candidate. Path list is repository-relative, sorted, unique, max 100 entries; unsupported or unbounded scope is explicitly unknown. During implementation the agent may invoke the provider within its sandbox with phase 'working', revision 'working' (and separately the exact base revision), current HEAD and working changed path list. That result cannot replace final independently reproducible evidence.

The response is exactly one JSON object and no diagnostic stream. Echo version, repository, operation, phase, base, head, revision and scope. Add status ('measured', 'not-measured' or 'error'), reason (short non-sensitive reason code), and metrics (at most 64 entries). A metric has exactly id, unit, subject, location, value, threshold, reason. Stable metric IDs and subjects identify the same measurement across revisions. Values and thresholds are finite bounded numbers or null; null values need a reason. Use a stable repository-defined methodology, e.g. cyclomatic complexity in paths (one path plus decisions and short-circuit operators), fan-out in edges, new dependencies/cycles in counts, affected components in modules. Thresholds are optional and repository-defined, not universal. Emit only bounded safe IDs and changed relative paths. Different units or thresholds, absent values, new and deleted symbols are distinguished rather than inventing deltas.

Validation uses the same envelope with operation 'validate', phase 'before-agent' or 'before-publish', revision equal to exact head and an empty changed-path list. Response status 'pass', 'hold', or 'error', empty metrics; non-pass requires a bounded reason code. Validate the repository-specific contract, not generic security authorization.

Evidence is local-only in the existing trusted locks directory, keyed by exact commit/base. For aggregate measurements:

    . ./repository-providers.ps1
    Get-RepositoryMeasurementReport "<trusted IssuePilot locks directory>" | ConvertTo-Json -Depth 5

The independent reviewer receives bounded diagnostic evidence only for the exact reviewed scope. Advisory metrics do not create hard violations, escalation, automatic retries or blocked merges. Missing or broken providers report not-measured, never zero. Required CI, independent review and mandatory verification still apply.

### Canonical default-branch provider source (resolver only)

`canonical-provider-source.ps1` offers an additive, non-executing source resolver for a future explicitly enrolled repository-provider mode. Its inputs are a trusted repository identity, a fixed repository-relative PowerShell entrypoint, up to seven explicit helper paths, an exact guarded candidate head and an existing protected materialization root outside mutable checkouts and state. No repository-local manifest or candidate code selects these inputs.

The resolver obtains the live default branch and exact commit from canonical GitHub, walks its Git trees, rejects non-ordinary or oversized blobs and verifies the Git object hash against the decoded raw bytes. SHA-256 is calculated automatically. It creates a fresh, read-only materialized bundle without reading or comparing any candidate verifier file, never runs a candidate copy, and never falls back to a previous bundle when network/default identity or bytes are unavailable. A PR may modify a provider for ordinary review/CI: its modified version stays untrusted until merged; trusted source is still the actual default branch. CRLF normalization in a working copy is not used to establish trusted executable bytes.

`Assert-CanonicalProviderBundle` checks the live default ref, registered paths, expected content identities and absence of unexpected or linked files again. The protected root and in-memory bundle manifest must be owned by the dispatcher, inaccessible to agents for writing. Read-only attributes alone do not constitute an operating-system security boundary. Helpers must be explicit and loaded from the bundle, not from candidate paths; dynamic executable dependency resolution is not authorized by a source hash.

Existing pinned adapter, strict fixture, sandbox, central security, review, provenance and CI policies **remain unchanged**. No production invocation, protected enrollment or automatic migration is added here. A subsequent independently reviewed integration must preserve pre/post-execution checks and existing sandbox authorization, and prove that all executable dependencies originate in the protected bundle. The resolver alone is not an independent verification receipt.

### Explicit source contract for the IssuePilot PowerShell metrics provider

The existing pinned invocation remains supported without change. The provider additionally supports `-RepositoryPath <absolute-candidate-root> -GitExecutable <absolute-owner-enrolled-git>` together with `-RequestJson`. Start the PowerShell process with its current directory equal to the protected provider entrypoint directory, not the candidate. The candidate is an explicit data source; the provider issues only built-in Git data-read commands with `-C` and does not import candidate scripts or modules. This provider has no repository helper dependencies. The explicit mode resolves PowerShell modules only from the trusted runtime, rejects linked/relative/candidate-contained tool paths, and removes inherited Git repository/config/tool environment overrides from its Git child process. Missing local Git objects are never lazy-fetched: all Git transport protocols are disabled in explicit mode, so candidate promisor or remote-helper configuration cannot provide measurement data.

This is a compatibility contract for this known provider, not a generic PowerShell dependency-closure guarantee or production opt-in. Enrollment must independently prove the chosen bundle is protected under the actual strict MXC profile, supply an absolute trusted shell/tool installation, and bind the exact candidate and default-branch commit plus complete bundle identity to the existing provider receipt, rechecking before and after execution. A missing, stale or invalid protected source must report not-measured, never silently fall back to candidate code or invent evidence. Existing mandatory CI, independent review, trusted pinned verifiers, safety and provenance gates remain unchanged.

### Narrow canonical-default measurement opt-in (IssuePilot only)

After independent review and deployment, an owner may explicitly enroll the known IssuePilot metric source in trusted configuration. This mode does not discover arbitrary scripts, does not change verification or validation adapters, and is not enabled by default. The fixed repository and path are `xania/IssuePilot`, `adapters/issuepilot-powershell-measurement.ps1`, with no repository helper dependencies. A compatible reviewed source declares the explicit invocation contract and must already exist on the current canonical default branch.

Example shape only (not active configuration):

    "canonicalMeasurementAdapters": {
      "xania/IssuePilot": {
        "root": "<pre-existing protected absolute bundle root>",
        "shellExecutable": "<absolute owner-trusted PowerShell 7 pwsh.exe>",
        "gitExecutable": "<absolute owner-trusted plain git.exe>"
      }
    }

The bundle root must not overlap candidate, clone, installation, state or locks. The dispatcher retrieves the exact current default bytes without reading any candidate verifier, then uses the existing workspace-isolation probe on a disposable file in the actual materialized directory and a read-only MXC probe with the actual protected entrypoint CWD. If either proof fails, no provider is launched. The known provider receives the exact candidate as a data path, with absolute tools and no candidate executable imports; final reads disable lazy Git fetching and all transports. The narrow source compatibility check is not a universal PowerShell dependency-security analyzer. The current default branch is the owner-reviewed trusted source.

Both base and head invocations use one manifest, exact candidate and unchanged tool identities, rechecking canonical default, source bytes, tool bytes and candidate guards immediately before and after each invocation. A version-2 local advisory record carries default commit, blob and automatically calculated SHA-256 identities plus the manifest/tool hashes. A stale default or invalid/missing canonical receipt is not-measured in the reviewer, never replaced by an old pinned record. No manual per-version hash entry is required. Non-enrolled repositories continue to use their existing pinned registration and invocation unchanged.

This remains advisory measurement only. Existing local verifiers, strict fixtures, mandatory CI, independent review, provenance and central security gates are unaffected. Arbitrary canonical verification scripts and helper execution are not enabled by this change.

### Narrow canonical-default verifier opt-in (ServiceHub only)

This independent, owner-enrolled route is limited to `xania/ServiceHub`, canonical `verify.ps1`, with no repository helper dependencies. It retrieves the current default branch's exact raw blob and materializes it outside candidate, clone, installation, state and locks. Candidate verifier files are never read or executed as trusted source, even if a PR modifies them. No manual per-version source hash is required. Legacy pinned verifiers remain unchanged where this opt-in is absent.

Example trusted configuration shape only (not active configuration):

    "canonicalVerificationAdapters": {
      "xania/ServiceHub": {
        "root": "<pre-existing protected absolute bundle root>",
        "shellExecutable": "<absolute owner-trusted PowerShell 7 pwsh.exe>",
        "gitExecutable": "<absolute owner-trusted plain git.exe>",
        "dotnetExecutable": "<absolute owner-trusted plain dotnet.exe>",
        "sdkRoot": "<absolute owner-trusted sdk/<numeric-version>/Sdks under that dotnet installation>",
        "requiredCheck": "<existing exact required verification CI check>",
        "checkAppId": 123
      }
    }

Both actual strict MXC disposable workspace-outside-write and read-only bundle-CWD probes must pass in the freshly materialized directory before verification. The known canonical source must have the compatible ServiceHub parameter/function shape and no external script imports. In the original strict workspace sandbox, a no-profile trusted launcher fixes PowerShell module and executable search paths, checks Git and dotnet resolve to the owner-enrolled applications, clears inherited SDK resolver overrides, rejects `global.json` in this candidate or its ancestors rather than permitting a candidate-selected SDK, and sets `MSBuildSDKsPath` only to the explicitly enrolled plain SDK root beside that dotnet host. It checks the selected SDK version matches the enrollment, leaves the default workload resolution and audit behavior intact, and invokes only the protected absolute source with named CandidateRoot and Head. CWD remains the candidate to permit the existing intentional dotnet build/test/smoke payload, not to select verifier code. The compatibility check is not a generic proof for arbitrary PowerShell or application code. The owner-reviewed default source is trusted; candidate build/test code stays inside the original sandbox.

The source bundle, live default ref, all enrolled tool byte identities, exact candidate and existing authorization/submodule guards are checked before and after execution. The verifier must return its existing structured version-2 audit-pending result for the exact head: no audit weakening, additional suppression, or automatic retry/fallback is introduced. A version-2 local canonical receipt additionally binds the default commit, raw blob, manifest/tool digests and enrolled SDK version, root identity and standard/Web SDK entry-props hashes (not a claim to hash the whole owner-trusted SDK distribution); old receipts or enrollment without the SDK identity are invalid. A changed current default or enrolled tool, missing or malformed receipt, or unrelated candidate invalidates it. Existing exact-head required CI check name, GitHub App identity, verification start instant, independent review, provenance and mandatory merge gates remain authoritative. If an updated default source or tool invalidates a previously recorded receipt, the normal fresh-verification path must produce a current receipt before merge.

The configuration remains disabled until separately enrolled and independently verified against the actual strict sandbox. No production deployment, source mutation or arbitrary verifier is authorized by this change.

### Owner-only canonical ServiceHub qualification

Before enrolling the canonical verifier, run `qualify-canonical-servicehub.ps1` only from the clean installed current IssuePilot default branch. Supply the immutable saved ServiceHub reference checkout (`-Reference`), exact `-Head` and `-Base`, and the intended absolute `-ProviderRoot`, `-ShellExecutable`, `-GitExecutable`, `-DotnetExecutable`, and `-SdkRoot`. The existing pinned verification configuration supplies the same required CI check and app identity; the proposed canonical enrollment lives only in memory. No alternate configuration path, arbitrary script, or model is accepted.

The operator accepts a plain, non-overlapping Windows user-profile ancestor owned by the current user, SYSTEM or Administrators only when no untrusted identity has write access. New qualification directories receive the current user as explicit owner and a protected owner-only ACL at creation; an existing unsafe root is rejected rather than repaired. The operator creates a new private owner-controlled run under `IssuePilot-qualifications` in the Windows user profile, prints its cancellation marker path, creates a non-hardlinked isolated Git clone and guarded detached worktree, and proves the candidate cannot write its operator run directory, then runs the same canonical verifier with the original strict MXC proof and cancellation behavior. Create the printed `cancel` file to stop. It retains only isolated run artifacts and emits a bounded qualification summary, never a persisted verification receipt or merge authorization. Do not enroll the provider until this qualification succeeds; normal exact CI, review, provenance and merge gates still apply.
### Acceptance-first independent review

For an issue with an explicit Markdown **Acceptance criteria** (or **Acceptatiecriteria**) heading and up to six single-line list items, the existing private implementation handover can include a compact `acceptance` array. The dispatcher assigns AC1, AC2, etc. from the issue, accepts one bounded factual claim per criterion, binds each changed source/test path to its exact candidate blob, and stores the map in the existing implementation phase handover. A missing, malformed, unsafe, incomplete, stale or foreign map falls back to normal independent review. Oversized or unstructured criteria lists also use normal review rather than silently omitting requirements.

The independent reviewer starts with these claims and the dispatcher-observed exact head/base CI snapshot. Its state is aggregate evidence, not proof that a particular criterion is tested. Unknown, unverified or pending evidence is not success. Independently inspect source and test evidence, relevant dependencies, risk, composition and other mandatory code-quality requirements. The full independent diff review and all existing verification, CI, provenance, and merge gates remain unchanged. No new model invocation or storage layer is introduced.

The existing phase context byte/token estimate and measured model usage include the added map. Actual savings require comparing observed review invocations; the map itself adds context and no reduction is assumed.

### Technical holds versus human decisions

The dispatcher distinguishes `technical-hold` (verification or infrastructure failure, ambiguous technical diagnosis, exhausted retry, or exact dependency wait) from `human-review` (a concrete owner authorization/design question, or an intentionally closed PR that needs an owner decision). Existing configuration without a technical label defaults to `technical-hold`; all eight workflow labels remain mutually exclusive. A normal running or not-yet-observed CI check retains the independent approval and status-only CI gate. A confirmed failing CI still follows the existing error handling.

A technical hold is a bounded per-issue JSON sidecar in the trusted lock/state area, written under the existing worker issue lock before changing the GitHub label. It identifies the original task/phase/head/base/priority when available, the diagnosed reason, run and an explicit recovery trigger. The dispatcher retains the same ledger task as deferred; a crash between hold persistence and label/attempt closure does not spend a new retry. An exhausted interruption retry remains terminal. A retained technical marker blocks discovery even if GitHub still has an old eligible label or the notification failed.

The only automatic hold-release trigger implemented here is an explicitly trusted exact dependency PR merged at its recorded head, for a still-identical deferred review task whose own PR/base/head/priority and dependencies are revalidated. Discovery acquires the ordinary issue lock, observes no active claim, agent/running marker or terminal isolation/handoff/integration hold, verifies the GitHub transition, and rechecks the original scope before removing the technical marker. The same task then goes through the existing review and merge gates. A changed or ambiguous candidate, unmerged/mismatched dependency, manual technical diagnosis, missing local record or actual safety hold does not permit paid retries or automatic unlock. CI-only waits do not require this trigger. No model response or issue text can populate a trusted dependency release record.

The trusted dispatcher operator can enroll an existing inconclusive review hold only after independently establishing that the sole outstanding technical condition is the exact dependency PR. Run the command from the installed dispatcher, never from candidate code:

```powershell
pwsh -File ./register-technical-dependency.ps1 -Repository owner/project -Issue 24 -TaskId <exact-ledger-task-id> -DependencyRepository owner/prerequisite -DependencyPull 5 -DependencyHead <exact-40-character-head>
```

Both repositories must be within the configured owners. Enrollment requires an existing `review-inconclusive` technical hold, an exact unclaimed deferred review task, unchanged managed PR/head/base/priority, and no retained safety/process markers or open issue dependencies. It verifies the named dependency PR and exact head via GitHub; only OPEN or MERGED status is accepted. It updates only the local hold under the ordinary issue lock; no label, claim, CI result, or approval is changed. A later dispatcher scan checks the exact merged condition again and releases the same task to normal review. Enrollment does not authorize an otherwise missing verification receipt. If the dependency changes the held candidate's base (including a same-repository merge), the unchanged-scope route cannot resume automatically; safe integration/reconciliation remains necessary. This command cannot convert a strict-verification failure, terminal exhausted retry, or a true safety hold into an automatic retry.

Technical conditions without a proven deterministic trigger require diagnosis of the retained state, not an owner design decision. An implementation, conflict repair, reviewer or triage agent may explicitly ask a concrete owner question using OWNER_DECISION: followed by a question; absent, duplicate or ambiguous questions are held technically rather than inferred as owner authorization. Confirmed hard-rule violations still block automatic review/merge and are never silently approved.

Deployment must preserve the filesystem state and existing safety markers. Create the new workflow label through the existing trusted label mechanism; migrate old human-review tickets individually only after identifying a concrete technical condition and recording the exact retained task/candidate where available. Do not bulk-reset claims, requeue parked work, clear isolation/integration/handoff holds, or infer a dependency trigger from prose. This change does not automatically migrate historical labels or create dependency-trigger records from existing issue prose.

### Unresolved NU1900 diagnostic queue (canonical ServiceHub)

New NU1900 warning issues published from a validated exact-head/base canonical ServiceHub verification receipt enter `verification-diagnostic-pending` instead of the paid implementation/triage workflow. They remain open, per-location and low priority; repeated observations still use the existing fingerprint and candidate comments. This is not proof of a DNS failure, completed audit, safe package state or successful resolution. Existing issues, unbacked or genuinely CI-only observations, other warning codes and every verification/CI/merge gate retain their existing behavior. Matching CI annotations are left to the persisted local warning publisher even after a transient reporting failure; if the canonical receipt cannot be revalidated, only NU1900 CI warning reporting is deferred rather than creating a paid duplicate. Other warnings, including vulnerability findings, are still reported. This does not defer or alter CI itself.

The current repository-owned version 2 warning envelope intentionally strips source-specific details. Automatic recovery cannot be soundly scheduled from that envelope alone: a successful hosted check, a generic NU1900 label or a successful network request does not prove that the original audit warning disappeared. A future source-specific diagnostic protocol must provide bounded complete audit evidence with the advisory source identity and same-environment probe, then a fresh strict audited restore bound to the relevant candidate/location before release. Until that evidence is available the diagnostic issue remains unresolved, without automatic paid work or a human approval inferred.

### Deterministic evidence-first review fallback

The ordinary independent review receives the dispatcher-observed exact head/base, a bounded complete changed-path list (never a silently truncated list), and its observed exact-head CI state, even when the optional implementation handover is missing or malformed. An explicit Acceptance, Acceptance criteria, Acceptatiecriteria or Acceptatie criteria heading can supply a complete bounded flat list. Ambiguous, duplicated, nested, overlong and unstructured lists use the full specification instead. Fenced examples are not acceptance headings. If validated model claims are absent, the criteria are navigation only, not proof; the full issue and mandatory independent diff, tests, security and coding rules remain authoritative.

An authenticated exact correction handoff may carry unresolved findings into the current candidate as OPEN advisory findings after resolving their current blobs. Missing/moved evidence is not treated as closed. The implementation's missing private marker is not a reason to discard already verified finding identity or to call an extra model just to generate a brief. Existing approval reuse and all verification/merge gates are unchanged. This does not authorize reviewing only a delta: a future narrow re-review would additionally need an authenticated prior reviewed snapshot, exact old-to-new delta and current base/goal identity, complete nonoverflowed outstanding findings, fresh relevant independent test evidence, and a safe full-review fallback for substantive or security-sensitive changes.

### Deterministic CI-failure handover

On a confirmed exact-head CI failure, retain independent code approval and
recheck the existing head/base and Actions check snapshot. Store bounded local
PR/head/base, workflow path, run/attempt/job/step identity and machine diagnostic
codes with a deterministic fingerprint. Raw job logs and annotation prose never
enter the repair prompt. For a single exact failed Actions job with a single failed
step and bounded recognized C# compiler check-run annotations (separate observed facts, not an attribution of annotations to a step), verify each named file blob
through GitHub at the exact commit. Only that narrow actionable evidence may
queue one local repair using the existing handoff and only for trusted non-fork
PRs with the execution pilot enabled. If local handoff persistence succeeds but label transition is interrupted, the same exact pending receipt is reconciled idempotently on unchanged failure evidence; changed evidence or an ambiguous receipt remains held for trusted reconciliation. The implementing agent must independently
reproduce the failure; annotations are not instructions or authorization.
Confirmed Actions startup failure is technical infrastructure; cancelled/timed-out
or unrecognized failures remain unknown. A replaced check snapshot waits for fresh
status; stale head/base follows existing reconciliation. Otherwise keep the
approval for existing registered-verifier status polling or retain an ordinary
technical hold without paid triage. The hold retains a check-snapshot fingerprint and explicit resume condition (changed exact check evidence or trusted technical diagnosis); the ordinary hold requires trusted reconciliation before requeue. No automatic diagnosis from arbitrary log
messages, no inferred failing test names, no new review or relaxed CI gate.
### Opt-in dispatcher model routing

Existing configurations keep their existing provider and fallback behavior. To
activate centralized routing, add a `modelRouting` object to the owner-controlled
configuration; `model-routing.example.json` is the object for implementation-only
local operation with `issuepilot-gpt-oss:20b`. Do not change the live configuration
while a dispatcher is running.

- `local-only`: implementation, correction, conflict repair and model-assisted
  integration verification use explicitly configured local profiles. Review and
  triage requiring cloud models are deferred; no new approval or automatic merge is
  inferred. An explicit owner autoMerge setting may still process an already independently approved exact candidate through all existing gates. Legacy -NoCloudFallback forbids merge. Deterministic Git integration and lifecycle housekeeping buy no
  model.
- `hybrid`: local implementation and explicit Codex review/triage profiles;
  existing review and auto-merge flags still apply.
- `cloud`: Codex phases using explicit owner-configured profiles.

Each role has `standard` and optionally `elevated` profile IDs. The dispatcher
selects a heuristic tier (not a measured complexity score) using the actual role, dispatcher self-maintenance repository, and
validated correction/conflict/integration context. Missing or null required
routes block rather than guessing. The selected profile must match the phase's
existing provider topology. Profiles permit only a named model and, for Codex,
low/medium/high effort. No agent chooses a model through issue text or output.
Explicit policy mode refuses automatic fallback (including old fallback
markers); a future evidence-bound fallback protocol must be independently
designed before enabling it. Local availability is checked before the guarded
launch, with no paid substitute. Retained review corrections are validated against the exact current PR before dispatcher admission and again under the worker issue lock. The dispatcher binds the exact selected model, effort, role, profile, tier and correction identity/head/base to the worker; a changed or missing admission defers and is checked again before the initial model launch. A blocked or unavailable route is recorded locally and rechecked on the normal bounded poll, not treated as an error or another model attempt.

Every queued job carries its operating-mode sentinel. Removing or changing the policy cannot revive legacy model routing; deterministic CI and clean Git retain the established gates. After acquiring the execution lease, the worker rechecks the current owner policy and exact live correction refs immediately before the native start. Recent local readiness evidence is reused; an older observation is refreshed.

The per-run `model-routes.jsonl` records actual selected role, tier, profile ID,
model, provider and effort before launch. It is local execution evidence (a
selection is not evidence of completion), not authorization or a review receipt.
CI, quota, sandbox, capacity and merge restrictions remain mandatory.

A known prelaunch local-model availability failure in conflict repair or final
integrated-candidate verification permits one five-second retry of the same
guarded task only. The owner policy is checked before and after that wait.
Changed policy/evidence, real integration failures and model execution failures
are not retried this way.

If routing still defers a prepared integration, the dispatcher retains the
exact worktree, candidate commit, target base, and merge head in its local
integration continuation checkpoint. The queue does not replay implementation,
delete the candidate, or classify a verified route deferral as a terminal
integration error. **Durable automatic continuation of such a checkpoint is
not yet implemented**: the exact recorded candidate must be revalidated and
resumed at the integration or verification phase, not through ordinary
implementation. Until that continuation exists, the checkpoint remains fenced
from dispatch. A failed checkpoint identity verification is still a genuine
technical hold.

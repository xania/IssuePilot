# SCM fixture host candidate (not activated)

This additive candidate preserves the independently approved 6c45ab signing
protocol. It does not change the ordinary account, existing watcher, agent
token, provenance runtime, GitHub credentials, repository access or live config.

## Source and installed layout

The .NET 10 windows executable in signer-host implements the native SCM
service dispatcher/control handler/status lifecycle (own process), rejects
command-line arguments and direct console launch, requires the exact
NT SERVICE\IssuePilotSigner service virtual account, a restricted token and
non-administrator role, verifies the same SID is actually in the restricting SID list, and starts a single fixed service runner (or the one-shot fixture bootstrap from the isolated immutable bootstrap config). The binary
must be independently reviewed, built, hash-pinned and installed as
Program Files\IssuePilotSigner\IssuePilotSigner.exe. Fixed runner, trusted
service-inbox-worker.ps1, dispatcher-signing-inbox.ps1, dispatcher-receipt.ps1
and fixture-service.json are copied only from reviewed source; no candidates
or arguments may determine the executable, script, cwd, tools or signing path.
SCM stop kills only the fixed worker tree after signalling and bounded drain;
interrupted operation claims remain durable and are not retried.

The host expects a **separate** complete official PowerShell ZIP distribution
at Program Files\IssuePilotSigner\runtime\pwsh.exe (absolute, plain path,
including its Modules directory). It never falls back to machine-wide
PowerShell, PATH, WindowsApps, the owner's profile or the existing protected
dispatcher runtime. The current machine has .NET 10 and a verified official
portable distribution, but the service-specific root is not installed.
The service must never be granted access to the existing owner-only runtime.

The fixed runner is launched from the immutable installed service root with
no profile, no interactive input, an explicit system-only executable search
path, dedicated module path, and service-owned private temporary directory.
The child environment is rebuilt rather than inherited. The script checks
its exact PowerShell home and restricts the module path before loading helpers.
This reduces search-path ambiguity; the complete protected runtime and ACL
qualification (below) remain required. No service is started by these tests.

The runner is deliberately disposable-fixture-only. The separate SCM bootstrap mode accepts only the exact immutable mode-only JSON and creates a fresh disposable key under the restricted service identity. It cannot run the inbox or create a production key. The signing runner requires fixture mode
and repo names fixture/... in the protected installed JSON and uses exactly
ProgramData\IssuePilotSignerFixture. It never creates a key or enables
production. Expected fixture layout:

    private/disposable-key        (service-only)
    private/read-canary          (same ACL)
    private/temp/               (protected service-only scratch; no executable inputs)
    private/bootstrap.claim     (create-only, retained on interruption)
    private/bootstrap.complete  (written last, binds public key)
    public/disposable-key.pub   (service creates, trusted owner reads)
    inbox/                       (trusted unsandboxed owner submission;
                                  service claim; strict agents cannot write)
    processing/                  (service-only; claimed request retained)
    nonces/                      (service-only operation claims)
    proofs/                      (service creates, trusted owner reads)
    config/immutable-canary      (fixture service-read/agent-write-denied)

The actual fixture-service.json is protected in the immutable installed code
root (owner/admin installation authority, service read-only). Explicit public
fixture identity and public key are required; no production repo IDs or
credentials. Probe requires an equivalent config canary. No service account,
ACL, key or fixture configuration has been provisioned.

## One-shot inbox

Owner writes a bounded JSON request to a unique temporary file then atomically
publishes nonce.request.json in inbox. Worker chooses only exactly nonce-named
files, rejects links (including hardlinks), bounds input and claims by
create-only atomic move into service-only processing. It checks name/nonce
match after claiming, strictly validates exact canonical operation and commit
bytes using approved core, claims nonce and repo+commit before signing. The
only child tool is system OpenSSH with fixed SSHSIG namespace, stdin canonical
bytes, bounded timeout/output and no SSH agent environment. No service
listening pipe, HTTP endpoint or arbitrary signing payload. No processing
directory replay on startup; malformed, failed and interrupted claims are
retained for trusted owner diagnosis. This code relies on actual ACL and MXC
isolation, not directory names; that proof remains pending.

## Required integration before production (separate reviewed changes)

- Add the exact guarded dispatcher request composer AFTER
  Invoke-DispatcherOwnedProvenanceCommit creates and checks actual head,
  ordered parents and expected tree. Capture raw commit bytes with bounded
  guarded Git, not a candidate file or reconstructed text; include immutable
  owner/repository IDs, exact operation, nonce. Atomic CreateNew publication in
  owner-authorized inbox, no arbitrary external invocation. Existing callback
  currently consumes bytes; replace with explicit structured inputs/results
  at the guarded caller, test failure before publication.
- Service returns the create-only receipt in service-owned proofRoot. Change
  caller to verify that exact receipt and not write it locally. Separate
  transient verification scratch from proofRoot: trusted dispatcher-only
  scratch, explicit plain directory outside candidate, bounded and create-only;
  read-only receipt access. Verify public key pin and exact head/base both
  before and after waiting for service response, preserve existing provenance
  and review/CI gates. Timeout/invalid/missing signed receipt retains commit,
  never publish. No fallback raw application signing.
- Publish fixture host only after source review. Bootstrap a reviewed
  SCM-compatible executable with demand start and virtual service identity,
  restricted service SID and minimal privilege list as described in
  SIGNING-SERVICE-DESIGN.md. Inspect actual service token after installation
  and restricted SID state; do not run as LocalSystem or elevate account.
  Creation/ACL changes and initial trusted service start are distinct deployment
  steps. Fixture key must be generated under actual service identity directly
  in service-only fixture protection. The additive fixture-only bootstrap is
  documented in SIGNING-SERVICE-RUNTIME.md; independent review, actual
  provisioning and first start still require approval. No key, ACL or
  service configuration has been provisioned by this candidate.
- Actual strict MXC tests on both read-only and workspace profiles run from
  installed, reviewed, hash-pinned disposable probe, existing controlled
  no-model execution, same homes/permissions as ordinary agents. Require
  explicit access-denied opening key and read-canary; deny direct signing,
  key/config/proof writes, inbox create/write/modify/delete/rename/link/ACL
  changes. Test existing file identity/contents hash before and after and
  trusted positive control (service reads/signs, owner submits/verifies, owner
  cannot read private key). No inherited signing handle. Repeat after service
  restart. A probe failure, missing filesystem permission or uncertain evidence
  leaves production disabled. The candidate probe now accepts the exact fixed
  fixture root; no production directory accepted.
- Only after independent source review, successful actual disposable service
  proof and approved activation create one production Ed25519 key inside
  protected service identity, enroll only public key, finish all runtime
  provenance integration, and verify fail-closed review/merge/CI. Production
  runner mode remains unimplemented in this candidate.

## Verification (not service installation)

Offline .NET 10 SDK build using empty restore source, no packages; direct
console invocation must produce SCM connection error 1063, arbitrary argument
returns 2. Ordinary caller executing fixed PowerShell runner must fail before
loading source. A public-only inbox fixture (no new keys) exercises atomic
one-shot claim, nonce filename mismatch, malformed input, hardlink rejection,
retained interrupted claim and no reprocessing. The approved signing core
fixture was already verified with disposable Ed25519 by the earlier review;
no new key generation is required for this additive fixture. No actual SCM,
DACL or read-sign isolation is proven by these source tests.
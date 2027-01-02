# Dedicated portable runtime qualification (not installed)

Use the supported Microsoft PowerShell ZIP installation method rather than
granting the service access to the owner's existing provider installation.
See [Install PowerShell on Windows](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows).
The source candidate assumes one local Windows server and an administrator
performing the **installation only**. The actual service runs without
administrator membership or elevated privileges, under the exact restricted
virtual account.

## Evidence and proposed layout

The verified official 7.7.1 win-x64 ZIP has SHA-256
`8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48`.
Its `pwsh.exe` has SHA-256
`1d95a10b09d3d2de2afbd95b2094a7de1c4c7196381b73c4a47cb3338109861d`
and valid Microsoft Authenticode. A read-only qualification compared all 810
extracted files (268,705,113 bytes) to their exact archive entries, checked
for missing/extra entries and reparse points, and verified the owner's
existing runtime ACL is restricted to owner, SYSTEM and Administrators.
That root remains unchanged. Those checks are evidence for the distribution,
not an actual service-accessibility or service-isolation test.

Prepare a standalone tree, no inherited/symlinked/shared runtime objects:

    Program Files/IssuePilotSigner/
        IssuePilotSigner.exe (and its reviewed .NET files)
        service-runner.ps1
        service-inbox-worker.ps1
        dispatcher-signing-inbox.ps1
        dispatcher-receipt.ps1
        fixture-service.json
        runtime/ (complete official ZIP, including Modules)
    ProgramData/IssuePilotSignerFixture/
        private/temp/ (service-owned scratch)
        public/ (service writes, ordinary trusted owner reads)
        ... (the disposable fixture layout in SIGNING-SERVICE-HOST.md)

After authorization, a trusted administrator creates the service-specific
root and protects the complete tree **before** adding files. Resolve the
actual service SID for the virtual account from SCM; do not grant generic
Users, Authenticated Users, an agent account or the ordinary owner's existing
runtime ACL extra access. The new immutable code and runtime tree has
installation authority (SYSTEM/Administrators) and only this service SID
read/execute, inherited into all files/directory components as needed.
No service write, create/delete/rename, ownership or ACL-changing rights.
The separate fixture private tree and its temp directory have protected, inheritable service-only FullControl ACLs, with directory ownership restricted to the service SID or SYSTEM/Administrators. They allow only service identity access during
ordinary operation; install authority must not be confused with a guarantee
against elevated administrators. Verify plain ancestor paths, protected DACLs,
exact service SID ACEs, and absence of junctions, symlinks, hardlinks or
unreviewed executables. Require service read/execute of the complete runtime
and installed .NET/System OpenSSH dependencies; do not copy or modify those
system installations. Reverify the full ZIP-derived file manifest and
reviewed source/binary identities before any service start. Runtime updates
require the same independent distribution verification and dedicated root
replacement, not a fallback or user-supplied command.

## One-shot disposable bootstrap, not executed

After independent source approval and separate operator authorization:

1. Create the restricted demand-start SCM service and fixed protected
   roots described above. Ensure private and private/temp are each protected
   with only the exact service SID inheritable FullControl; owner must be
   service SID, SYSTEM or Administrators. The code checks that exact ACL
   before creating anything. Protect the installed runtime and config file;
   create public/ service-write, ordinary owner-read only. Do not provision
   a private key, claim, completion record, public export or read-canary in advance.
2. Install the reviewed host, complete distribution and fixed scripts.
   Write protected fixture-service.json with exactly this object, at most 4096 bytes:

       {"mode":"disposable-fixture-bootstrap"}

   No request parameters, repository IDs, input path, key name or other
   config fields are allowed. The host verifies its exact user SID resolves
   to NT SERVICE\IssuePilotSigner, rejects any administrator group, calls
   IsTokenRestricted and CheckTokenMembership for the exact restricting SID,
   and enforces the installed path. This is a stronger fail-closed identity
   check, not evidence yet of the actual SCM token.
3. With explicit approval start the fixture service once. The bootstrap
   reserves a create-only private/bootstrap.claim before launching fixed
   system OpenSSH in private/, without inherited credentials, arguments
   or input. It creates only private/disposable-key (Ed25519), its .pub,
   a 32-byte read canary, and validates private ACL and public-key type.
   It writes the public-only export public/disposable-key.pub and writes
   private/bootstrap.complete **last**. The service exits after bootstrap;
   no inbox servicing occurs in this mode. It never overwrites any artifact,
   repeats an interrupted generation, accepts other caller paths or creates
   a production key. If anything fails, stop and retain the disposable
   fixture for trusted diagnosis, not a retry or partial-state repair.
4. Ordinary trusted owner reads only the public export; then, only after
   evidence of successful completion, replace the protected config with
   the exact previously reviewed signing shape (mode disposable-fixture,
   fixture identity, the exact public key value and bounded fixture-only
   repository allowlist). No production repo IDs. On subsequent start the
   host verifies the exact private ACLs and claim/completion/public export,
   existing private/public key and canary; the runner requires the config
   public key to match the private completion record before the original
   inbox protocol. Missing or partial artifacts prevent signing. Perform
   the actual disposable positive and negative proofs below.

The owner-only provider runtime ACL is never changed. Only the trusted
administrator may provision the new service-specific root and SCM identity;
the service itself runs without administrator privileges. No admin operation
or real service key generation has been performed here.

## Negative proof before any production key

1. Complete independent review of the fixture-only host and bootstrap. Create the restricted demand-start SCM service only after owner
   approval; inspect the exact token/SID, privilege list and actual
   non-administrator role. The existing source check alone is not that proof.
2. With no production key, qualify actual service start and complete runtime
   read/execute, fixed working directory, exact module path, and no service
   write to its runtime/config (sacrificial canary in equal DACL). Fail closed
   if the restricted identity cannot resolve/read all runtime dependencies.
   Keep existing owner-only provider runtime inaccessible to the service.
3. From the trusted owner/dispatcher submit one exact disposable fixture
   commit request and verify one service-owned receipt with the fixture
   public key. Confirm ordinary owner cannot open the private key or private
   canary, or change processing/nonce/proof/config state. Restart fixture
   only when authorized and verify retained one-shot claims are not repeated.
4. Run the operator-only `tests/fixtures/dispatcher-signing-boundary-probe.ps1` explicitly; never include it in automatic CI without a provisioned disposable fixture. Run the actual reviewed strict MXC no-model probe for **both** workspace
   and read-only profiles (identical launcher identity/settings as agents).
   Require explicit access denial for key/read-canary, direct signing,
   inbox create/append/rename/delete/link/ACL alteration, runtime/config
   replace/write/delete/rename/link/ACL alteration, and proof/nonce state
   tampering. Compare actual canary/file identities and bytes before/after;
   require positive service and owner-path controls. Do not infer isolation
   from missing files, process-creation failure, or an unexecuted probe.
5. Any missing or ambiguous evidence stops progression. Only after review,
   explicit owner-approved activation, and proven disposable fixture isolation
   may a separate service-only production key/bootstrap and guarded dispatcher
   provenance integration be designed/deployed. No private key creation,
   service installation/start, ACL modification or repository enrollment
   was performed by this source candidate.

## Deterministic source qualification

`tests/signer-host-runtime.ps1` compiles the host and a fixture using the
local .NET 10 SDK with no package source. It inspects the actual private
launch-plan builder against disposable non-executable placeholders, including
exact runtime executable, CWD, flags, environment and rejection of missing
components. The fixture also checks exact bootstrap mode and fixed keygen plan, a create-only claim, valid/invalid public-key shapes, and the raw private ACL classifier using only in-memory ACL objects. It does not invoke either builder's output. Direct argument-driven/non-SCM host entry is rejected. The ordinary caller
must also be rejected by the actual runner before loading helpers.
`tests/service-signing-inbox.ps1` exercises the existing public-only
one-shot protocol and exact identity literal. `tests/service-fixture-receipt.ps1` uses a key generated solely in an isolated temporary fixture, exercises the actual stdin OpenSSH signing wrapper and mailbox flow, and verifies the exact receipt without replay. None is evidence of actual
restricted service token, ACLs or strict agent denial.
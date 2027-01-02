# Dispatcher signing service candidate: NOT PROVISIONED OR ACTIVATED

Trust boundary: ordinary unsandboxed owner and dispatcher are trusted. No claim
is made that a service can distinguish other unsandboxed programs using the
same Windows owner token. Strict MXC agents are untrusted. User account,
agent identity, GitHub credentials, and token scopes stay unchanged.

## Candidate scope and limitations

The isolated protocol core in dispatcher-signing-inbox.ps1 accepts only v1
exact commit requests, full commit-object bytes, allowlisted immutable repo and
owner IDs, explicit operation, and nonce. It rejects mismatched ordered parents,
tree, hash, duplicate fields, unknown repository, replays, and arbitrary
payload. The service-only capability signs canonical SSHSIG bytes and publishes
a create-only receipt. The fixture proves this with disposable Ed25519 keys and
the actual Git hash-object command. It does NOT prove ACL or OS identity.

Do not expose the pure core as a pipe/HTTP endpoint. The service host must claim
one bounded nonce-named JSON file from an owner-writable, MXC-agent-denied inbox
by moving it into its private directory, checking size, non-link identity and
name/nonce before parsing. No request-provided paths, commands, scripts, network
or GitHub calls. Only the service may create nonce ledger entries, create-only repository+commit operation claims, and receipts. Reserve the operation before signing, retain failed/interrupted claims, and do not retry them automatically.
The inbox may be readable by agents only if it contains no secrets; its write,
create, rename/delete rights must be denied for both strict profiles. No
inherited signing handle or callable signing endpoint is provided to agents.

Trusted dispatcher creates commit itself via the existing guarded operation,
verifies exact parent/tree/commit, reads exact raw Git object using bounded
guarded native Git, then deposits the one-shot request. Service does not need
repository access or GitHub credentials. The OS authorization of the request
file and approved guarded dispatcher operation together establish provenance;
the raw object alone is not proof that the dispatcher created it. Any ordinary
unsandboxed owner application remains within the explicit trust model.

Existing foundation callback currently accepts only canonical bytes and writes
the receipt itself. Before integration, change the callback to compose the
structured request after the guarded operation and consume the service-owned
receipt; separate verification scratch from service-only proofRoot. Do not
replace trusted caller gates, or let the dispatcher overwrite service receipts.
Integrate across all authorized operations as specified in PROVENANCE-DESIGN.md.

## Windows bootstrap (documentation only; not executed)

Use a reviewed SCM-compatible service executable, not pwsh.exe or a script
masquerading as a service. Service binary and script/config must be installed
into a plain owner-admin protected immutable path, readable but not writable by
the service. No service-host implementation is supplied by this protocol core.

Example SCM creation shape after independent review and owner approval:

    sc.exe create IssuePilotSigner binPath= "C:\Program Files\IssuePilotSigner\IssuePilotSigner.exe" start= demand obj= "NT SERVICE\IssuePilotSigner"
    sc.exe sidtype IssuePilotSigner restricted
    sc.exe privs IssuePilotSigner SeChangeNotifyPrivilege

Verify virtual-account syntax/support and restricted token actual state on this
machine before running. A restricted service SID may require restart per SCM
documentation; don't restart the machine or start any service without approval.
Do not provision service on LocalSystem, add it to Administrators, enable
ssh-agent, grant broad network/GitHub rights, alter ordinary account, or use
agent credentials. Do not install or activate if any required operation is denied.

References: Microsoft SERVICE_SID_INFO and service isolation/least privilege,
https://learn.microsoft.com/en-us/windows/win32/api/winsvc/ns-winsvc-service_sid_info
https://learn.microsoft.com/en-us/windows/win32/services/service-changes-for-windows-vista
Microsoft StartServiceCtrlDispatcherW:
https://learn.microsoft.com/en-us/windows/win32/api/winsvc/nf-winsvc-startservicectrldispatcherw

## Required production-boundary proof, not yet run

1. Create matching disposable fixture directories and keys under the proposed
   service identity first. Explicit DACLs: service-only read/write key and
   nonce, service-write and owner-read receipts; owner-only create/write inbox
   with service processing rights, agent denied. Owner/admin protected
   service code and enrollment config (service read only); no agent rights to
   write/change ACL/delete/replace. No inherited broad grants or links.
2. Service under actual non-admin restricted token performs positive read,
   creates nonce/receipt and signs fixture key; owner dispatcher can submit and
   read/verify expected receipt, cannot read production-key-like disposable
   fixture file. Show only booleans and identities, no key material.
3. Trusted runner verifies fixture ownership, ACL equivalence, existing
   sentinel identities and hash-pins tests/fixtures/dispatcher-signing-boundary-probe.ps1
   outside candidate. Run no-model strict MXC :read-only and :workspace with
   actual configured homes/profiles, unchanged tokens, candidate cwd, bounded
   timeout/output. The probe rejects unknown or missing file errors as proof,
   attempts direct SSHSIG with the disposable key, and must return all true.
   Its unique blocked-test filename is not a request. Check neither write probe
   nor signature was produced; negative attempts must not change any sentinel.
   Independently test ACL change, file deletion/rename, replacement/link attempts
   on disposable sentinel in both profiles. Check token owner and ACL again.
4. Verify normal owner submission, no agent submission, no general-purpose
   IPC/ssh-agent handle, malformed request and replay denial, exact service
   receipt identity. Restart service/probe and repeat. Only after all pass,
   create one production key directly inside service-only protection, enroll
   public key in trusted config, complete provenance runtime gate integration.
   If any test cannot run or gives ambiguous evidence, activation remains off.

No production key, account, service, ACL or enrollment changes have occurred.
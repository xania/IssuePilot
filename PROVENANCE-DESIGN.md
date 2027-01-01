# Commit provenance foundation (#28) — not activated

This candidate factors the existing owner-signature comparison into one exact
range verifier shared by submodule snapshots and ordinary PR snapshots. It
does not change the active dispatcher workflow, GitHub branch protections,
CI/review policy, or credential permissions.

## Proof format

A dispatcher receipt is version 1, UTF-8/ASCII canonical LF-delimited data
under the SSHSIG namespace issuepilot-commit-provenance-v1. It binds the
canonical GitHub repository name and immutable repository ID, owner numeric
ID, enrolled dispatcher identity, allowed operation (implementation,
base-integration, merge-conflict), exact commit SHA, exact tree SHA, and
ordered parent SHAs with explicit count. The detached signature is serialized
as base64 of the OpenSSH armored signature; verification pins a single
Ed25519 public key. Repository rename, key rotation or altered fields are
fail-closed, not implicit re-enrollment. The receipt file name is repository-ID
plus commit SHA; file contents, not the file name, establish authenticity.

GitHub-authenticated owner signatures remain the existing alternative. An
unsigned author/committer name or GitHub email association alone is never
proof. Existing default-branch history is excluded from range verification.
Ordinary PR verification authenticates the actual PR base branch, head
repository and exact current base/head refs before and after range enumeration.
The local fetched object graph is checked independently against the authenticated
complete new-commit set and every receipt's tree and ordered parents.
Read-only fork review can explicitly allow a fork; that permission never
authorizes automated merge or arbitrary fork checkout.

## Trusted entry points

- Assert-ExactPullRequestProvenance verifies exact authenticated metadata
  plus non-executing local Git objects. The trusted caller must already have
  established the correct origin and fetched the exact target repository's
  pull ref under the existing guarded Git configuration.
- Open-ProvenanceGuardedPullRequestWorktree wraps existing no-checkout
  registration and guarded population, checking before registration, on both
  sides of population, and again before handover. The caller holds the
  existing issue/worktree lock. A stale or unverified snapshot throws.
- Invoke-DispatcherOwnedProvenanceCommit is a candidate-only operation
  helper. The trusted caller provides the verified parent snapshot, staged
  tree, optional exact merge parent, and a protected signing capability. It
  creates the commit itself under the existing guarded Git helper. Only after
  matching the newly produced Git object and ordered parents does it invoke
  the capability with canonical bytes. It independently verifies the returned
  signature and creates the receipt file once; failures retain the local
  commit and must not authorize publication. It has no private-key path,
  production signing endpoint, or mechanism for an agent to request a signature.

## Remaining integration and owner-controlled enrollment

The existing sandbox's broad read access does not establish that a private key
stored merely outside the candidate is inaccessible to an agent. Production
activation requires the owner separately provision a stable Ed25519 identity
in a protected dispatcher service/account inaccessible to agent processes, and
pin its public key and identity in trusted configuration. Its signing capability
must be inaccessible to agents, not a general-purpose signing oracle. Enroll
and rotate/revoke only through that owner-controlled boundary; retain and
revalidate evidence against the current enrolled key. Provision the protected
receipt directory outside all agent-writable paths. The fixture test keys
are disposable and never enrolled or used in production.

Do not activate or merge an unmerged unsigned candidate without proof. This
foundation is not the completed runtime enforcement of #28: before activation
the dispatcher must route *every* ordinary/reused/repair/conflict/review
materialization, submodule receipt lookup, local unpublished commit recovery,
publication and automatic merge through the same fail-closed provenance checks.
The protected signer capability must be wired to the actual dispatcher-owned
commit operations; immediately before agent launch and merge, recheck the
exact current remote head/base and verified local object identities, retaining
the existing sandbox, CI and independent review requirements. On a trust
failure stop the issue under its lock and request human review with bounded
sanitized SHA/reason; no model repair or retry. No external/manual GitHub merge
path is enforced by this foundation. Human merges through GitHub remain the
owner's trust decision.

Run pwsh -NoProfile -File tests/commit-provenance.ps1 and
pwsh -NoProfile -File tests/submodule-provenance.ps1. The former creates real
disposable fixture keys, verifies authenticated metadata through fixtures and
actual local Git graph/guarded checkout operations, and exercises the signer
capability mock with real fixture SSHSIG. It does not access production keys,
make public writes, or establish the production signing isolation boundary.

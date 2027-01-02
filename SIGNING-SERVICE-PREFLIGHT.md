# Read-only signer preflight CLI — operator qualification only

This separate .NET 10 managed CLI is the only executable in this checkpoint.
It has a fixed compile-source allowlist and no project reference to the
installer library. Only the independently reviewed read-only branch is materialized in standalone source; the inactive installation/write branches are not included. No native directory creation, write access, ACL mutation, staging, SCM or service activation methods are present. Native relative inputs use FILE_OPEN, read-only access and no
reparse; no configurable disposition, access or descriptor. Native imports
are restricted to System32. The assembly import fixture verifies no installer/SCM/staging types or write method/import is linked. The standalone materialization preserves the reviewed active read-only method bodies/imports; source/test review still applies.

This CLI does not create a service/root/key/config, change ACLs, run the
signer or runtime, enable SCM, or start anything. It returns exactly one
JSON line; success lists only exact approved digests, counts and booleans;
failure returns ok=false and a fixed stage, no username, SID, supplied paths,
exception detail or secrets. A success is evidence of the read-only checks
at that instant, not authority to register, install, enable or start.

## Before any admin run

Independently review exact source, CLI binary and three payload artifact
hashes (DLL, deps.json, runtimeconfig.json). Reproduce the build
nonadministratively from the reviewed source with the local SDK and no
external package source. The operator must independently check the expected
hashes and ensure all three files and the .NET host/runtime themselves
are in administrator-controlled immutable locations before elevated
execution. Do not run from an owner-writable worktree or downloads path.
Use trusted system .NET host by absolute path from an operator-controlled
working directory and clean environment: no DOTNET_STARTUP_HOOKS,
DOTNET_ADDITIONAL_DEPS, DOTNET_SHARED_STORE or alternate runtime/loader
configuration; no untrusted profile, launch-settings, PATH or dynamic
startup components. A managed program cannot establish the trust of its
own pre-execution loader. Operator transport/environment qualification
and independent review remain mandatory. No self-elevation or admin
execution has occurred.

The exact official release is Microsoft PowerShell v7.7.1
PowerShell-7.7.1-win-x64.zip:
https://github.com/PowerShell/PowerShell/releases/download/v7.7.1/PowerShell-7.7.1-win-x64.zip
size 115465936, SHA256 8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48.
Require complete archive verification (810 files, 268705113 uncompressed
bytes) and an independently pinned manifest of all eight reviewed host
payload files and every archive member. Manifest sourceCommit must match
canonical b687bd0cc3081e31f2e981491ced79aedb837228. Build the signer host
without elevated execution and compare its four output files from two
deterministic builds; embed no credentials. Pin the manifest SHA256 out
of band. The separately extracted exact pwsh.exe is input data only;
do not run it. Its hash is checked against the verified ZIP and then
WinVerifyTrust cache-only/no-UI verified signer is checked. Missing
official asset, manifest, valid signature or cached revocation evidence
fails closed.

## Fixed CLI arguments (ordered pairs)

--operator-sid EXPECTED_TRUSTED_ADMIN_SID
--package-directory ABSOLUTE_PACKAGE_DIR
--manifest-sha256 INDEPENDENTLY_PINNED_MANIFEST_SHA256
--archive-directory ABSOLUTE_OFFICIAL_ARCHIVE_DIR
--archive-leaf EXACT_ARCHIVE_FILENAME
--extracted-runtime-directory ABSOLUTE_EXTRACTED_PWSH_DIR

Only the operator separately authorizes and executes the exact reviewed
read-only CLI in a verified trusted administrator session. Ordinary
tokens fail at operator-token before any package/path/trust-provider
operation. No installer action follows automatically from any report.

The actual default SCM DACL, restricted token, service-only ACLs, disposable
service positive/strict MXC negative probes, demand-start enable and final
production key enrollment are separate work and approvals; this CLI
cannot perform them.

## Regression coverage

The normal Windows regression suite automatically discovers
tests/signer-preflight-cli.ps1. It builds offline, checks the compiled
assembly import allowlist and exercises pure operator/ancestor/volume/
publisher policies, strict manifest and bounded synthetic ZIP verification,
and actual temporary held read-only input, rename, hardlink and absence
behavior. The test harness creates only its own disposable test files.
Ordinary-token CI/local runs additionally require actual token-stage
rejection. Administrator-hosted CI runs only the pure/read-only temporary
fixtures and invalid-argument CLI check; a valid-argument operator
preflight is intentionally never invoked there.

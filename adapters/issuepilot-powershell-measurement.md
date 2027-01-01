# IssuePilot PowerShell measurement adapter

The repository owns the measurement method in issuepilot-powershell-measurement.ps1.
It implements IssuePilot's existing provider protocol v1. It is advisory only; it
does not modify coding standards, CI, review, sandbox, or publication decisions.
It makes no model or network requests and executes no candidate PowerShell.

## Reproducible method

- Scope: changed repository-relative .ps1 and .psm1 files only. Through a guarded
  request, the adapter reads both immutable Git revisions, using exact blob IDs.
  In working mode the second snapshot reads the current candidate files, without
  changing Git HEAD. Final mode never reads uncommitted source. Unsupported
  languages, parser errors, symlink entries, unsupported class-method syntax,
  unsafe paths, or exceeded bounds produce not-measured and a fixed reason code.
- ps-cyclomatic-complexity (paths): start at 1. Each if/elseif clause, loop, switch
  non-default case, catch clause, ternary, short-circuit logical -and/-or,
  pipeline chain &&/||, and null-coalescing ?? adds a decision. Else/default,
  return, throw and try/finally do not add one. The nearest named function owns
  decisions; nested named functions are measured separately. Top-level code and
  unnamed script blocks outside functions belong to the script-level symbol.
  Only named functions or script-level text that differ against the other
  snapshot are emitted. Duplicate lexical names report null and an explicit
  reason, not an invented metric. Names are normalized to lowercase (PowerShell
  functions are case-insensitive). Long or unsafe IDs are hashed, while the
  bounded relative source location remains available. Advisory threshold: 12.
- ps-static-import-fanout (edges): count unique explicit local import targets
  in each affected script. Supported forms are dot-source or Import-Module
  (positional or -Name), when the path is a literal expandable string using
  only $PSScriptRoot and a relative .ps1/.psm1/.psd1 path. Normalize slash and
  dot segments within the repository. Threshold: 8. ps-static-import-edge
  emits each direct static edge as count 1; added/deleted edge IDs are visible
  in the dispatcher comparison. Target existence or execution is not inferred.
- ps-unclassified-imports (commands): count dot-source and Import-Module
  commands not covered by the explicit static grammar. This includes dynamic
  expressions, external modules, unsupported parameter forms, and other
  unresolved paths; these are **not** silently treated as static edges. No
  threshold. Aliases and indirect calls are not inferred.
- ps-affected-script-components (components): each existing affected script
  file is one component in the repository's present script/module layout.
  Count changed-scope files present at each side; no threshold.
- ps-static-changed-scope-cycles (components): count cyclic strongly connected
  components, including self-loops, in the **induced graph of changed scripts**
  and measured static local import edges. Connections through unaffected
  scripts and unclassified imports are outside the measured graph. Threshold 0.
  This is not a whole-repository dependency analysis.

Metric rows contain id, unit, subject, location, value, optional numeric
threshold (null if not set) and reason. The dispatcher compares like-for-like
stable identities against the approved base. New/deleted functions and edges
retain a missing side and null delta instead of fabricating zero. The thresholds
are this repository's advisory design-review signals, not generic mandatory
limits. Do not split functions merely to improve a number.

## Bounds and result

The adapter accepts at most 100 supplied paths and analyzes no more than 32
PowerShell sources. It reads at most 256 KiB per file and 2 MiB per snapshot,
with bounded Git stdout/stderr and a five-second per-Git-operation limit inside
a 45-second Git-budget (the dispatcher's overall 60-second timeout remains).
At most 64 rows and 32,768 output characters; if limits are exceeded the entire
result is explicitly unknown, rather than a misleading truncated comparison.
UTF-8 source only. Malformed or out-of-scope protocol requests fail with exit 2.
Valid requests emit exactly one JSON object, no diagnostic stream. For example:

    {"version":1,"repository":"xania/issuepilot","operation":"measure",
     "phase":"final","base":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
     "head":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
     "revision":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
     "scope":"changed-code","status":"measured","reason":"",
     "metrics":[{"id":"ps-cyclomatic-complexity","unit":"paths",
        "subject":"worker.ps1#fn/invoke-review","location":"worker.ps1",
        "value":8,"threshold":12,"reason":""}]}

The example uses placeholder commit IDs and illustrative values. It is not
an actual measurement. An unsupported valid request uses status not-measured,
a short reason (e.g. no-powershell-source), and an empty metrics array.

## Owner enrollment (not performed by this change)

The adjacent JSON manifest documents the registration shape. It is a source
manifest, not active dispatcher configuration. Once the candidate is reviewed
and merged, an authorized administrator should obtain the adapter file from
that exact trusted revision and copy it **outside** mutable Git checkouts,
IssuePilot installation/state directories, and candidate-controlled areas.
Verify source identity against the approved Git revision. Compute SHA-256
from the exact installed copy (line-ending conversion may affect the hash);
then register its absolute path and lowercase hash under
measurementAdapters["xania/IssuePilot"] in trusted dispatcher configuration.
Never register candidate paths, automatically discover adapters, or change
the trust boundary. No enrollment, credentials, production configuration, or
live source changes are authorized or performed by this commit.

Use the existing strict guarded no-model MXC path for production verification.
The test suite invokes the actual adapter script on disposable real Git trees
and validates the result through IssuePilot's protocol parser and comparison;
it does not provision or execute production MXC enrollment.

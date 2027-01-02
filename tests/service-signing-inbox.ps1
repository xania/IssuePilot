$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
# Assert the exact SCM account spelling independently of either implementation.
# The source check deliberately constructs the backslash from its character code.
$serviceIdentity='NT SERVICE'+[char]92+'IssuePilotSigner'
$hostSource=[IO.File]::ReadAllText((Join-Path $PSScriptRoot '../signer-host/Program.cs'))
$runnerSource=[IO.File]::ReadAllText((Join-Path $PSScriptRoot '../service-runner.ps1'))
if (!$hostSource.Contains('string.Equals(identity.Name, @"'+$serviceIdentity+'", StringComparison.OrdinalIgnoreCase)') -or
    !$runnerSource.Contains(".Name -ine '$serviceIdentity'")) { throw 'Incorrect virtual service identity literal.' }
'PASS: both fixed identity guards use the exact SCM virtual account spelling.'

. "$PSScriptRoot/../service-inbox-worker.ps1"
$root=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-service-inbox-fixture-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory $root
try{
    foreach($name in 'inbox','processing','proofs','nonces'){$null=New-Item -ItemType Directory (Join-Path $root $name)}
    # Public-only shape fixture, no key generation or signing.
    $publicBlob=[byte[]]([Convert]::FromHexString('0000000B7373682D6564323535313900000020')+[byte[]]::new(32))
    $policy=[pscustomobject]@{identity='fixture-dispatcher';publicKey='ssh-ed25519 '+[Convert]::ToBase64String($publicBlob);proofRoot=Join-Path $root 'proofs'}
    $repositories=@([pscustomobject]@{repository='fixture/project';repositoryId=17;ownerId=42})
    $tree='b'*40;$parent='a'*40;$nonce='c'*32
    $raw=[Text.Encoding]::ASCII.GetBytes("tree $tree`nparent $parent`nauthor Fixture <fixture@example.invalid> 1700000000 +0000`ncommitter Fixture <fixture@example.invalid> 1700000000 +0000`n`nFixture`n")
    $prefix=[Text.Encoding]::ASCII.GetBytes(('commit '+$raw.Length.ToString([Globalization.CultureInfo]::InvariantCulture)+[char]0))
    $head=[Convert]::ToHexString([Security.Cryptography.SHA1]::HashData([byte[]]($prefix+$raw))).ToLowerInvariant()
    $request=[pscustomobject]@{version=1;nonce=$nonce;commitObject=[Convert]::ToBase64String($raw);proof=[pscustomobject]@{version=1;repository='fixture/project';repositoryId=17;ownerId=42;dispatcher=$policy.identity;commit=$head;tree=$tree;parents=@($parent);operation='implementation';signature=''}}
    $json=$request|ConvertTo-Json -Depth 8 -Compress
    $inbox=Join-Path $root 'inbox'
    Set-Content -LiteralPath (Join-Path $inbox "$nonce.request.json") -Value $json
    Set-Content -LiteralPath (Join-Path $inbox "$('d'*32).request.json") -Value $json
    Set-Content -LiteralPath (Join-Path $inbox "$('e'*32).request.json") -Value 'not JSON'
    Set-Content -LiteralPath (Join-Path $inbox 'not-a-nonce.request.json') -Value $json
    $source=Join-Path $root 'plain-fixture'
    Set-Content -LiteralPath $source -Value $json
    $linked=Join-Path $inbox "$('f'*32).request.json"
    $null=New-Item -ItemType HardLink -Path $linked -Target $source
    $counter=[pscustomobject]@{calls=0}
    $signer={param([byte[]]$Payload) $counter.calls++; throw 'Fixture signer interrupted.'}
    $first=Invoke-SigningInboxBatch $root $policy $repositories $signer
    if($first.claimed -ne 3 -or $first.signed -ne 0 -or $first.failed -ne 4 -or $counter.calls -ne 1 -or
       !(Test-Path (Join-Path $root "nonces/17-$head.claim")) -or !(Test-Path $linked) -or !(Test-Path $source)){
        throw 'One-shot claim, nonce mismatch, malformed/link denial or interruption failed.'
    }
    $second=Invoke-SigningInboxBatch $root $policy $repositories $signer
    if($second.claimed -ne 0 -or $counter.calls -ne 1 -or @(Get-ChildItem (Join-Path $root 'proofs') -File).Count){throw 'Claimed or rejected receipt was processed twice.'}
    'PASS: atomic one-shot inbox claim, nonce-name binding, malformed and hardlink denial, interrupted operation held, no reprocessing.'
    'NOTE: public-only fixture; OS service identity, DACL and actual MXC isolation are NOT proven.'
}finally{
    $resolved=(Resolve-Path -LiteralPath $root -ErrorAction Stop).ProviderPath
    $parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar)
    if([IO.Path]::GetDirectoryName($resolved) -cne $parent -or [IO.Path]::GetFileName($resolved) -cnotmatch '^issuepilot-service-inbox-fixture-[a-f0-9]{32}$'){throw 'Unsafe fixture cleanup path.'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
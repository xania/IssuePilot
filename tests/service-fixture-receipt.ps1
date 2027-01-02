$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../service-inbox-worker.ps1"
$root=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-service-receipt-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $root
try{
    foreach($part in 'private','inbox','processing','nonces','proofs'){$null=New-Item -ItemType Directory -Path (Join-Path $root $part)}
    $key=Join-Path $root 'private/disposable-key'
    $keygen=Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::System)) 'OpenSSH/ssh-keygen.exe'
    # This is an isolated protocol fixture, not the SCM bootstrap or installed
    # fixture root. Key material never leaves its disposable temporary path.
    $null=& $keygen '-q' '-t' 'ed25519' '-N' '' '-C' 'issuepilot-disposable-fixture' '-f' $key
    if($LASTEXITCODE){throw 'Disposable fixture key generation failed.'}
    $public=((Get-Content -LiteralPath "$key.pub" -Raw).Trim() -split ' ' | Select-Object -First 2) -join ' '
    $policy=[pscustomobject]@{identity='fixture-dispatcher';publicKey=$public;proofRoot=Join-Path $root 'proofs'}
    $repos=@([pscustomobject]@{repository='fixture/project';repositoryId=17;ownerId=42})
    $tree='b'*40;$parent='a'*40;$nonce='c'*32
    $raw=[Text.Encoding]::ASCII.GetBytes("tree $tree"+"`n"+"parent $parent"+"`n"+'author Fixture <fixture@example.invalid> 1700000000 +0000'+"`n"+'committer Fixture <fixture@example.invalid> 1700000000 +0000'+"`n`n"+'Fixture'+"`n")
    $prefix=[Text.Encoding]::ASCII.GetBytes(('commit '+$raw.Length.ToString([Globalization.CultureInfo]::InvariantCulture)+[char]0))
    $head=[Convert]::ToHexString([Security.Cryptography.SHA1]::HashData([byte[]]($prefix+$raw))).ToLowerInvariant()
    $request=[pscustomobject]@{version=1;nonce=$nonce;commitObject=[Convert]::ToBase64String($raw);proof=[pscustomobject]@{version=1;repository='fixture/project';repositoryId=17;ownerId=42;dispatcher=$policy.identity;commit=$head;tree=$tree;parents=@($parent);operation='implementation';signature=''}}
    $name="$nonce.request.json"
    Write-SigningCreateOnly (Join-Path $root "inbox/$name") ([Text.UTF8Encoding]::new($false).GetBytes(($request|ConvertTo-Json -Depth 8 -Compress)))
    $calls=[pscustomobject]@{count=0}
    $sign={param([byte[]]$Bytes) $calls.count++; Invoke-ServiceSshSignature $Bytes $key}
    $result=Invoke-SigningInboxBatch $root $policy $repos $sign
    if($result.claimed -ne 1 -or $result.signed -ne 1 -or $result.failed -ne 0 -or $calls.count -ne 1 -or
        !(Test-Path -LiteralPath (Join-Path $root "processing/$name")) -or !(Test-DispatcherReceiptSignature (Get-DispatcherCommitReceipt $policy $head 17) $policy)){
        throw 'Actual disposable inbox/receipt verification failed.'
    }
    $again=Invoke-SigningInboxBatch $root $policy $repos $sign
    if($again.claimed -ne 0 -or $calls.count -ne 1){throw 'Processed request repeated.'}
    'PASS: actual one-shot inbox, system OpenSSH stdin signature and verified exact disposable receipt; no replay or service start.'
}finally{
    $resolved=[IO.Path]::GetFullPath($root);$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if(!$resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($resolved) -cnotmatch '^issuepilot-service-receipt-[a-f0-9]{32}$'){throw 'Unsafe fixture cleanup path.'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
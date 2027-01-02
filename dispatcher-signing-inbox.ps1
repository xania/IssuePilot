# Candidate-only core for a service-owned, one-shot signing inbox.
# Do not activate as dispatcher capability until OS boundary is proved.
. "$PSScriptRoot/dispatcher-receipt.ps1"
function Assert-ExactSigningJsonObject($Element,[string[]]$Fields) {
    if($Element.ValueKind -ne [Text.Json.JsonValueKind]::Object){throw 'Signing request object required.'}
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($field in $Element.EnumerateObject()){
        if($field.Name -cnotin $Fields -or !$seen.Add($field.Name)){throw 'Unexpected or duplicate signing field.'}
    }
    if($seen.Count -ne $Fields.Count){throw 'Incomplete signing request.'}
}
function Read-DispatcherSigningRequest([string]$Json,$Policy,$Repositories) {
    Assert-DispatcherProvenancePolicy $Policy
    if(!$Json -or $Json.Length -gt 98304){throw 'Signing request exceeds limit.'}
    $document=[Text.Json.JsonDocument]::Parse($Json)
    try {
        Assert-ExactSigningJsonObject $document.RootElement @('version','nonce','proof','commitObject')
        Assert-ExactSigningJsonObject ($document.RootElement.GetProperty('proof')) @('version','repository','repositoryId','ownerId','dispatcher','commit','tree','parents','operation','signature')
    }finally{$document.Dispose()}
    $request=ConvertFrom-Json -InputObject $Json -ErrorAction Stop
    if(($request.version -isnot [long] -and $request.version -isnot [int]) -or $request.version -ne 1 -or $request.nonce -isnot [string] -or
       $request.nonce -cnotmatch '^[a-f0-9]{32}$' -or $request.commitObject -isnot [string] -or $request.commitObject.Length -gt 87384){throw 'Invalid signing request envelope.'}
    $proof=$request.proof
    $payload=Get-DispatcherCommitReceiptPayload $proof
    if($proof.dispatcher -cne $Policy.identity -or $proof.signature -isnot [string] -or $proof.signature -cne '' -or
       (($proof.operation -ceq 'implementation') -and $proof.parents.Count -ne 1) -or
       (($proof.operation -cne 'implementation') -and $proof.parents.Count -ne 2)){throw 'Invalid guarded commit operation.'}
    $allowed=@($Repositories|Where-Object {$_.repository -ceq $proof.repository -and $_.repositoryId -eq $proof.repositoryId -and $_.ownerId -eq $proof.ownerId})
    if($allowed.Count -ne 1){throw 'Repository or owner is not enrolled.'}
    $bytes=[Convert]::FromBase64String($request.commitObject)
    if(!$bytes.Length -or $bytes.Length -gt 65536 -or [Convert]::ToBase64String($bytes) -cne $request.commitObject){throw 'Invalid exact commit object encoding.'}
    $prefix=[Text.Encoding]::ASCII.GetBytes(('commit '+$bytes.Length.ToString([Globalization.CultureInfo]::InvariantCulture)+[char]0))
    $actual=[Convert]::ToHexString([Security.Cryptography.SHA1]::HashData([byte[]]($prefix+$bytes))).ToLowerInvariant()
    if($actual -cne $proof.commit){throw 'Commit object identity differs.'}
    # Hash full exact Git object bytes first; message never enters signing payload.
    $text=[Text.UTF8Encoding]::new($false,$true).GetString($bytes)
    $split=$text.IndexOf("`n`n",[StringComparison]::Ordinal)
    if($split -lt 0){throw 'Missing commit object header terminator.'}
    $header=@($text.Substring(0,$split).Split([char]10))
    if($header.Count -lt 3 -or $header[0] -cne "tree $($proof.tree)"){throw 'Commit object tree differs.'}
    for($i=0;$i -lt $proof.parents.Count;$i++){
        if($header.Count -le $i+1 -or $header[$i+1] -cne "parent $($proof.parents[$i])"){throw 'Commit object ordered parents differ.'}
    }
    $tail=@($header|Select-Object -Skip (1+$proof.parents.Count))
    if($tail.Count -lt 2 -or $tail.Count -gt 3 -or $tail[0] -cnotmatch '^author .+$' -or $tail[1] -cnotmatch '^committer .+$' -or
        ($tail.Count -eq 3 -and $tail[2] -cnotmatch '^encoding [A-Za-z0-9_.-]+$') -or $text.Substring(0,$split).Contains([char]0)){throw 'Unexpected commit object headers.'}
    [pscustomobject]@{Nonce=$request.nonce;Proof=$proof;Payload=$payload}
}
function Write-SigningCreateOnly([string]$Path,[byte[]]$Bytes) {
    $stream=[IO.File]::Open($Path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try{$stream.Write($Bytes,0,$Bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
}
function Invoke-ValidatedDispatcherSigningRequest([string]$Json,$Policy,$Repositories,[string]$NonceRoot,[scriptblock]$ProtectedSign) {
    # Caller must be protected service and must have claimed request from
    # ACL-protected owner inbox. This function does not establish OS identity.
    $request=Read-DispatcherSigningRequest $Json $Policy $Repositories
    if(!$ProtectedSign){throw 'No protected signing capability.'}
    if(![IO.Path]::IsPathFullyQualified($NonceRoot)){throw 'Nonce root must be absolute.'}
    $dir=Get-Item -LiteralPath $NonceRoot -Force -ErrorAction Stop
    while($dir){if($dir -isnot [IO.DirectoryInfo] -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Nonce directory not plain.'};$dir=$dir.Parent}
    $proof=$request.Proof
    $output=Join-Path $Policy.proofRoot "$($proof.repositoryId)-$($proof.commit).json"
    if(Test-Path -LiteralPath $output){throw 'Receipt already exists.'}
    $noncePath=Join-Path $NonceRoot "$($request.Nonce).used"
    Write-SigningCreateOnly $noncePath ([Text.Encoding]::ASCII.GetBytes($proof.commit))
    # Create-only operation claim precedes signing even for different nonces
    # submitted concurrently. Keep the claim on interruption or failure; a
    # partially observed operation cannot be retried as if it never happened.
    $claimPath=Join-Path $NonceRoot "$($proof.repositoryId)-$($proof.commit).claim"
    Write-SigningCreateOnly $claimPath ([Text.Encoding]::ASCII.GetBytes($request.Nonce))
    $proof.signature=& $ProtectedSign $request.Payload
    if(!(Test-DispatcherReceiptSignature $proof $Policy)){throw 'Protected signer returned invalid signature.'}
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes(($proof|ConvertTo-Json -Depth 6 -Compress))
    $temp=Join-Path $Policy.proofRoot ("receipt-"+[guid]::NewGuid().ToString('N')+'.tmp')
    try{Write-SigningCreateOnly $temp $bytes;[IO.File]::Move($temp,$output,$false)}
    finally{if(Test-Path -LiteralPath $temp){[IO.File]::Delete($temp)}}
    return $proof.commit
}
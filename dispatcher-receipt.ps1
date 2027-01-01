# Detached SSHSIG receipts. All inputs are from trusted dispatcher metadata,
# not agent output; this module contains no private-key or signing operation.
function Assert-DispatcherProvenancePolicy($Policy) {
    if (!$Policy -or $Policy.identity -isnot [string] -or $Policy.identity -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$' -or
        $Policy.publicKey -isnot [string] -or $Policy.publicKey -cnotmatch '^ssh-ed25519 ([A-Za-z0-9+/]{68})$') {
        throw 'An enrolled dispatcher Ed25519 public key is required.'
    }
    $blob=[Convert]::FromBase64String($Matches[1])
    if ($blob.Length -ne 51 -or [Convert]::ToHexString($blob,0,19) -cne '0000000B7373682D6564323535313900000020') {
        throw 'Invalid enrolled dispatcher Ed25519 public key.'
    }
    if ($Policy.proofRoot -isnot [string] -or ![IO.Path]::IsPathFullyQualified($Policy.proofRoot)) {
        throw 'A protected dispatcher proof directory is required.'
    }
    # Refuse links and non-directories at every existing path prefix.
    $directory=Get-Item -Force -LiteralPath $Policy.proofRoot -ErrorAction Stop
    while ($directory) {
        if (($directory -isnot [IO.DirectoryInfo]) -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Dispatcher proof directory is not a plain directory.'
        }
        $directory=$directory.Parent
    }
}
function Get-DispatcherCommitReceiptPayload($Proof) {
    if (!$Proof -or ($Proof.version -isnot [int] -and $Proof.version -isnot [long]) -or $Proof.version -ne 1 -or
        $Proof.repository -isnot [string] -or $Proof.repository -cnotmatch '^[A-Za-z0-9-]{1,39}/[A-Za-z0-9_.-]{1,100}$' -or
        ($Proof.repositoryId -isnot [int] -and $Proof.repositoryId -isnot [long]) -or $Proof.repositoryId -le 0 -or
        ($Proof.ownerId -isnot [int] -and $Proof.ownerId -isnot [long]) -or $Proof.ownerId -le 0 -or
        $Proof.dispatcher -isnot [string] -or $Proof.dispatcher -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$' -or
        $Proof.commit -isnot [string] -or $Proof.commit -cnotmatch '^[a-f0-9]{40}$' -or
        $Proof.tree -isnot [string] -or $Proof.tree -cnotmatch '^[a-f0-9]{40}$' -or
        $Proof.parents -isnot [array] -or $Proof.parents.Count -gt 64 -or
        @($Proof.parents | Where-Object {$_ -isnot [string] -or $_ -cnotmatch '^[a-f0-9]{40}$'}).Count -or
        @($Proof.parents | Select-Object -Unique).Count -ne $Proof.parents.Count -or
        $Proof.operation -isnot [string] -or $Proof.operation -cnotin 'implementation','base-integration','merge-conflict') {
        throw 'Invalid dispatcher commit receipt fields.'
    }
    # ASCII fields are individually constrained; LF and an explicit ordered
    # parent count remove delimiter/encoding ambiguity. SSHSIG signs these bytes
    # under the dedicated namespace as well.
    $numberCulture=[Globalization.CultureInfo]::InvariantCulture
    $lines=@('issuepilot-commit-provenance-v1',"repository=$($Proof.repository)",
        "repository-id=$($Proof.repositoryId.ToString($numberCulture))","owner-id=$($Proof.ownerId.ToString($numberCulture))",
        "dispatcher=$($Proof.dispatcher)","operation=$($Proof.operation)","commit=$($Proof.commit)",
        "tree=$($Proof.tree)","parents=$($Proof.parents.Count.ToString($numberCulture))")
    $lines+=@($Proof.parents | ForEach-Object {"parent=$_"})
    return ,([Text.Encoding]::ASCII.GetBytes(($lines -join [char]10)+[char]10))
}
function Test-DispatcherReceiptSignature($Proof,$Policy) {
    Assert-DispatcherProvenancePolicy $Policy
    $payload=Get-DispatcherCommitReceiptPayload $Proof
    if ($Proof.dispatcher -cne $Policy.identity -or $Proof.signature -isnot [string] -or
        $Proof.signature.Length -gt 16384 -or $Proof.signature -cnotmatch '^[A-Za-z0-9+/]+={0,2}$') {return $false}
    try {
        $signature=[Convert]::FromBase64String($Proof.signature)
        if ([Convert]::ToBase64String($signature) -cne $Proof.signature){return $false}
        $armor=[Text.Encoding]::ASCII.GetString($signature)
        if ($armor -cnotmatch '\A-----BEGIN SSH SIGNATURE-----\r?\n(?:[A-Za-z0-9+/=]+\r?\n)+-----END SSH SIGNATURE-----\r?\n?\z'){return $false}
    }catch{return $false}
    # Use the system OpenSSH binary, not an agent-supplied executable or PATH.
    $executable=if($IsWindows){Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::System)) 'OpenSSH/ssh-keygen.exe'}else{'/usr/bin/ssh-keygen'}
    if (!(Test-Path -LiteralPath $executable -PathType Leaf)){throw 'System OpenSSH signature verifier unavailable.'}
    $root=[IO.Path]::GetFullPath($Policy.proofRoot)
    $dir=Join-Path $root ('verify-'+[guid]::NewGuid().ToString('N'))
    $null=New-Item -ItemType Directory -Path $dir -ErrorAction Stop
    $allowed=Join-Path $dir 'allowed-signers'
    $sig=Join-Path $dir 'signature'
    $process=$null
    try {
        $signers=('{0} namespaces="issuepilot-commit-provenance-v1" {1}' -f $Policy.identity,$Policy.publicKey)+[char]10
        [IO.File]::WriteAllBytes($allowed,[Text.Encoding]::ASCII.GetBytes($signers))
        [IO.File]::WriteAllBytes($sig,$signature)
        $info=[Diagnostics.ProcessStartInfo]::new($executable)
        $info.UseShellExecute=$false
        $info.CreateNoWindow=$true
        $info.WorkingDirectory=$dir
        $info.RedirectStandardInput=$info.RedirectStandardOutput=$info.RedirectStandardError=$true
        foreach($arg in @('-Y','verify','-f',$allowed,'-I',$Policy.identity,'-n','issuepilot-commit-provenance-v1','-s',$sig)){$info.ArgumentList.Add($arg)}
        $process=[Diagnostics.Process]::Start($info)
        $stdout=$process.StandardOutput.ReadToEndAsync()
        $stderr=$process.StandardError.ReadToEndAsync()
        $process.StandardInput.BaseStream.Write($payload,0,$payload.Length)
        $process.StandardInput.Close()
        if(!$process.WaitForExit(10000) -or ![Threading.Tasks.Task]::WaitAll(@($stdout,$stderr),2000)){
            throw 'Dispatcher signature verifier did not complete.'
        }
        return ($process.ExitCode -eq 0)
    } finally {
        if($process){
            try{if(!$process.HasExited){$process.Kill($true);$null=$process.WaitForExit(2000)}}finally{$process.Dispose()}
        }
        # Delete only the two files created above and their empty private
        # verification directory; never traverse a path supplied by a receipt.
        if(Test-Path -LiteralPath $sig){[IO.File]::Delete($sig)}
        if(Test-Path -LiteralPath $allowed){[IO.File]::Delete($allowed)}
        [IO.Directory]::Delete($dir,$false)
    }
}
function Assert-DispatcherCommitReceipt($Proof,$Commit,$Owner,[string]$Repository,$RepositoryId,$Policy) {
    $null=Get-DispatcherCommitReceiptPayload $Proof
    if($Proof.repository -cne $Repository -or $Proof.repositoryId -ne $RepositoryId -or
        $Proof.ownerId -ne $Owner.id -or $Proof.commit -cne $Commit.sha -or
        $Proof.tree -cne $Commit.commit.tree.sha -or $Commit.parents -isnot [array] -or
        $Proof.parents.Count -ne $Commit.parents.Count){
        throw "Dispatcher receipt identity differs for commit $($Commit.sha)."
    }
    for($i=0;$i -lt $Proof.parents.Count;$i++){
        if($Proof.parents[$i] -cne $Commit.parents[$i].sha){throw "Dispatcher receipt parents differ for commit $($Commit.sha)."}
    }
    if(!(Test-DispatcherReceiptSignature $Proof $Policy)){throw "Invalid dispatcher signature for commit $($Commit.sha)."}
}
function Get-DispatcherCommitReceipt($Policy,[string]$Sha,$RepositoryId) {
    Assert-DispatcherProvenancePolicy $Policy
    if($Sha -cnotmatch '^[a-f0-9]{40}$' -or ($RepositoryId -isnot [int] -and $RepositoryId -isnot [long]) -or $RepositoryId -le 0){
        throw 'Invalid receipt lookup identity.'
    }
    $path=Join-Path $Policy.proofRoot ("$RepositoryId-$Sha.json")
    $item=Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if(!$item){return}
    if($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.Length -gt 32768){
        throw "Invalid dispatcher receipt file for commit $Sha."
    }
    return ([IO.File]::ReadAllText($item.FullName,[Text.UTF8Encoding]::new($false,$true))|ConvertFrom-Json -ErrorAction Stop)
}

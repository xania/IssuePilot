# Candidate service-only inbox claim. No agent or arbitrary endpoint.
. "$PSScriptRoot/dispatcher-signing-inbox.ps1"
function Assert-ServicePlainDirectory([string]$Path) {
    if(![IO.Path]::IsPathFullyQualified($Path)){throw 'Absolute service directory required.'}
    $dir=Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    while($dir){
        if($dir -isnot [IO.DirectoryInfo] -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'Service directory is linked or missing.'}
        $dir=$dir.Parent
    }
}
function Assert-ServicePlainRequest([string]$Path) {
    $item=Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if($item -isnot [IO.FileInfo] -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        !$item.PSObject.Properties['LinkType'] -or $item.LinkType -or $item.Length -gt 98304){throw 'Request is linked, non-file or exceeds bound.'}
}
function Read-ClaimedSigningJson([string]$Path) {
    Assert-ServicePlainRequest $Path
    $stream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::None)
    try{
        if($stream.Length -le 0 -or $stream.Length -gt 98304){throw 'Invalid claimed request length.'}
        $bytes=[byte[]]::new([int]$stream.Length)
        $stream.ReadExactly($bytes,0,$bytes.Length)
        if($stream.ReadByte() -ne -1){throw 'Claimed request length changed.'}
        [Text.UTF8Encoding]::new($false,$true).GetString($bytes)
    }finally{$stream.Dispose()}
}
function Invoke-SigningInboxBatch([string]$ServiceRoot,$Policy,$Repositories,[scriptblock]$ProtectedSign) {
    # ACL and service identity must be independently established by the
    # trusted installation; path checks alone do not establish authorization.
    $inbox=Join-Path $ServiceRoot 'inbox'
    $processing=Join-Path $ServiceRoot 'processing'
    $nonces=Join-Path $ServiceRoot 'nonces'
    foreach($path in @($ServiceRoot,$inbox,$processing,$nonces,$Policy.proofRoot)){Assert-ServicePlainDirectory $path}
    if([IO.Path]::GetFullPath($Policy.proofRoot) -cne (Join-Path ([IO.Path]::GetFullPath($ServiceRoot)) 'proofs')){throw 'Unexpected proof root.'}
    $seen=0;$claimed=0;$signed=0;$failed=0
    foreach($file in [IO.Directory]::EnumerateFiles($inbox,'*.request.json',[IO.SearchOption]::TopDirectoryOnly)){
        if(++$seen -gt 64 -or $claimed -ge 16){break}
        $name=[IO.Path]::GetFileName($file)
        if($name -cnotmatch '^(?<nonce>[a-f0-9]{32})[.]request[.]json$'){continue}
        $nonce=$Matches.nonce
        $destination=Join-Path $processing $name
        try{
            Assert-ServicePlainRequest $file
            # Same-volume, create-only move; never reprocess claimed files,
            # even after cancellation, partial failure or service restart.
            [IO.File]::Move($file,$destination,$false)
            $claimed++
            $json=Read-ClaimedSigningJson $destination
            $request=Read-DispatcherSigningRequest $json $Policy $Repositories
            if($request.Nonce -cne $nonce){throw 'Request nonce differs from file name.'}
            $null=Invoke-ValidatedDispatcherSigningRequest $json $Policy $Repositories $nonces $ProtectedSign
            $signed++
        }catch{$failed++}
    }
    [pscustomobject]@{claimed=$claimed;signed=$signed;failed=$failed}
}
function Invoke-ServiceSshSignature([byte[]]$Payload,[string]$FixtureKeyPath) {
    # Caller only from validated operation. Fixed system binary, no inherited
    # agent socket, no arbitrary input path or command arguments.
    if(!$Payload.Length -or $Payload.Length -gt 8192){throw 'Invalid canonical payload size.'}
    $key=Get-Item -LiteralPath $FixtureKeyPath -Force -ErrorAction Stop
    if($key -isnot [IO.FileInfo] -or ($key.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
       !$key.PSObject.Properties['LinkType'] -or $key.LinkType){throw 'Fixture signing key must be plain.'}
    $executable=Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::System)) 'OpenSSH/ssh-keygen.exe'
    if(!(Test-Path -LiteralPath $executable -PathType Leaf)){throw 'System signer unavailable.'}
    $info=[Diagnostics.ProcessStartInfo]::new($executable)
    $info.WorkingDirectory=$key.Directory.FullName
    $info.UseShellExecute=$false;$info.CreateNoWindow=$true
    $info.RedirectStandardInput=$info.RedirectStandardOutput=$info.RedirectStandardError=$true
    foreach($arg in @('-Y','sign','-f',$key.FullName,'-n','issuepilot-commit-provenance-v1')){$info.ArgumentList.Add($arg)}
    $null=$info.Environment.Remove('SSH_AUTH_SOCK');$null=$info.Environment.Remove('SSH_AGENT_PID')
    $process=$null
    try{
        $process=[Diagnostics.Process]::Start($info)
        # Simultaneous fixed-buffer drain; apply limits during capture.
        $output=[Text.StringBuilder]::new()
        $diagnosticChars=0
        $outBuffer=[char[]]::new(1024);$errBuffer=[char[]]::new(1024)
        $outTask=$process.StandardOutput.ReadAsync($outBuffer,0,$outBuffer.Length)
        $errTask=$process.StandardError.ReadAsync($errBuffer,0,$errBuffer.Length)
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $inputTask=$process.StandardInput.BaseStream.WriteAsync($Payload,0,$Payload.Length)
        if(!$inputTask.Wait(2000)){throw 'Protected signer input timed out.'}
        $process.StandardInput.Close()
        while($outTask -or $errTask -or !$process.HasExited){
            if($clock.ElapsedMilliseconds -ge 10000){throw 'Protected signer timed out.'}
            if($outTask -and $outTask.IsCompleted){
                $count=$outTask.GetAwaiter().GetResult()
                if(!$count){$outTask=$null}else{
                    if($output.Length+$count -gt 16384){throw 'Protected signer output limit exceeded.'}
                    $null=$output.Append($outBuffer,0,$count)
                    $outTask=$process.StandardOutput.ReadAsync($outBuffer,0,$outBuffer.Length)
                }
            }
            if($errTask -and $errTask.IsCompleted){
                $count=$errTask.GetAwaiter().GetResult()
                if(!$count){$errTask=$null}else{
                    $diagnosticChars+=$count
                    if($diagnosticChars -gt 4096){throw 'Protected signer diagnostic limit exceeded.'}
                    $errTask=$process.StandardError.ReadAsync($errBuffer,0,$errBuffer.Length)
                }
            }
            $tasks=@(if($outTask){$outTask};if($errTask){$errTask})
            if($tasks.Count){$null=[Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]$tasks,50)}
            elseif(!$process.HasExited){$null=$process.WaitForExit(50)}
        }
        if($process.ExitCode -ne 0){throw 'Protected signer failed.'}
        [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($output.ToString()))
    }finally{
        if($process){try{if(!$process.HasExited){$process.Kill($true);$null=$process.WaitForExit(2000)}}finally{$process.Dispose()}}
    }
}
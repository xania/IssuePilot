$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../dispatcher-signing-inbox.ps1"
function Assert-Rejected([scriptblock]$Action,[string]$What){
    $failed=$false
    try{$null=& $Action}catch{$failed=$true}
    if(!$failed){throw "Accepted unexpected $What"}
}
$root=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-signing-fixture-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $root
try{
    $keygen=if($IsWindows){Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::System)) 'OpenSSH/ssh-keygen.exe'}else{'/usr/bin/ssh-keygen'}
    $key=Join-Path $root 'disposable-key'
    $null=& $keygen '-q' '-t' 'ed25519' '-N' '' '-f' $key
    if($LASTEXITCODE){throw 'Disposable key creation failed.'}
    $proofRoot=(New-Item -ItemType Directory (Join-Path $root 'proofs')).FullName
    $nonceRoot=(New-Item -ItemType Directory (Join-Path $root 'nonces')).FullName
    $policy=[pscustomobject]@{identity='fixture-dispatcher';publicKey=((Get-Content "$key.pub" -Raw).Trim() -split ' ' | Select-Object -First 2) -join ' ';proofRoot=$proofRoot}
    $repositories=@([pscustomobject]@{repository='owner/project';repositoryId=17;ownerId=42})
    function New-FixtureRequest([string]$Nonce,[string]$Message='Fixture'){
        $tree='b'*40;$parent='a'*40
        $raw=[Text.Encoding]::UTF8.GetBytes("tree $tree`nparent $parent`nauthor Fixture <fixture@example.invalid> 1700000000 +0000`ncommitter Fixture <fixture@example.invalid> 1700000000 +0000`n`n$Message`n")
        $file=Join-Path $root 'fixture-commit-object'
        [IO.File]::WriteAllBytes($file,$raw)
        $actual=& git hash-object -t commit $file
        if($LASTEXITCODE){throw 'Fixture Git hash failed.'}
        [pscustomobject]@{version=1;nonce=$Nonce;commitObject=[Convert]::ToBase64String($raw);proof=[pscustomobject]@{version=1;repository='owner/project';repositoryId=17;ownerId=42;dispatcher=$policy.identity;commit=$actual;tree=$tree;parents=@($parent);operation='implementation';signature=''}}
    }
    $counter=[pscustomobject]@{Calls=0}
    $signer={
        param([byte[]]$Bytes)
        $counter.Calls++
        $path=Join-Path $root ("payload-"+[guid]::NewGuid().ToString('N'))
        [IO.File]::WriteAllBytes($path,$Bytes)
        $null=& $keygen '-Y' 'sign' '-f' $key '-n' 'issuepilot-commit-provenance-v1' $path 2>$null
        if($LASTEXITCODE){throw 'Fixture signing failed.'}
        [Convert]::ToBase64String([IO.File]::ReadAllBytes("$path.sig"))
    }
    $request=New-FixtureRequest ('c'*32)
    $json=$request|ConvertTo-Json -Depth 8 -Compress
    foreach($field in @('commit','tree','parents','repository','repositoryId','ownerId','operation','dispatcher','signature')){
        $bad=$json|ConvertFrom-Json
        $bad.proof.$field=switch($field){'commit'{'e'*40};'tree'{'e'*40};'parents'{,@('e'*40)};'repository'{'owner/unapproved'};'repositoryId'{18};'ownerId'{43};'operation'{'merge-conflict'};'dispatcher'{'foreign'};'signature'{'AAAA'}}
        Assert-Rejected {Invoke-ValidatedDispatcherSigningRequest ($bad|ConvertTo-Json -Depth 8 -Compress) $policy $repositories $nonceRoot $signer} "modified $field"
    }
    Assert-Rejected {Invoke-ValidatedDispatcherSigningRequest ($json.Replace('"version":1','"version":1,"version":1')) $policy $repositories $nonceRoot $signer} 'duplicate JSON field'
    if($counter.Calls){throw 'Invalid requests reached signing.'}
    $head=Invoke-ValidatedDispatcherSigningRequest $json $policy $repositories $nonceRoot $signer
    if($head -cne $request.proof.commit -or $counter.Calls -ne 1 -or !(Test-DispatcherReceiptSignature (Get-DispatcherCommitReceipt $policy $head 17) $policy)){throw 'Valid exact commit receipt failed.'}
    Assert-Rejected {Invoke-ValidatedDispatcherSigningRequest $json $policy $repositories $nonceRoot $signer} 'same receipt replay'
    $request.nonce='d'*32
    Assert-Rejected {Invoke-ValidatedDispatcherSigningRequest ($request|ConvertTo-Json -Depth 8 -Compress) $policy $repositories $nonceRoot $signer} 'same commit new nonce'
    $other=New-FixtureRequest ('c'*32) 'Other message'
    Assert-Rejected {Invoke-ValidatedDispatcherSigningRequest ($other|ConvertTo-Json -Depth 8 -Compress) $policy $repositories $nonceRoot $signer} 'reused nonce across objects'
    if($counter.Calls -ne 1){throw 'Replay reached signer.'}
    # A failed signer consumes the commit claim, not only its nonce.
    $interrupted=New-FixtureRequest ('1'*32) 'Failed signing'
    $failureCounter=[pscustomobject]@{Calls=0}
    $failingSigner={param([byte[]]$Bytes) $failureCounter.Calls++; throw 'Fixture interrupted signer.'}
    Assert-Rejected {Invoke-ValidatedDispatcherSigningRequest ($interrupted|ConvertTo-Json -Depth 8 -Compress) $policy $repositories $nonceRoot $failingSigner} 'interrupted signer'
    $interrupted.nonce='2'*32
    Assert-Rejected {Invoke-ValidatedDispatcherSigningRequest ($interrupted|ConvertTo-Json -Depth 8 -Compress) $policy $repositories $nonceRoot $failingSigner} 'interrupted operation retried with new nonce'
    if($failureCounter.Calls -ne 1 -or (Test-Path (Join-Path $proofRoot "17-$($interrupted.proof.commit).json"))){throw 'Interrupted operation was retried or published.'}

    # Concurrent, independent processes, same commit and different nonces.
    # Both are released together; the winning callback deliberately waits for
    # loser completion or a second callback marker before publishing a receipt.
    $race=New-FixtureRequest ('3'*32) 'Concurrent signing'
    $raceJsonA=$race|ConvertTo-Json -Depth 8 -Compress
    $race.nonce='4'*32
    $raceJsonB=$race|ConvertTo-Json -Depth 8 -Compress
    $module=Join-Path (Split-Path -Parent $PSScriptRoot) 'dispatcher-signing-inbox.ps1'
    $policyJson=$policy|ConvertTo-Json -Compress
    $jobScript={
        param($Module,$RequestJson,$PolicyJson,$NonceRoot,$FixtureRoot,$Keygen,$Key,$Id)
        $ErrorActionPreference='Stop'
        . $Module
        $policy=$PolicyJson|ConvertFrom-Json
        $repositories=@([pscustomobject]@{repository='owner/project';repositoryId=17;ownerId=42})
        $callback={
            param([byte[]]$Bytes)
            [IO.File]::WriteAllText((Join-Path $FixtureRoot "callback-$Id"),'entered')
            $deadline=[datetime]::UtcNow.AddSeconds(10)
            $peer=if($Id -eq 'a'){'b'}else{'a'}
            while(!(Test-Path (Join-Path $FixtureRoot "done-$peer")) -and !(Test-Path (Join-Path $FixtureRoot "callback-$peer"))){
                if([datetime]::UtcNow -gt $deadline){throw 'Race peer did not reach the operation claim.'}
                Start-Sleep -Milliseconds 20
            }
            $path=Join-Path $FixtureRoot "race-payload-$Id"
            [IO.File]::WriteAllBytes($path,$Bytes)
            $null=& $Keygen '-Y' 'sign' '-f' $Key '-n' 'issuepilot-commit-provenance-v1' $path 2>$null
            if($LASTEXITCODE){throw 'Race fixture signing failed.'}
            [Convert]::ToBase64String([IO.File]::ReadAllBytes("$path.sig"))
        }
        [IO.File]::WriteAllText((Join-Path $FixtureRoot "ready-$Id"),'ready')
        $deadline=[datetime]::UtcNow.AddSeconds(20)
        while(!(Test-Path (Join-Path $FixtureRoot 'start-race'))){
            if([datetime]::UtcNow -gt $deadline){throw 'Race start barrier timed out.'}
            Start-Sleep -Milliseconds 20
        }
        try{
            $null=Invoke-ValidatedDispatcherSigningRequest $RequestJson $policy $repositories $NonceRoot $callback
            'signed'
        }catch{
            if(Test-Path (Join-Path $FixtureRoot "callback-$Id")){throw}
            'rejected-before-callback'
        }finally{[IO.File]::WriteAllText((Join-Path $FixtureRoot "done-$Id"),'done')}
    }
    $jobs=@()
    try{
        $jobs+=Start-Job -ScriptBlock $jobScript -ArgumentList @($module,$raceJsonA,$policyJson,$nonceRoot,$root,$keygen,$key,'a')
        $jobs+=Start-Job -ScriptBlock $jobScript -ArgumentList @($module,$raceJsonB,$policyJson,$nonceRoot,$root,$keygen,$key,'b')
        $deadline=[datetime]::UtcNow.AddSeconds(15)
        while(!(Test-Path (Join-Path $root 'ready-a')) -or !(Test-Path (Join-Path $root 'ready-b'))){
            if([datetime]::UtcNow -gt $deadline){throw 'Race workers failed to reach start barrier.'}
            Start-Sleep -Milliseconds 20
        }
        [IO.File]::WriteAllText((Join-Path $root 'start-race'),'go')
        $null=Wait-Job -Job $jobs -Timeout 25
        if(@($jobs|Where-Object State -ne 'Completed').Count){throw 'Race workers did not complete successfully.'}
        $outcomes=@($jobs|Receive-Job -ErrorAction Stop)
        $callbackCount=@(Get-ChildItem -LiteralPath $root -File -Filter 'callback-*').Count
        if($callbackCount -ne 1 -or @($outcomes|Where-Object {$_ -ceq 'signed'}).Count -ne 1 -or
            @($outcomes|Where-Object {$_ -ceq 'rejected-before-callback'}).Count -ne 1 -or
            !(Test-Path (Join-Path $nonceRoot "$('3'*32).used")) -or !(Test-Path (Join-Path $nonceRoot "$('4'*32).used")) -or
            !(Test-Path (Join-Path $nonceRoot "17-$($race.proof.commit).claim")) -or
            !(Test-DispatcherReceiptSignature (Get-DispatcherCommitReceipt $policy $race.proof.commit 17) $policy)){
            throw 'Concurrent same-commit requests did not produce exactly one signing callback and one verified receipt.'
        }
    }finally{
        foreach($job in $jobs){if($job.State -eq 'Running'){Stop-Job -Job $job};Remove-Job -Job $job -ErrorAction SilentlyContinue}
    }
    'PASS: real disposable SSHSIG, exact Git hash, malformed/tampered fields, owner/repo restriction, replay, interrupted claim, concurrent same-commit single callback and create-only proof.'
    'NOTE: protocol core only. OS identity/inbox ACL/read-sign denial NOT established.'
}finally{
    $resolved=(Resolve-Path -LiteralPath $root -ErrorAction Stop).ProviderPath
    $parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar)
    if([IO.Path]::GetDirectoryName($resolved) -cne $parent -or [IO.Path]::GetFileName($resolved) -cnotmatch '^issuepilot-signing-fixture-[a-f0-9]{32}$'){throw 'Unsafe fixture cleanup path.'}
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
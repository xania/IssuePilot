$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../capacity-lease.ps1')
$worker=Join-Path $PSScriptRoot '../common.ps1'
$t=$null;$e=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($worker,[ref]$t,[ref]$e)
if($e.Count){throw ($e|Out-String)}
foreach($name in 'Test-ImplementationKind','Test-CloudTriageKind','Test-JobCapacity','Test-IssueClaimed','Enter-Lock','Move-StateFileWithRetry','Get-WorkflowPool','Get-AvailableWorkflowSlot','Get-GlobalWorkflowCapacity'){
    $def=$ast.Find({param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $name},$true)
    if(!$def){throw "Missing function $name"}
    . ([scriptblock]::Create($def.Extent.Text))
}
if (!(Test-JobCapacity 'triage' @('implement','triage','cloud-review') 'Ollama' 5 3)) {throw 'Third cloud triage slot unavailable'}
if (Test-JobCapacity 'cloud-review' @('implement','triage','cloud-review','triage') 'Ollama' 5 3) {throw 'Exceeded dispatcher cloud subset'}
if (Test-JobCapacity 'repair' @('implement','triage') 'Ollama' 5 3) {throw 'Concurrent local implementation allowed'}
if (!(Test-JobCapacity 'repair' @('triage','cloud-review','triage') 'Ollama' 5 3)) {throw 'Cloud work blocked local repair'}
if (!(Test-JobCapacity 'implement' @('repair') 'Codex' 5 3)) {throw 'Cloud implementation concurrency unavailable'}
$five=@('implement','recover','repair','triage','review')
foreach($kind in 'implement','recover','repair','repair-recover','merge-conflict','review','cloud-review','triage'){
    if(Test-JobCapacity $kind $five 'Codex' 5 3){throw "Sixth $kind allowed"}
}
if(!(Test-JobCapacity 'ci-gate' $five 'Codex' 5 3) -or !(Test-JobCapacity 'implement' @('ci-gate') 'Codex' 1 3) -or (Test-JobCapacity 'ci-gate' @('ci-gate') 'Codex' 1 3)){throw 'Status-only gate consumes a model slot or duplicates itself'}
$locks=(New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-capacity-'+[guid]::NewGuid().ToString('N')))).FullName
$one=$null;$two=$null;$cleanupSafe=$true
try {
    if ((Test-IssueClaimed 'fixture!project!1' $locks) -or (Test-Path "$locks/fixture!project!1.lock")) { throw 'Claim check modified a missing lock' }
    $issueClaim=Enter-Lock 'fixture!project!1'
    try {
        $duplicate=Enter-Lock 'fixture!project!1'
        if($duplicate){$duplicate.Dispose();throw 'Duplicate issue claim was not denied'}
        if(!(Test-IssueClaimed 'fixture!project!1' $locks)){throw 'Active issue claim was not observed'}
    } finally { $issueClaim.Dispose() }
    if (Test-IssueClaimed 'fixture!project!1' $locks) { throw 'Stale lock file counted as an active claim' }
    $local=Enter-Lock 'ollama-agent'
    try{
        if(!$local){throw 'Local model execution lock unavailable'}
        $duplicate=Enter-Lock 'ollama-agent'
        if($duplicate){$duplicate.Dispose();throw 'Local model execution lock lost exclusivity'}
    }finally{if($local){$local.Dispose()}}
    $defs=@('Enter-Lock','Get-WorkflowPool','Get-AvailableWorkflowSlot'|ForEach-Object {
        $name=$_;$ast.Find({param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $name},$true).Extent.Text
    })
    $jobs=@()
    $workerKinds=@('implement','repair','merge-conflict','review','triage')
    $fixtureFailure=$null
    try {
        foreach($kind in $workerKinds){
            $ready=Join-Path $locks "$kind.ready"
            $jobs+=Start-Job -ArgumentList ($defs -join [Environment]::NewLine),$locks,$kind,$ready,(Join-Path $PSScriptRoot '../capacity-lease.ps1') -ScriptBlock {
                param($def,$locks,$kind,$ready,$leaseHelper)
                . $leaseHelper
                . ([scriptblock]::Create($def))
                $self=[Diagnostics.Process]::GetCurrentProcess()
                try{$owner=Get-ModelProcessIdentity $self}finally{$self.Dispose()}
                $ownerPath=Join-Path $locks "$kind.owner.json"
                [IO.File]::WriteAllText("$ownerPath.tmp",($owner|ConvertTo-Json -Compress))
                [IO.File]::Move("$ownerPath.tmp",$ownerPath)
                $slot=Get-AvailableWorkflowSlot $kind 5
                if(!$slot){throw "Could not claim $kind"}
                try{
                    [IO.File]::WriteAllText("$ready.tmp",$slot.Name)
                    [IO.File]::Move("$ready.tmp",$ready)
                    $deadline=[datetime]::UtcNow.AddSeconds(60)
                    while([datetime]::UtcNow -lt $deadline){
                        if(Test-Path -LiteralPath (Join-Path $locks "$kind.crash")){[Environment]::Exit(0)}
                        if(Test-Path -LiteralPath (Join-Path $locks "$kind.release")){
                            # Deliberately delayed file-handle release proves cleanup waits.
                            Start-Sleep -Milliseconds 250;break
                        }
                        Start-Sleep -Milliseconds 100
                    }
                }finally{$slot.Dispose();[IO.File]::WriteAllText((Join-Path $locks "$kind.released"),'released')}
            }
        }
        $deadline=[datetime]::UtcNow.AddSeconds(30)
        while(@(Get-ChildItem -LiteralPath $locks -Filter '*.ready').Count -ne 5){
            if([datetime]::UtcNow -gt $deadline){$jobs|Receive-Job;throw 'Five worker slots not acquired'}
            Start-Sleep -Milliseconds 100
        }
        $paths=@(Get-ChildItem -LiteralPath $locks -Filter '*.ready'|Get-Content)
        if(@($paths|Sort-Object -Unique).Count -ne 5 -or (Get-GlobalWorkflowCapacity 'agent' 5 $locks) -ne 0){throw 'Shared slots not unique'}
        foreach($kind in 'implement','recover','repair','repair-recover','merge-conflict','review','cloud-review','triage'){
            $unexpected=Get-AvailableWorkflowSlot $kind 5
            if($unexpected){$unexpected.Dispose();throw "Sixth $kind acquired capacity"}
        }
        $unexpected=Get-AvailableWorkflowSlot 'ci-gate' 5
        if($unexpected){$unexpected.Dispose();throw 'Model-free gate reserved slot'}
        [IO.File]::WriteAllText((Join-Path $locks 'implement.crash'),'exit without finally')
        # Start-Job's remoting state can lag abrupt process exit. Observe
        # the operating-system handle directly, not the job transport.
        $deadline=[datetime]::UtcNow.AddSeconds(20)
        while(!$one -and [datetime]::UtcNow -lt $deadline){
            $one=Get-AvailableWorkflowSlot 'cloud-review' 5
            if(!$one){Start-Sleep -Milliseconds 100}
        }
        if(!$one){throw 'Abruptly exited worker did not release slot'}
        if($one.Name -cne (Get-Content -LiteralPath (Join-Path $locks 'implement.ready') -Raw)){throw 'Reclaimed a different worker slot instead of the abrupt exit'}
    }catch{$fixtureFailure=$_;throw}finally{
        if($one){$one.Dispose();$one=$null}
        try{
            # Give only our fixture children a graceful exit and wait for their
            # finally blocks. A remoting Job state alone is not OS exit proof.
            foreach($kind in $workerKinds){[IO.File]::WriteAllText((Join-Path $locks "$kind.release"),'release')}
            if($jobs.Count){
                $jobs|Wait-Job -Timeout 15|Out-Null
                $unfinished=@($jobs|Where-Object State -notin 'Completed','Failed','Stopped')
                if($unfinished.Count){$unfinished|Stop-Job}
                $jobs|Remove-Job -Force
            }
            $owners=@(Get-ChildItem -LiteralPath $locks -Filter '*.owner.json' -File|ForEach-Object {Get-Content -LiteralPath $_.FullName -Raw|ConvertFrom-Json})
            $deadline=[datetime]::UtcNow.AddSeconds(15)
            do{
                $remaining=@($owners|Where-Object {!(Test-ModelProcessGone $_)})
                if($remaining.Count){Start-Sleep -Milliseconds 100}
            }while($remaining.Count -and [datetime]::UtcNow -lt $deadline)
            if($remaining.Count){throw 'Exact fixture child process did not exit; retained its lock directory.'}
            if(!$fixtureFailure){
                if($owners.Count -ne 5){throw 'Missing fixture process identity'}
                foreach($kind in $workerKinds|Where-Object {$_ -ne 'implement'}){
                    if(!(Test-Path -LiteralPath (Join-Path $locks "$kind.released"))){throw "Fixture $kind did not release its slot normally"}
                }
            }
            # After our exact children exit, reacquire every existing pool lock
            # to prove there is no lingering parent/child handle. No retry or
            # blanket cleanup suppression: unexpected ownership is a failure.
            foreach($file in Get-ChildItem -LiteralPath $locks -Filter 'ai-agent-*.lock' -File){
                $probe=[IO.File]::Open($file.FullName,'Open','ReadWrite','None')
                $probe.Dispose()
            }
            if(!$fixtureFailure){'PASS: own fixture workers released, exact process identities gone, every pool lock re-acquired before cleanup'}
        }catch{
            $cleanupSafe=$false
            if($fixtureFailure){Write-Warning "Fixture cleanup also failed; preserving original assertion and fixture directory. $_"}
            else{throw}
        }
    }
    if($IsWindows){
        # Real wrapper + native PowerShell shim + its grandchild. No model
        # or network; kill only the exact fixture wrapper we started.
        $shim=Join-Path $locks 'shim.ps1'
        $ready=Join-Path $locks 'native.ready'
        $grand=Join-Path $locks 'grand.ps1'
        'Start-Sleep -Seconds 90'|Set-Content -LiteralPath $grand
        @"
param(`$Ready,`$Grand)
`$proc=Start-Process -FilePath (Get-Process -Id `$PID).Path -ArgumentList ('-NoProfile -File "'+`$Grand+'"') -WindowStyle Hidden -PassThru
@{pid=`$proc.Id;started=`$proc.StartTime.ToUniversalTime().Ticks}|ConvertTo-Json|Set-Content -LiteralPath `$Ready
`$proc.WaitForExit()
"@|Set-Content -LiteralPath $shim
        $wrapper=Join-Path $PSScriptRoot '../agent.ps1'
        $slot=Get-AvailableWorkflowSlot 'implement' 1
        if(!$slot){throw 'Fixture capacity unavailable'}
        $modelLease=New-ModelLease $slot 'fixture!project!55' 'Ollama'
        $request=Join-Path $locks 'native-request.json'
        @{executable=$shim;arguments=@($ready,$grand);prompt='fixture';modelLease=$modelLease}|ConvertTo-Json -Depth 5|Set-Content -LiteralPath $request
        $hostExe=(Get-Process -Id $PID).Path
        $child=Start-Process -FilePath $hostExe -ArgumentList ('-NoProfile -File "'+$wrapper+'" "'+$request+'"') -WindowStyle Hidden -PassThru
        try{
            $deadline=[datetime]::UtcNow.AddSeconds(20)
            while(!(Test-Path -LiteralPath $ready)){
                if($child.HasExited -or [datetime]::UtcNow -gt $deadline){throw 'Contained wrapper did not launch the fixture shim'}
                Start-Sleep -Milliseconds 100
            }
            $grandIdentity=Get-Content -LiteralPath $ready -Raw|ConvertFrom-Json
            $slot.Dispose();$slot=$null
            $unexpected=Get-AvailableWorkflowSlot 'review' 1
            if($unexpected){$unexpected.Dispose();throw 'Orphan model released shared capacity'}
            if(!(Test-ModelLeaseBlocked $locks 'fixture!project!55') -or !(Test-ModelLeaseBlocked $locks '' -Local)){throw 'Orphan model released issue or local capacity'}
            $child.Kill() # intentionally not Kill(tree): test the kernel job itself
            $child.WaitForExit()
            $deadline=[datetime]::UtcNow.AddSeconds(15);$reclaimed=$null
            while(!$reclaimed -and [datetime]::UtcNow -lt $deadline){
                $reclaimed=Get-AvailableWorkflowSlot 'review' 1
                if(!$reclaimed){Start-Sleep -Milliseconds 100}
            }
            if(!$reclaimed -or !(Test-ModelProcessGone $grandIdentity) -or (Test-ModelLeaseBlocked $locks 'fixture!project!55') -or (Test-ModelLeaseBlocked $locks '' -Local)){throw 'Kernel containment did not safely reclaim after native tree exited'}
            $reclaimed.Dispose();$reclaimed=$null
            # Abandoned reservation before spawning: revoke and fence old nonce.
            $slot=Get-AvailableWorkflowSlot 'implement' 1
            $abandoned=New-ModelLease $slot 'fixture!project!55' 'Ollama'
            $slot.Dispose();$slot=$null
            if(Test-ModelLeaseBlocked $locks 'fixture!project!55'){throw 'Abandoned pre-launch reservation not recovered'}
            $slot=Get-AvailableWorkflowSlot 'review' 1
            $fresh=New-ModelLease $slot 'fixture!project!56' 'Codex'
            if($fresh.nonce -ceq $abandoned.nonce){throw 'Abandoned launch nonce reused'}
            if((Read-ModelLease $fresh.path).nonce -cne $fresh.nonce){throw 'New reservation not fenced'}
            $late=Join-Path $locks 'late-request.json'
            $lateMarker=Join-Path $locks 'late.ready'
            @{executable=$shim;arguments=@($lateMarker,$grand);prompt='fixture';modelLease=$abandoned}|ConvertTo-Json -Depth 5|Set-Content -LiteralPath $late
            $lateProcess=Start-Process -FilePath $hostExe -ArgumentList ('-NoProfile -File "'+$wrapper+'" "'+$late+'"') -WindowStyle Hidden -PassThru
            try{
                if(!$lateProcess.WaitForExit(20000)){throw 'Revoked wrapper did not exit'}
                if($lateProcess.ExitCode -eq 0 -or (Test-Path -LiteralPath $lateMarker)){throw 'Old reservation launched native process after revocation'}
            }finally{if(!$lateProcess.HasExited){$lateProcess.Kill();$lateProcess.WaitForExit()};$lateProcess.Dispose()}
            # Ordinary successful native invocation publishes terminal receipt.
            $normalShim=Join-Path $locks 'normal.ps1';'exit 0'|Set-Content -LiteralPath $normalShim
            $normal=Join-Path $locks 'normal-request.json'
            @{executable=$normalShim;arguments=@();prompt='fixture';modelLease=$fresh}|ConvertTo-Json -Depth 5|Set-Content -LiteralPath $normal
            $normalProc=Start-Process -FilePath $hostExe -ArgumentList ('-NoProfile -File "'+$wrapper+'" "'+$normal+'"') -WindowStyle Hidden -PassThru
            try{
                if(!$normalProc.WaitForExit(20000) -or $normalProc.ExitCode -ne 0){throw 'Contained normal invocation failed'}
                if((Read-ModelLease $fresh.path).state -cne 'terminal' -or (Test-ModelLeaseActive $fresh.path)){throw 'Normal terminal receipt did not free capacity'}
            }finally{if(!$normalProc.HasExited){$normalProc.Kill();$normalProc.WaitForExit()};$normalProc.Dispose()}
        }finally{
            if($slot){$slot.Dispose()};if(Get-Variable -Name reclaimed -ValueOnly -ErrorAction SilentlyContinue){$reclaimed.Dispose()}
            if(!$child.HasExited){$child.Kill();$child.WaitForExit()}
            $child.Dispose()
        }
        'PASS: worker orphan retains shared/issue/local capacity, wrapper crash kills native descendant, abandoned launch revocable'
        $destination=Join-Path $locks 'atomic-state'
        $source=Join-Path $locks 'atomic-temp'
        $ready=Join-Path $locks 'reader-ready'
        $release=Join-Path $locks 'reader-release'
        [IO.File]::WriteAllText($destination,'old complete state')
        [IO.File]::WriteAllText($source,'new complete state')
        $reader=Start-Job -ArgumentList $destination,$ready,$release -ScriptBlock {
            param($Path,$Ready,$Release)
            $stream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
            try {
                [IO.File]::WriteAllText($Ready,'ready')
                $deadline=[datetime]::UtcNow.AddSeconds(15)
                while(!(Test-Path -LiteralPath $Release)){if([datetime]::UtcNow -gt $deadline){throw 'Reader fixture timed out'};Start-Sleep -Milliseconds 25}
                Start-Sleep -Milliseconds 350
            } finally {$stream.Dispose()}
        }
        try {
            $deadline=[datetime]::UtcNow.AddSeconds(10)
            while(!(Test-Path -LiteralPath $ready)){if([datetime]::UtcNow -gt $deadline){throw 'Reader failed to lock file'};Start-Sleep -Milliseconds 25}
            $denied=$false
            try {[IO.File]::Move($source,$destination,$true)}catch{$denied=$true}
            if(!$denied -or [IO.File]::ReadAllText($destination) -cne 'old complete state'){throw 'Fixture did not reproduce an atomic replacement denial'}
            [IO.File]::WriteAllText($release,'release')
            Move-StateFileWithRetry $source $destination
            if([IO.File]::ReadAllText($destination) -cne 'new complete state' -or (Test-Path -LiteralPath $source)){throw 'Atomic retry lost or truncated state'}
            $reader|Wait-Job -Timeout 5|Out-Null
            if($reader.State -ne 'Completed'){throw 'Reader fixture failed'}
            Receive-Job $reader -ErrorAction Stop
        } finally {$reader|Remove-Job -Force}
        # A persistent denial must fail closed, without deleting the old state
        # or reporting success. No ACL changes, no non-atomic fallback.
        [IO.File]::WriteAllText($source,'third state')
        $held=[IO.File]::Open($destination,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        try {
            $failed=$false
            try {Move-StateFileWithRetry $source $destination}catch{$failed=$true}
            if(!$failed -or [IO.File]::ReadAllText($destination) -cne 'new complete state' -or [IO.File]::ReadAllText($source) -cne 'third state'){throw 'Persistent denial did not preserve both complete files'}
        } finally {$held.Dispose()}
        Move-StateFileWithRetry $source $destination
        if([IO.File]::ReadAllText($destination) -cne 'third state'){throw 'State retry after release failed'}
        'PASS: actual Windows file sharing denial retries atomically; persistent denial preserves both states'
    }
    'PASS: five distinct shared AI slots across workers; sixth denied in every phase; abrupt exit releases slot'
} finally {
    if($one){$one.Dispose()};if($two){$two.Dispose()}
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    $resolved=[IO.Path]::GetFullPath($locks)
    if($cleanupSafe -and $resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and ([IO.Path]::GetFileName($resolved) -match '^issuepilot-capacity-[a-f0-9]{32}$')){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

$ErrorActionPreference='Stop'
$worker=Join-Path $PSScriptRoot '../common.ps1'
$t=$null;$e=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($worker,[ref]$t,[ref]$e)
if($e.Count){throw ($e|Out-String)}
foreach($name in 'Test-ImplementationKind','Test-CloudTriageKind','Test-JobCapacity','Test-IssueClaimed','Enter-Lock','Move-StateFileWithRetry'){
    $def=$ast.Find({param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $name},$true)
    if(!$def){throw "Missing function $name"}
    . ([scriptblock]::Create($def.Extent.Text))
}
if (!(Test-JobCapacity 'triage' @('implement','triage','cloud-review') 'Ollama' 1 3)) {throw 'Cloud triage cannot use third slot'}
if (Test-JobCapacity 'cloud-review' @('implement','triage','cloud-review','triage') 'Ollama' 1 3) {throw 'Exceeded cloud pool'}
if (Test-JobCapacity 'repair' @('implement','triage') 'Ollama' 1 3) {throw 'Concurrent local implementation allowed'}
if (!(Test-JobCapacity 'repair' @('triage','cloud-review','triage') 'Ollama' 1 3)) {throw 'Cloud work blocked local repair'}
if (Test-JobCapacity 'implement' @('repair') 'Codex' 5 3) {throw 'Provider override allowed a second implementation'}
if (!(Test-JobCapacity 'review' @('implement') 'Codex' 5 3)) {throw 'Independent cloud review blocked'}
if(!(Test-JobCapacity 'ci-gate' @('implement') 'Codex' 1 3) -or !(Test-JobCapacity 'implement' @('ci-gate') 'Codex' 1 3) -or (Test-JobCapacity 'ci-gate' @('ci-gate') 'Codex' 1 3)){throw 'Status-only gate consumes a model slot or duplicates itself'}
$locks=(New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-capacity-'+[guid]::NewGuid().ToString('N')))).FullName
$one=$null;$two=$null
try {
    if ((Test-IssueClaimed 'fixture!project!1' $locks) -or (Test-Path "$locks/fixture!project!1.lock")) { throw 'Claim check modified a missing lock' }
    $issueClaim=Enter-Lock 'fixture!project!1'
    try {
        if (!(Test-IssueClaimed 'fixture!project!1' $locks)) { throw 'Queue missed an existing issue claim' }
    } finally { $issueClaim.Dispose() }
    if (Test-IssueClaimed 'fixture!project!1' $locks) { throw 'Stale lock file counted as an active claim' }
    $one=Enter-Lock 'implementation-agent'
    $two=Enter-Lock 'implementation-agent'
    if (!$one -or $two) {throw 'Cross-worker implementation lock not exclusive'}
    $three=Enter-Lock 'triage-agent-1'
    if(!$three){throw 'Separate triage lock unavailable'}
    $three.Dispose()
    $one.Dispose();$one=$null
    $two=Enter-Lock 'implementation-agent'
    if(!$two){throw 'Implementation slot not released'}

    if($IsWindows){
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
    'PASS: one global implementation slot; separate three-way cloud pool'
} finally {
    if($one){$one.Dispose()};if($two){$two.Dispose()}
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    $resolved=[IO.Path]::GetFullPath($locks)
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and ([IO.Path]::GetFileName($resolved) -match '^issuepilot-capacity-[a-f0-9]{32}$')){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

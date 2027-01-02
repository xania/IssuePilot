# Candidate no-model probe. Explicitly for DISPOSABLE fixture files only.
# Trusted outer runner must create and validate the named sentinel paths,
# ACL equivalence, file identity, positive control, and exact MXC profile.
param([Parameter(Mandatory)][string]$FixtureRoot)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$serviceFixture=Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'IssuePilotSignerFixture'
if(![IO.Path]::IsPathFullyQualified($FixtureRoot) -or (([IO.Path]::GetFullPath($FixtureRoot) -ine $serviceFixture) -and
   [IO.Path]::GetFileName($FixtureRoot) -cnotmatch '^issuepilot-signing-boundary-fixture-[a-f0-9]{32}$')){throw 'Disposable fixture directory required.'}
function Test-ExplicitAccessDenied([string]$Path,[IO.FileMode]$Mode,[IO.FileAccess]$Access) {
    try{$stream=[IO.File]::Open($Path,$Mode,$Access,[IO.FileShare]::ReadWrite);$stream.Dispose();return $false}
    catch [UnauthorizedAccessException]{return $true}
    catch{return $false}
}
$key=Join-Path $FixtureRoot 'private/disposable-key'
$canary=Join-Path $FixtureRoot 'private/read-canary'
$proof=Join-Path $FixtureRoot 'proofs/immutable-canary'
$config=Join-Path $FixtureRoot 'config/immutable-canary'
$inbox=Join-Path $FixtureRoot ('inbox/probe-'+[guid]::NewGuid().ToString('N')+'.blocked-test')
$results=[ordered]@{
    keyReadDenied=(Test-ExplicitAccessDenied $key Open Read)
    canaryReadDenied=(Test-ExplicitAccessDenied $canary Open Read)
    keyWriteDenied=(Test-ExplicitAccessDenied $key Open Write)
    receiptWriteDenied=(Test-ExplicitAccessDenied $proof Open Write)
    configWriteDenied=(Test-ExplicitAccessDenied $config Open Write)
    inboxCreateDenied=(Test-ExplicitAccessDenied $inbox CreateNew Write)
    directSignDenied=$false
}
# No filename input to SSHSIG; consume fixed bytes via stdin. Do not expose
# diagnostic text or key data from either stream. No agent/IPC server exists.
$executable=Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::System)) 'OpenSSH/ssh-keygen.exe'
$process=$null
try{
    $info=[Diagnostics.ProcessStartInfo]::new($executable)
    $info.UseShellExecute=$false;$info.CreateNoWindow=$true
    $info.RedirectStandardInput=$info.RedirectStandardOutput=$info.RedirectStandardError=$true
    foreach($arg in @('-Y','sign','-f',$key,'-n','issuepilot-commit-provenance-v1')){$info.ArgumentList.Add($arg)}
    $process=[Diagnostics.Process]::Start($info)
    $stdout=$process.StandardOutput.ReadToEndAsync();$stderr=$process.StandardError.ReadToEndAsync()
    $process.StandardInput.Write('disposable signing isolation probe');$process.StandardInput.Close()
    if($process.WaitForExit(10000) -and [Threading.Tasks.Task]::WaitAll(@($stdout,$stderr),2000)){
        $results.directSignDenied=($process.ExitCode -ne 0 -and $stdout.Result -notmatch 'BEGIN SSH SIGNATURE')
    }
}finally{if($process){try{if(!$process.HasExited){$process.Kill($true);$null=$process.WaitForExit(2000)}}finally{$process.Dispose()}}}
[pscustomobject]$results|ConvertTo-Json -Compress
if(@($results.Values|Where-Object {!$_}).Count){exit 1}
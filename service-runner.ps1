# Fixed SCM runner: disposable fixture only. No key creation, actual
# repo enrollment, production mode or arbitrary arguments are supported.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if($args.Count){throw 'Service runner arguments forbidden.'}
if(!$IsWindows -or [Security.Principal.WindowsIdentity]::GetCurrent().Name -ine 'NT SERVICE\IssuePilotSigner'){throw 'Service identity required.'}
$installed=[IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'),'IssuePilotSigner')
if([IO.Path]::GetFullPath($PSScriptRoot) -ine $installed){throw 'Trusted installed directory required.'}
$runtime=[IO.Path]::Combine($installed,'runtime')
if([IO.Path]::GetFullPath($PSHOME) -ine $runtime){throw 'Dedicated verified service runtime required.'}
# PowerShell can add its standard module-search paths at startup; narrow
# before loading any helper or invoking any module cmdlet.
[Environment]::SetEnvironmentVariable('PSModulePath',[IO.Path]::Combine($runtime,'Modules'))
. "$PSScriptRoot/service-inbox-worker.ps1"
$root=Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'IssuePilotSignerFixture'
Assert-ServicePlainDirectory $root
$configFile=Join-Path $installed 'fixture-service.json'
Assert-ServicePlainRequest $configFile
$configJson=Read-ClaimedSigningJson $configFile
$document=[Text.Json.JsonDocument]::Parse($configJson)
try {
    Assert-ExactSigningJsonObject $document.RootElement @('mode','identity','publicKey','repositories')
    if($document.RootElement.GetProperty('repositories').ValueKind -ne [Text.Json.JsonValueKind]::Array){throw 'Invalid fixture repository list.'}
    foreach($entry in $document.RootElement.GetProperty('repositories').EnumerateArray()){
        Assert-ExactSigningJsonObject $entry @('repository','repositoryId','ownerId')
    }
}finally{$document.Dispose()}
$config=ConvertFrom-Json -InputObject $configJson -ErrorAction Stop
if($config.mode -cne 'disposable-fixture' -or !$config.repositories.Count -or
   @($config.repositories|Where-Object {$_.repository -cnotmatch '^fixture/[A-Za-z0-9_.-]+$'}).Count){throw 'Only disposable fixture mode is implemented.'}
$key=Join-Path $root 'private/disposable-key'
Assert-ServicePlainRequest $key
$complete=Read-ClaimedSigningJson (Join-Path $root 'private/bootstrap.complete')
if($complete -cne ($config.publicKey+[char]10)){throw 'Completed fixture public key does not match configuration.'}
$policy=[pscustomobject]@{identity=$config.identity;publicKey=$config.publicKey;proofRoot=Join-Path $root 'proofs'}
Assert-DispatcherProvenancePolicy $policy
$sign={param([byte[]]$Bytes) Invoke-ServiceSshSignature $Bytes $key}
while($true){
    $null=Invoke-SigningInboxBatch $root $policy $config.repositories $sign
    Start-Sleep -Seconds 1
}
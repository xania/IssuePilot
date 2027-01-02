# Read-only source and temporary input fixtures only. No admin preflight.
$ErrorActionPreference='Stop'
$identity=[Security.Principal.WindowsIdentity]::GetCurrent()
$admin=[Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$root=Split-Path -Parent $PSScriptRoot
$dotnet=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'dotnet/dotnet.exe'
$empty=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-preflight-empty-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $empty
$project=Join-Path $root 'signer-preflight-tests/ReadOnlyTests.csproj'
& $dotnet build $project --source $empty --nologo
if($LASTEXITCODE){throw 'Offline preflight fixtures build failed.'}
$testDll=Join-Path $root 'signer-preflight-tests/bin/Debug/net10.0-windows/NativeBoundaryTests.dll'
& $dotnet $testDll
if($LASTEXITCODE){throw 'Read-only preflight fixture failed.'}
$dll=Join-Path $root 'signer-preflight/bin/Debug/net10.0-windows/IssuePilotSignerPreflight.dll'
$bad=@(& $dotnet $dll --bad)
if($LASTEXITCODE -ne 2 -or $bad.Count -ne 1 -or ($bad[0]|ConvertFrom-Json).stage -cne 'arguments'){throw 'Argument rejection JSON mismatch.'}
if(!$admin){
 $privateMarker='DO-NOT-ECHO-FIXTURE-PATH'
 $output=@(& $dotnet $dll --operator-sid $identity.User.Value --package-directory $privateMarker --manifest-sha256 ('0'*64) --archive-directory $privateMarker --archive-leaf 'invalid.zip' --extracted-runtime-directory $privateMarker)
 if($LASTEXITCODE -ne 2 -or $output.Count -ne 1 -or $output[0].Contains($privateMarker)){throw 'Nonadmin rejection output mismatch.'}
 $json=$output[0]|ConvertFrom-Json
 if($json.ok -ne $false -or $json.stage -cne 'operator-token' -or @($json.PSObject.Properties).Count -ne 2){throw 'Expected token-stage rejection.'}
}else{Write-Host 'Administrator CI: valid-argument CLI invocation intentionally skipped; no operator preflight.'}
'Read-only CLI import allowlist and JSON rejection passed.'

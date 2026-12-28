#requires -Version 7.0
param([string] $Request)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $OutputEncoding
$inputData = Get-Content -LiteralPath $Request -Raw | ConvertFrom-Json
$arguments = $inputData.arguments
$inputData.prompt | & $inputData.executable @arguments
exit $LASTEXITCODE

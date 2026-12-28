#requires -Version 7.0
[CmdletBinding()]
param([string] $Path = (Join-Path $PSScriptRoot 'coding-standards.json'))
. "$PSScriptRoot/review-policy.ps1"
$rules = Read-CodingStandards $Path
Write-Host "Validated $($rules.Count) coding standards."

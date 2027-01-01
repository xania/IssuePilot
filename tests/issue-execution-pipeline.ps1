# Run the same real dispatcher fixture with local execution-state enabled.
& "$PSScriptRoot/parallel-review.ps1" -ExecutionLedger
if($LASTEXITCODE){exit $LASTEXITCODE}

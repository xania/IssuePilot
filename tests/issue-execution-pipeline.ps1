# Run the same real dispatcher fixture with local execution-state enabled.
& "$PSScriptRoot/parallel-review.ps1" -ExecutionLedger
if($LASTEXITCODE){exit $LASTEXITCODE}
# Actual worker admission regressions (separate disposable fixture each).
foreach($failure in 'late-pr','missing-checkpoint','vanished-pr','native-goal','native-base','native-blocker'){
    & "$PSScriptRoot/parallel-review.ps1" -ExecutionLedger -ScopeFailure $failure
    if($LASTEXITCODE){exit $LASTEXITCODE}
}
& "$PSScriptRoot/parallel-review.ps1" -ExecutionLedger -Routed
if($LASTEXITCODE){exit $LASTEXITCODE}

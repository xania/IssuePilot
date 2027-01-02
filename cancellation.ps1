function Test-Cancellation {
    if (Test-Path -LiteralPath $cancel) { throw 'Cancellation requested.' }
}
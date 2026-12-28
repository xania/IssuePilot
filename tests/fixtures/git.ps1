if ($args -contains 'get-url') { 'https://github.com/fixture/project.git'; exit 0 }
if ($args[0] -eq 'clone') { $args[1] = "$env:FIXTURE/remote" }
if ($args -contains 'worktree' -and $args -contains 'remove') {
    $path = $args[-1]
    if ($path -match '[/\\]issue-(21|22)$' -or $path -match '[/\\]fixture!project!(21)-[a-f0-9]+[/\\]review-tree$') {
        $id = $Matches[1]
        if ($args -contains '--force' -or $args -contains '-f') { throw 'Unsafe forced removal' }
        $path | Add-Content "$env:FIXTURE/cleanup-attempts$id"
        if (!(Test-Path "$env:FIXTURE/allow-cleanup$id")) {
            [Console]::Error.WriteLine('fatal: working trees containing submodules cannot be moved or removed')
            exit 128
        }
    }
}
if ($args -contains 'update-ref' -and $args -contains '-d' -and $args -contains 'refs/heads/readypilot/issue-23') {
    [Console]::Error.WriteLine('fatal: fixture published branch cleanup failed')
    exit 128
}
& $env:REAL_GIT @args
exit $LASTEXITCODE

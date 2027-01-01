if ($args -contains 'get-url') { 'https://github.com/fixture/project.git'; exit 0 }
if ('clone' -in $args -and @($args | Where-Object {$_ -like 'https://github.com/fixture/*'}).Count) {
    for ($i=0;$i -lt $args.Count;$i++) {if($args[$i] -like 'https://github.com/fixture/*'){$args[$i]="$env:FIXTURE/remote"}}
    $args=@('-c','protocol.file.allow=always')+$args
}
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

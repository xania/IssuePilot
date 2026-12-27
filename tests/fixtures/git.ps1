if ($args -contains 'get-url') { 'https://github.com/fixture/project.git'; exit 0 }
if ($args[0] -eq 'clone') { $args[1] = "$env:FIXTURE/remote" }
& $env:REAL_GIT @args
exit $LASTEXITCODE

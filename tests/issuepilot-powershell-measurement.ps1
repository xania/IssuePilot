$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../repository-providers.ps1"
$provider=(Get-Item -LiteralPath "$PSScriptRoot/../adapters/issuepilot-powershell-measurement.ps1").FullName
function Invoke-FixtureGit([string[]]$Arguments){
    $result=@(& git --no-replace-objects -c core.hooksPath=/dev/null -c core.fsmonitor=false -c commit.gpgsign=false @Arguments)
    if($LASTEXITCODE){throw 'Fixture git command failed'}
    return ($result -join [Environment]::NewLine)
}
function Get-FixtureExplicitGit {
    # Git for Windows' cmd/git.exe can be an installer hardlink. Use the
    # plain absolute installation launcher for this fixture, not a candidate path.
    $found=(Get-Command git -CommandType Application|Select-Object -First 1).Source
    if($IsWindows -and (Get-Item -LiteralPath $found).LinkType){
        $plain=Join-Path (Split-Path -Parent (Split-Path -Parent $found)) 'bin/git.exe'
        if(Test-Path -LiteralPath $plain -PathType Leaf){return $plain}
    }
    $found
}
function Invoke-Provider($Request,[string]$Tree,[switch]$RawJson,[switch]$Explicit,[string]$GitPath=(Get-FixtureExplicitGit),[switch]$WrongCwd){
    $json=if($RawJson){[string]$Request}else{ConvertTo-Json -InputObject $Request -Compress -Depth 6}
    $psi=[Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    $psi.WorkingDirectory=if($Explicit -and !$WrongCwd){Split-Path -Parent $provider}else{$Tree};$psi.UseShellExecute=$false;$psi.CreateNoWindow=$true
    $psi.RedirectStandardOutput=$psi.RedirectStandardError=$true
    $psi.StandardOutputEncoding=[Text.UTF8Encoding]::new($false,$true)
    foreach($arg in '-NoProfile','-NonInteractive','-File',$provider,'-RequestJson',$json){$psi.ArgumentList.Add($arg)}
    if($Explicit){
        foreach($arg in '-RepositoryPath',$Tree,'-GitExecutable',$GitPath){$psi.ArgumentList.Add($arg)}
        $psi.Environment['GIT_DIR']=Join-Path $Tree 'not-the-git-directory'
        $psi.Environment['GIT_WORK_TREE']=Join-Path $Tree 'not-the-worktree'
        $psi.Environment['GIT_NO_LAZY_FETCH']='0'
        $psi.Environment['GIT_ALLOW_PROTOCOL']='file:ext'
        $psi.Environment['PATH']=$Tree+[IO.Path]::PathSeparator+$psi.Environment['PATH']
        $psi.Environment['PSModulePath']=$Tree+[IO.Path]::PathSeparator+$psi.Environment['PSModulePath']
    }
    $process=[Diagnostics.Process]::Start($psi)
    try{
        $stdout=$process.StandardOutput.ReadToEndAsync();$stderr=$process.StandardError.ReadToEndAsync()
        if(!$process.WaitForExit(60000)){throw 'Fixture provider timed out'}
        return [pscustomobject]@{ExitCode=$process.ExitCode;Output=$stdout.GetAwaiter().GetResult().Trim();Diagnostic=$stderr.GetAwaiter().GetResult()}
    }finally{if(!$process.HasExited){$process.Kill($true);$null=$process.WaitForExit(5000)};$process.Dispose()}
}
function Assert-Metric($Rows,[string]$Id,[string]$Subject,$Before,$After,$Delta,[string]$State,[bool]$Warning){
    $row=@($Rows | Where-Object {$_.id -ceq $Id -and $_.subject -ceq $Subject})
    if($row.Count -ne 1){throw "Expected one metric: $Id $Subject (found $($row.Count))"}
    $m=$row[0]
    if($m.baseValue -ne $Before -or $m.headValue -ne $After -or $m.delta -ne $Delta -or $m.state -cne $State -or $m.warning -ne $Warning){
        throw "Incorrect metric: $($m|ConvertTo-Json -Compress)"
    }
}
$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
$root=(New-Item -ItemType Directory -Path (Join-Path $temp ('issuepilot-real-provider-'+[guid]::NewGuid().ToString('N')))).FullName
try{
    $null=Invoke-FixtureGit @('init','-q','-b','main',$root)
    $null=Invoke-FixtureGit @('-C',$root,'config','user.name','Fixture')
    $null=Invoke-FixtureGit @('-C',$root,'config','user.email','fixture@example.invalid')
    @('. "$PSScriptRoot/b.ps1"','function Existing { if($x -and $y){"case"} }','function Removed { while($true){break} }','function Unchanged { "stable" }')|Set-Content -LiteralPath "$root/a.ps1" -Encoding utf8
    '"no imports"'|Set-Content -LiteralPath "$root/b.ps1" -Encoding utf8
    'before'|Set-Content -LiteralPath "$root/readme.md"
    $null=Invoke-FixtureGit @('-C',$root,'add','.')
    $null=Invoke-FixtureGit @('-C',$root,'commit','-qm','base')
    $base=Invoke-FixtureGit @('-C',$root,'rev-parse','HEAD')
    @('. "$PSScriptRoot/b.ps1"','Import-Module -Name "$PSScriptRoot/c.psm1"','function Existing { if($x -and $y){"case"} foreach($v in $z){"loop"} switch($z){"a" {"case"}} }','function New { $x ? "yes" : "no" }','function Unchanged { "stable" }')|Set-Content -LiteralPath "$root/a.ps1" -Encoding utf8
    @('. "$PSScriptRoot/a.ps1"','. $dynamicDependency')|Set-Content -LiteralPath "$root/b.ps1" -Encoding utf8
    '"new module"'|Set-Content -LiteralPath "$root/c.psm1" -Encoding utf8
    'after'|Set-Content -LiteralPath "$root/readme.md"
    $null=Invoke-FixtureGit @('-C',$root,'add','.')
    $null=Invoke-FixtureGit @('-C',$root,'commit','-qm','head')
    $head=Invoke-FixtureGit @('-C',$root,'rev-parse','HEAD')
    $paths=@('a.ps1','b.ps1','c.psm1','readme.md')
    $before=New-RepositoryProviderRequest 'xania/IssuePilot' $base $head $base $paths 'measure' 'final'
    $after=New-RepositoryProviderRequest 'xania/IssuePilot' $base $head $head $paths 'measure' 'final'
    $old=ConvertFrom-RepositoryProviderResult (Invoke-Provider $before $root) $before
    $new=ConvertFrom-RepositoryProviderResult (Invoke-Provider $after $root) $after
    if($old.status -cne 'measured' -or $new.status -cne 'measured'){throw "Unexpected unknown: base=$($old.reason), head=$($new.reason)"}
    $candidateModule=Join-Path $root 'Microsoft.PowerShell.Management'
    $null=New-Item -ItemType Directory -Path $candidateModule
    [IO.File]::WriteAllText((Join-Path $candidateModule 'Microsoft.PowerShell.Management.psm1'),'throw "Candidate module imported"')
    $explicitOld=ConvertFrom-RepositoryProviderResult (Invoke-Provider $before $root -Explicit) $before
    $explicitNew=ConvertFrom-RepositoryProviderResult (Invoke-Provider $after $root -Explicit) $after
    if((ConvertTo-Json -InputObject $explicitOld -Compress -Depth 8) -cne (ConvertTo-Json -InputObject $old -Compress -Depth 8) -or
        (ConvertTo-Json -InputObject $explicitNew -Compress -Depth 8) -cne (ConvertTo-Json -InputObject $new -Compress -Depth 8)){
        throw "Explicit source protocol changed the deterministic result: $($explicitOld.reason), $($explicitNew.reason)"
    }
    $candidateTool=Join-Path $root 'git.exe'
    [IO.File]::WriteAllText($candidateTool,'not a trusted executable')
    try{
        $untrusted=ConvertFrom-RepositoryProviderResult (Invoke-Provider $after $root -Explicit -GitPath $candidateTool) $after
        if($untrusted.status -cne 'not-measured' -or $untrusted.reason -cne 'explicit-source-boundary-mismatch'){throw 'Candidate Git executable was not rejected'}
        $relative=ConvertFrom-RepositoryProviderResult (Invoke-Provider $after $root -Explicit -GitPath 'git') $after
        if($relative.status -cne 'not-measured' -or $relative.reason -cne 'unqualified-explicit-source-path'){throw 'Relative Git executable was not rejected'}
        $wrongCwd=ConvertFrom-RepositoryProviderResult (Invoke-Provider $after $root -Explicit -WrongCwd) $after
        if($wrongCwd.status -cne 'not-measured' -or $wrongCwd.reason -cne 'explicit-source-boundary-mismatch'){throw 'Candidate CWD was not rejected'}
    }finally{Remove-Item -LiteralPath $candidateTool -Force}
    Remove-Item -LiteralPath (Join-Path $candidateModule 'Microsoft.PowerShell.Management.psm1') -Force
    Remove-Item -LiteralPath $candidateModule -Force
    $delta=@(Compare-RepositoryMeasurements $old $new)
    Assert-Metric $delta 'ps-cyclomatic-complexity' 'a.ps1#fn/existing' 3 5 2 'compared' $false
    Assert-Metric $delta 'ps-cyclomatic-complexity' 'a.ps1#fn/removed' 2 $null $null 'deleted' $false
    Assert-Metric $delta 'ps-cyclomatic-complexity' 'a.ps1#fn/new' $null 2 $null 'new' $false
    if(@($delta|Where-Object subject -ceq 'a.ps1#fn/unchanged').Count){throw 'Unchanged function must not enter changed-code metrics'}
    Assert-Metric $delta 'ps-static-import-fanout' 'a.ps1' 1 2 1 'compared' $false
    Assert-Metric $delta 'ps-static-import-edge' 'a.ps1#c.psm1' $null 1 $null 'new' $false
    Assert-Metric $delta 'ps-static-import-edge' 'b.ps1#a.ps1' $null 1 $null 'new' $false
    Assert-Metric $delta 'ps-unclassified-imports' 'b.ps1' 0 1 1 'compared' $false
    Assert-Metric $delta 'ps-static-changed-scope-cycles' 'changed-scope' 0 1 1 'compared' $true
    Assert-Metric $delta 'ps-affected-script-components' 'changed-scope' 2 3 1 'compared' $false
    $again=Invoke-Provider $after $root
    $first=Invoke-Provider $after $root
    if($first.Output -cne $again.Output -or $first.Diagnostic -or $again.Diagnostic){throw 'Same commit measurement not deterministic'}
    $workingBefore=New-RepositoryProviderRequest 'xania/IssuePilot' $base $head $base $paths 'measure' 'working'
    $workingAfter=New-RepositoryProviderRequest 'xania/IssuePilot' $base $head 'working' $paths 'measure' 'working'
    $text=Get-Content -LiteralPath "$root/a.ps1" -Raw
    $text.Replace('foreach($v in $z){"loop"}','foreach($v in $z){while($true){break}}')|Set-Content -LiteralPath "$root/a.ps1" -Encoding utf8
    $workingDelta=@(Compare-RepositoryMeasurements (ConvertFrom-RepositoryProviderResult (Invoke-Provider $workingBefore $root) $workingBefore) (ConvertFrom-RepositoryProviderResult (Invoke-Provider $workingAfter $root) $workingAfter))
    Assert-Metric $workingDelta 'ps-cyclomatic-complexity' 'a.ps1#fn/existing' 3 6 3 'compared' $false
    $explicitWorking=@(Compare-RepositoryMeasurements (ConvertFrom-RepositoryProviderResult (Invoke-Provider $workingBefore $root -Explicit) $workingBefore) (ConvertFrom-RepositoryProviderResult (Invoke-Provider $workingAfter $root -Explicit) $workingAfter))
    if((ConvertTo-Json -InputObject $explicitWorking -Depth 8 -Compress) -cne (ConvertTo-Json -InputObject $workingDelta -Depth 8 -Compress)){throw 'Explicit source working metrics changed'}
    if((Invoke-Provider $after $root).Output -cne $first.Output){throw 'Final provider consumed working candidate'}
    if((Invoke-FixtureGit @('-C',$root,'rev-parse','HEAD')) -cne $head){throw 'Provider modified fixture head'}
    $none=New-RepositoryProviderRequest 'xania/IssuePilot' $base $head $head @('readme.md') 'measure' 'final'
    $unknown=ConvertFrom-RepositoryProviderResult (Invoke-Provider $none $root) $none
    if($unknown.status -cne 'not-measured' -or $unknown.reason -cne 'no-powershell-source' -or $unknown.metrics.Count){throw 'No eligible source must be unknown'}
    $duplicateSource=@('function Duplicate {"one"}','function Duplicate {"two"}')
    $duplicateSource|Set-Content -LiteralPath "$root/a.ps1"
    $duplicate=ConvertFrom-RepositoryProviderResult (Invoke-Provider $workingAfter $root) $workingAfter
    $duplicateMetric=@($duplicate.metrics|Where-Object subject -ceq 'a.ps1#fn/duplicate')
    if($duplicate.status -cne 'measured' -or $duplicateMetric.Count -ne 1 -or $null -ne $duplicateMetric[0].value -or $duplicateMetric[0].reason -cne 'duplicate-lexical-symbol'){throw 'Ambiguous duplicate lexical names must be unknown'}
    @(1..70|ForEach-Object {"function F$_ { 1 }"})|Set-Content -LiteralPath "$root/a.ps1"
    $tooManyRows=ConvertFrom-RepositoryProviderResult (Invoke-Provider $workingAfter $root) $workingAfter
    if($tooManyRows.status -cne 'not-measured' -or $tooManyRows.reason -cne 'metric-count-bound' -or $tooManyRows.metrics.Count){throw 'Metric count limit ignored'}
    'class Unmeasured { [int] Calculate() { return 1 } }'|Set-Content -LiteralPath "$root/a.ps1"
    $unmeasuredClass=ConvertFrom-RepositoryProviderResult (Invoke-Provider $workingAfter $root) $workingAfter
    if($unmeasuredClass.status -cne 'not-measured' -or $unmeasuredClass.reason -cne 'unsupported-class-methods'){throw 'Class methods must not be attributed to the script top-level'}
    'function Broken {'|Set-Content -LiteralPath "$root/a.ps1"
    $broken=ConvertFrom-RepositoryProviderResult (Invoke-Provider $workingAfter $root) $workingAfter
    if($broken.status -cne 'not-measured' -or $broken.reason -cne 'powershell-parse-error' -or $broken.metrics.Count){throw 'Parse error must be unknown'}
    $tooMany=New-RepositoryProviderRequest 'xania/IssuePilot' $base $head $head @(1..33|ForEach-Object {"file$_.ps1"}) 'measure' 'final'
    $bounded=ConvertFrom-RepositoryProviderResult (Invoke-Provider $tooMany $root) $tooMany
    if($bounded.status -cne 'not-measured' -or $bounded.reason -cne 'scope-file-bound'){throw 'Scope limit ignored'}
    $invalid=[ordered]@{};foreach($k in $after.Keys){$invalid[$k]=$after[$k]};$invalid.paths=@('../escape.ps1')
    if((Invoke-Provider $invalid $root).ExitCode -eq 0){throw 'Traversal request accepted'}
    # Raw schema rejects arrays for every identity, even one-element arrays that compare equal in PowerShell.
    foreach($key in 'version','repository','operation','phase','base','head','revision','scope'){
        $invalid=[ordered]@{};foreach($k in $after.Keys){$invalid[$k]=$after[$k]};$invalid[$key]=@($after[$key])
        $rejected=Invoke-Provider $invalid $root
        if($rejected.ExitCode -ne 2 -or $rejected.Output){throw "Array-valued $key accepted"}
    }
    $validRaw=ConvertTo-Json -InputObject $after -Compress -Depth 6
    foreach($prefix in '{"version":999,','{"repository":"xania/issuepilot",','{"reposit\u006fry":"xania/issuepilot",'){
        $rejected=Invoke-Provider ($prefix+$validRaw.Substring(1)) $root -RawJson
        if($rejected.ExitCode -ne 2 -or $rejected.Output){throw 'Duplicate raw JSON key accepted'}
    }
    # Actual reads, not only file metadata: exact file bound succeeds; one extra byte is unknown.
    $big=New-RepositoryProviderRequest 'xania/IssuePilot' $base $head 'working' @('large.ps1') 'measure' 'working'
    # Spaces are valid PowerShell and keep AST parsing inexpensive.
    [IO.File]::WriteAllText("$root/large.ps1",(' '*262144),[Text.UTF8Encoding]::new($false))
    $atLimit=ConvertFrom-RepositoryProviderResult (Invoke-Provider $big $root) $big
    if($atLimit.status -cne 'measured'){throw "Exact source bound rejected: $($atLimit.reason)"}
    [IO.File]::AppendAllText("$root/large.ps1",' ')
    $tooBig=ConvertFrom-RepositoryProviderResult (Invoke-Provider $big $root) $big
    if($tooBig.status -cne 'not-measured' -or $tooBig.reason -cne 'source-size-bound' -or $tooBig.metrics.Count){throw 'Working source byte limit ignored'}
    $manyPaths=@(1..9|ForEach-Object {"large$_.ps1"})
    foreach($p in $manyPaths){[IO.File]::WriteAllText((Join-Path $root $p),(' '*262144),[Text.UTF8Encoding]::new($false))}
    $allBig=New-RepositoryProviderRequest 'xania/IssuePilot' $base $head 'working' $manyPaths 'measure' 'working'
    $snapshotBound=ConvertFrom-RepositoryProviderResult (Invoke-Provider $allBig $root) $allBig
    if($snapshotBound.status -cne 'not-measured' -or $snapshotBound.reason -cne 'source-size-bound' -or $snapshotBound.metrics.Count){throw 'Remaining working snapshot byte budget ignored'}
    # Actual incomplete promisor repository. The same blob exists in the
    # disposable local origin; without the no-fetch policy Git could lazily
    # obtain it, or invoke the candidate-configured ext remote helper.
    $promisor=Join-Path $root 'promisor-fixture'
    $null=New-Item -ItemType Directory -Path $promisor
    Copy-Item -LiteralPath (Join-Path $root '.git') -Destination (Join-Path $promisor '.git') -Recurse
    $missingBlob=Invoke-FixtureGit @('-C',$promisor,'rev-parse',($head+':a.ps1'))
    if($missingBlob -cnotmatch '\A[a-f0-9]{40}\z'){throw 'Fixture blob identity invalid'}
    $object=Join-Path $promisor ('.git/objects/'+$missingBlob.Substring(0,2)+'/'+$missingBlob.Substring(2))
    $object=[IO.Path]::GetFullPath($object)
    if(!$object.StartsWith(([IO.Path]::GetFullPath($promisor).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar),[StringComparison]::OrdinalIgnoreCase) -or !(Test-Path -LiteralPath $object -PathType Leaf)){throw 'Missing loose fixture blob'}
    Remove-Item -LiteralPath $object -Force
    foreach($setting in @(@('core.repositoryformatversion','1'),@('extensions.partialClone','origin'),@('remote.origin.promisor','true'),@('remote.origin.url',$root),@('protocol.file.allow','always'),@('protocol.ext.allow','always'))){
        $null=Invoke-FixtureGit (@('-C',$promisor,'config')+$setting)
    }
    $incomplete=ConvertFrom-RepositoryProviderResult (Invoke-Provider $after $promisor -Explicit) $after
    if($incomplete.status -cne 'not-measured' -or $incomplete.metrics.Count -or (Test-Path -LiteralPath $object)){throw 'Explicit provider lazily fetched a missing blob'}
    if($IsWindows){
        $marker=Join-Path $promisor 'unexpected-remote-helper.txt'
        $url='ext::cmd.exe /c echo PROBE>'+($marker.Replace(' ','% '))
        $null=Invoke-FixtureGit @('-C',$promisor,'config','remote.origin.url',$url)
        $incomplete=ConvertFrom-RepositoryProviderResult (Invoke-Provider $after $promisor -Explicit) $after
        if($incomplete.status -cne 'not-measured' -or $incomplete.metrics.Count -or (Test-Path -LiteralPath $marker) -or (Test-Path -LiteralPath $object)){throw 'Explicit provider invoked a remote helper'}
    }
    'PASS: real IssuePilot PowerShell AST provider; exact Git revisions, complexity, static import fanout/edges/cycle, affected modules, working changes, unsupported/invalid scope and deterministic output.'
}finally{
    $resolved=[IO.Path]::GetFullPath($root)
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -match '^issuepilot-real-provider-[a-f0-9]{32}$'){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

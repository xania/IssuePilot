# IssuePilot's repository-owned deterministic PowerShell measurement adapter.
# Legacy pinned copy uses the candidate working directory; explicit source mode uses a protected bundle directory.
# It reads source blobs or working files as data and never executes candidate code.
# issuepilot-canonical-measurement-contract: v1; helpers: none
#requires -Version 7.0
param([Parameter(Mandatory)][string]$RequestJson,[string]$RepositoryPath,[string]$GitExecutable)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'

# This mode is intended only for the independently enrolled canonical-source
# launcher. It is not a general PowerShell execution sandbox. The dispatcher
# must supply an absolute trusted Git executable and protect the bundle.
$script:ExplicitMeasurementSource=$PSBoundParameters.ContainsKey('RepositoryPath') -or $PSBoundParameters.ContainsKey('GitExecutable')
if($script:ExplicitMeasurementSource){
    if(!$PSBoundParameters.ContainsKey('RepositoryPath') -or !$PSBoundParameters.ContainsKey('GitExecutable')){exit 2}
    # Only modules from the already trusted PowerShell installation.
    $env:PSModulePath=[IO.Path]::Combine($PSHOME,'Modules')
}
function Get-PlainMeasurementPath([string]$Path,[bool]$Directory) {
    if(![IO.Path]::IsPathFullyQualified($Path)){throw 'unqualified-explicit-source-path'}
    $full=[IO.Path]::GetFullPath($Path)
    $item=Get-Item -LiteralPath $full -Force -ErrorAction Stop
    if([bool]$item.PSIsContainer -ne $Directory){throw 'explicit-source-path-type'}
    while($item){
        if($item.LinkType -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'linked-explicit-source-path'}
        $parent=Split-Path -Parent $item.FullName
        $item=if($parent -and $parent -ne $item.FullName){Get-Item -LiteralPath $parent -Force -ErrorAction Stop}
    }
    $full
}
function Test-MeasurementPathContained([string]$Path,[string]$Root){
    $prefix=$Root.TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    $Path -ieq $Root -or $Path.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)
}

function Read-MeasurementRequest([string]$Json) {
    if($Json.Length -gt 32768){throw 'request-bound'}
    $fields=@('version','repository','operation','phase','base','head','revision','scope','paths')
    # Inspect raw JSON before ConvertFrom-Json can collapse duplicate keys.
    $document=[System.Text.Json.JsonDocument]::Parse($Json)
    try{
        if($document.RootElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object){throw 'invalid-request'}
        $keys=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach($property in $document.RootElement.EnumerateObject()){
            if($property.Name -cnotin $fields -or !$keys.Add($property.Name)){throw 'invalid-request'}
            if($property.Name -ceq 'version'){
                if($property.Value.ValueKind -ne [System.Text.Json.JsonValueKind]::Number){throw 'invalid-request'}
            }elseif($property.Name -ceq 'paths'){
                if($property.Value.ValueKind -ne [System.Text.Json.JsonValueKind]::Array){throw 'invalid-request'}
                foreach($element in $property.Value.EnumerateArray()){
                    if($element.ValueKind -ne [System.Text.Json.JsonValueKind]::String){throw 'invalid-request'}
                }
            }elseif($property.Value.ValueKind -ne [System.Text.Json.JsonValueKind]::String){throw 'invalid-request'}
        }
        if($keys.Count -ne $fields.Count){throw 'invalid-request'}
    }finally{$document.Dispose()}
    $r=$Json|ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
    if($r -isnot [System.Collections.IDictionary] -or $r.Count -ne $fields.Count -or @($fields|Where-Object {$_ -cnotin $r.Keys}).Count){throw 'invalid-request'}
    if(($r.version -isnot [int] -and $r.version -isnot [long]) -or $r.version -ne 1 -or
       $r.repository -cne 'xania/issuepilot' -or $r.operation -cne 'measure' -or $r.scope -cne 'changed-code' -or
       $r.base -cnotmatch '^[a-f0-9]{40}$' -or $r.head -cnotmatch '^[a-f0-9]{40}$' -or
       $r.phase -cnotin 'final','working' -or $r.revision -cnotin @($r.base,$r.head,'working') -or
       ($r.phase -ceq 'final' -and $r.revision -ceq 'working') -or
       ($r.phase -ceq 'working' -and $r.revision -cnotin @($r.base,'working')) -or
       $r.paths -isnot [array] -or $r.paths.Count -gt 100){throw 'invalid-request'}
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($p in $r.paths){
        if($p -isnot [string] -or $p -cnotmatch '^[A-Za-z0-9_./ -]{1,240}$' -or $p.StartsWith('/') -or
           $p -match '(^|/)\.{1,2}(/|$)|(^|/)\.git(/|$)|//|/$' -or !$seen.Add($p)){throw 'invalid-path'}
    }
    return $r
}
function Invoke-MeasurementGit([string]$Root,[string[]]$Arguments,[int]$Limit,[Diagnostics.Stopwatch]$Budget) {
    if($Budget.Elapsed.TotalSeconds -gt 45){throw 'provider-time-budget'}
    $executable=if($script:ExplicitMeasurementSource){$script:MeasurementGitExecutable}else{(Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source}
    $candidatePrefix=[IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if([IO.Path]::GetFullPath($executable).StartsWith($candidatePrefix,[StringComparison]::OrdinalIgnoreCase)){throw 'candidate-controlled-git'}
    $psi=[Diagnostics.ProcessStartInfo]::new($executable)
    $psi.WorkingDirectory=if($script:ExplicitMeasurementSource){$script:MeasurementLaunchRoot}else{$Root}
    $psi.UseShellExecute=$false;$psi.CreateNoWindow=$true
    if($script:ExplicitMeasurementSource){
        if(!$Arguments.Count -or $Arguments[0] -cnotin 'rev-parse','ls-tree','cat-file'){throw 'unexpected-measurement-git-command'}
        # Do not let inherited Git/config/path overrides select a different
        # repository or executable. All invoked Git commands are built-in data reads.
        foreach($name in @($psi.Environment.Keys|Where-Object {$_ -imatch '^GIT_'})){$null=$psi.Environment.Remove($name)}
        $psi.Environment['GIT_CONFIG_NOSYSTEM']='1'
        $psi.Environment['GIT_CONFIG_GLOBAL']=if($IsWindows){'NUL'}else{'/dev/null'}
        $psi.Environment['GIT_OPTIONAL_LOCKS']='0'
        # A missing promisor blob must remain missing. Git's built-in reads
        # can otherwise lazy-fetch through candidate-configured remote helpers.
        $psi.Environment['GIT_NO_LAZY_FETCH']='1'
        $psi.Environment['GIT_ALLOW_PROTOCOL']=''
        $psi.ArgumentList.Add('-c');$psi.ArgumentList.Add('protocol.allow=never')
        $psi.Environment['PATH']=@((Split-Path -Parent $executable),$(if($IsWindows){[Environment]::GetFolderPath([Environment+SpecialFolder]::System)}else{'/usr/bin'})) -join [IO.Path]::PathSeparator
        $psi.ArgumentList.Add('-C');$psi.ArgumentList.Add($Root)
    }
    $psi.RedirectStandardOutput=$psi.RedirectStandardError=$true
    foreach($arg in @('--no-replace-objects','--literal-pathspecs','-c','core.hooksPath=/dev/null','-c','core.fsmonitor=false')+$Arguments){$psi.ArgumentList.Add($arg)}
    $process=[Diagnostics.Process]::Start($psi);$out=[IO.MemoryStream]::new()
    try{
        $buffers=@(
            [pscustomobject]@{Stream=$process.StandardOutput.BaseStream;Buffer=[byte[]]::new(4096);Task=$null;Count=0;Done=$false;IsOutput=$true},
            [pscustomobject]@{Stream=$process.StandardError.BaseStream;Buffer=[byte[]]::new(1024);Task=$null;Count=0;Done=$false;IsOutput=$false}
        )
        foreach($b in $buffers){$b.Task=$b.Stream.ReadAsync($b.Buffer,0,$b.Buffer.Length)}
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while(@($buffers|Where-Object {!$_.Done}).Count -or !$process.HasExited){
            if($clock.Elapsed.TotalSeconds -gt 5 -or $Budget.Elapsed.TotalSeconds -gt 45){throw 'provider-time-budget'}
            foreach($b in $buffers){
                if($b.Done -or !$b.Task.IsCompleted){continue}
                $read=$b.Task.GetAwaiter().GetResult()
                if($read -eq 0){$b.Done=$true;continue}
                $b.Count+=$read
                if($b.Count -gt $(if($b.IsOutput){$Limit}else{4096})){throw 'source-output-bound'}
                if($b.IsOutput){$out.Write($b.Buffer,0,$read)}
                $b.Task=$b.Stream.ReadAsync($b.Buffer,0,$b.Buffer.Length)
            }
            Start-Sleep -Milliseconds 5
        }
        if($process.ExitCode -ne 0 -or $buffers[1].Count){throw 'git-source-unavailable'}
        return ,$out.ToArray()
    }finally{
        if(!$process.HasExited){$process.Kill($true);$null=$process.WaitForExit(5000)}
        $process.Dispose();$out.Dispose()
    }
}
function ConvertFrom-MeasurementUtf8([byte[]]$Bytes) {
    try{return [Text.UTF8Encoding]::new($false,$true).GetString($Bytes).TrimStart([char]0xfeff)}
    catch{throw 'unsupported-source-encoding'}
}
function Get-GitPowerShellSources([string]$Root,[string]$Revision,[string[]]$Paths,[Diagnostics.Stopwatch]$Budget){
    $result=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    $raw=ConvertFrom-MeasurementUtf8 (Invoke-MeasurementGit $Root (@('ls-tree','-r','-l','-z',$Revision,'--')+$Paths) 32768 $Budget)
    $total=0
    foreach($entry in $raw.Split([char]0,[StringSplitOptions]::RemoveEmptyEntries)){
        if($entry -cnotmatch '^100(?:644|755) blob ([a-f0-9]{40}) +([0-9]+)\t([A-Za-z0-9_./ -]+)$'){throw 'unsupported-tree-entry'}
        $blob=$Matches[1];$length=[long]$Matches[2];$path=$Matches[3]
        if($path -cnotin $Paths -or $result.ContainsKey($path)){throw 'unexpected-tree-entry'}
        $total+=$length
        if($length -gt 262144 -or $total -gt 2097152){throw 'source-size-bound'}
        $bytes=Invoke-MeasurementGit $Root @('cat-file','blob',$blob) 262144 $Budget
        if($bytes.Length -ne $length){throw 'source-identity-mismatch'}
        $result.Add($path,(ConvertFrom-MeasurementUtf8 $bytes))
    }
    return ,$result
}
function Get-WorkingSourceItem([string]$Root,[string]$Path){
    $current=$Root;$item=Get-Item -LiteralPath $current -Force -ErrorAction Stop
    if($item.Attributes -band [IO.FileAttributes]::ReparsePoint -or $item.LinkType){throw 'unsupported-linked-source'}
    foreach($segment in $Path.Split('/')){
        $current=Join-Path $current $segment
        try{$item=Get-Item -LiteralPath $current -Force -ErrorAction Stop}catch [System.Management.Automation.ItemNotFoundException]{return}
        if($item.Attributes -band [IO.FileAttributes]::ReparsePoint -or $item.LinkType){throw 'unsupported-linked-source'}
    }
    if($item.PSIsContainer){throw 'unsupported-working-entry'}
    return $item
}
function Read-BoundedWorkingSource([string]$Root,[string]$Path,[int]$Limit,$Before){
    $length=$Before.Length;$lastWrite=$Before.LastWriteTimeUtc;$creation=$Before.CreationTimeUtc
    $stream=[IO.File]::Open($Before.FullName,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try{
        $opened=Get-WorkingSourceItem $Root $Path
        if(!$opened -or $opened.Length -ne $length -or $opened.LastWriteTimeUtc -ne $lastWrite -or
           $opened.CreationTimeUtc -ne $creation -or $stream.Length -ne $length){throw 'source-changed-during-measurement'}
        $buffer=[byte[]]::new(4096);$bytes=[IO.MemoryStream]::new()
        try{
            # Never consume more than the actual byte budget plus one sentinel.
            while($bytes.Length -le $Limit){
                $read=$stream.Read($buffer,0,[Math]::Min($buffer.Length,$Limit+1-[int]$bytes.Length))
                if($read -eq 0){break}
                if($bytes.Length+$read -gt $Limit){throw 'source-size-bound'}
                $bytes.Write($buffer,0,$read)
            }
            $after=Get-WorkingSourceItem $Root $Path
            if(!$after -or $bytes.Length -ne $length -or $stream.Length -ne $length -or
               $after.Length -ne $length -or $after.LastWriteTimeUtc -ne $lastWrite -or
               $after.CreationTimeUtc -ne $creation){throw 'source-changed-during-measurement'}
            return ,$bytes.ToArray()
        }finally{$bytes.Dispose()}
    }finally{$stream.Dispose()}
}
function Get-WorkingPowerShellSources([string]$Root,[string[]]$Paths){
    $result=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    $total=0
    foreach($p in $Paths){
        $item=Get-WorkingSourceItem $Root $p
        if(!$item){continue}
        $bytes=Read-BoundedWorkingSource $Root $p ([Math]::Min(262144,2097152-$total)) $item
        $total+=$bytes.Length
        $result.Add($p,(ConvertFrom-MeasurementUtf8 $bytes))
    }
    return ,$result
}
function Get-NearestNamedFunction($Node){
    $parent=$Node.Parent
    while($parent){
        if($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]){return $parent}
        $parent=$parent.Parent
    }
}
function Get-LexicalFunctionName($Function){
    $parts=@($Function.Name.ToLowerInvariant());$parent=Get-NearestNamedFunction $Function
    while($parent){$parts=@($parent.Name.ToLowerInvariant())+$parts;$parent=Get-NearestNamedFunction $parent}
    return ($parts -join '/')
}
function Get-PowerShellDecisionWeight($Node){
    if($Node -is [System.Management.Automation.Language.IfStatementAst]){return $Node.Clauses.Count}
    if($Node -is [System.Management.Automation.Language.SwitchStatementAst]){return $Node.Clauses.Count}
    if($Node -is [System.Management.Automation.Language.TryStatementAst]){return $Node.CatchClauses.Count}
    if($Node -is [System.Management.Automation.Language.LoopStatementAst] -or
       $Node -is [System.Management.Automation.Language.TernaryExpressionAst]){return 1}
    if($Node -is [System.Management.Automation.Language.BinaryExpressionAst] -and
       [string]$Node.Operator -cin 'And','Or','QuestionQuestion'){return 1}
    if($Node -is [System.Management.Automation.Language.PipelineChainAst]){return 1}
    return 0
}
function ConvertTo-StaticLocalImport([string]$Source,$Expression){
    if($Expression -isnot [System.Management.Automation.Language.ExpandableStringExpressionAst] -or
       $Expression.NestedExpressions.Count -ne 1 -or
       $Expression.NestedExpressions[0] -isnot [System.Management.Automation.Language.VariableExpressionAst] -or
       $Expression.NestedExpressions[0].VariablePath.UserPath -ine 'PSScriptRoot'){return}
    if($Expression.Value -inotmatch '^\$PSScriptRoot[/\\]([A-Za-z0-9_./\\ -]+)\.(ps1|psm1|psd1)$'){return}
    $relative=$Matches[1]+'.'+$Matches[2]
    $parts=[Collections.Generic.List[string]]::new()
    $separator=$Source.LastIndexOf('/')
    if($separator -gt 0){foreach($p in $Source.Substring(0,$separator).Split('/')){$parts.Add($p)}}
    foreach($p in ($relative.Replace('\','/')).Split('/')){
        if($p -ceq '.' -or !$p){continue}
        if($p -ceq '..'){if(!$parts.Count){return};$parts.RemoveAt($parts.Count-1)}
        else{if($p -ieq '.git'){return};$parts.Add($p)}
    }
    if(!$parts.Count){return}
    return ($parts -join '/')
}
function Get-StaticImportExpression($Command){
    if([string]$Command.InvocationOperator -ceq 'Dot'){
        return [pscustomobject]@{IsImport=$true;Expression=$Command.CommandElements[0]}
    }
    if($Command.GetCommandName() -ine 'Import-Module'){return [pscustomobject]@{IsImport=$false;Expression=$null}}
    if($Command.CommandElements.Count -lt 2){return [pscustomobject]@{IsImport=$true;Expression=$null}}
    $first=$Command.CommandElements[1]
    if($first -is [System.Management.Automation.Language.CommandParameterAst]){
        if($first.ParameterName -ine 'Name'){return [pscustomobject]@{IsImport=$true;Expression=$null}}
        if($first.Argument){return [pscustomobject]@{IsImport=$true;Expression=$first.Argument}}
        $first=if($Command.CommandElements.Count -gt 2){$Command.CommandElements[2]}else{$null}
    }
    return [pscustomobject]@{IsImport=$true;Expression=$first}
}
function Get-OrdinalUniqueStrings([string[]]$Values){
    $unique=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($v in $Values){$null=$unique.Add($v)}
    $sorted=[string[]]@($unique)
    [Array]::Sort($sorted,[StringComparer]::Ordinal)
    return $sorted
}
function Get-PowerShellSourceFeatures([string]$Path,[string]$Text){
    # Git blobs and Windows worktree files can differ only in line endings.
    $Text=$Text -replace '\r\n',([string][char]10)
    $tokens=$null;$errors=$null
    $ast=[System.Management.Automation.Language.Parser]::ParseInput($Text,[ref]$tokens,[ref]$errors)
    if($errors.Count){throw 'powershell-parse-error'}
    if($ast.Find({param($n) $n -is [System.Management.Automation.Language.TypeDefinitionAst] -and $n.IsClass},$true)){throw 'unsupported-class-methods'}
    $functions=@($ast.FindAll({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst]},$true))
    $weights=[Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
    $weights.Add('script',1)
    foreach($fn in $functions){
        $name='fn/'+(Get-LexicalFunctionName $fn)
        if(!$weights.ContainsKey($name)){$weights.Add($name,1)}
    }
    $imports=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase);$dynamic=0
    foreach($node in $ast.FindAll({param($n) $true},$true)){
        $weight=Get-PowerShellDecisionWeight $node
        if($weight){
            $owner=Get-NearestNamedFunction $node
            $name=if($owner){'fn/'+(Get-LexicalFunctionName $owner)}else{'script'}
            $weights[$name]+=$weight
        }
        if($node -is [System.Management.Automation.Language.CommandAst]){
            $import=Get-StaticImportExpression $node
            if($import.IsImport){
                $target=ConvertTo-StaticLocalImport $Path $import.Expression
                if($target){$null=$imports.Add($target)}else{$dynamic++}
            }
        }
    }
    # Remove only outermost named functions from script-level text. Compare
    # full source extents for named functions; duplicate lexical names are unknown.
    $top=$Text
    foreach($fn in @($functions|Where-Object {!(Get-NearestNamedFunction $_)}|Sort-Object {$_.Extent.StartOffset} -Descending)){
        $top=$top.Remove($fn.Extent.StartOffset,$fn.Extent.EndOffset-$fn.Extent.StartOffset)
    }
    $symbols=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $symbols['script']=[pscustomobject]@{text=$top;value=$weights['script'];reason=''}
    foreach($group in $functions|Group-Object -Property { 'fn/'+(Get-LexicalFunctionName $_) } -CaseSensitive){
        $symbols[$group.Name]=if($group.Count -eq 1){
            [pscustomobject]@{text=$group.Group[0].Extent.Text;value=$weights[$group.Name];reason=''}
        }else{
            [pscustomobject]@{text=(@($group.Group|ForEach-Object {$_.Extent.Text}) -join [char]0);value=$null;reason='duplicate-lexical-symbol'}
        }
    }
    return [pscustomobject]@{symbols=$symbols;imports=@(Get-OrdinalUniqueStrings @($imports));dynamic=$dynamic}
}
function Get-SourceSnapshot($Sources){
    $features=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach($p in $Sources.Keys){$features.Add($p,(Get-PowerShellSourceFeatures $p $Sources[$p]))}
    return ,$features
}
function Get-PortableMetricSubject([string]$Subject){
    if($Subject -cmatch '^[A-Za-z0-9_.:/+<>#()-]{1,128}$'){return $Subject}
    return 'sha256-'+[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Subject))).ToLowerInvariant()
}
function New-MeasurementMetric([string]$Id,[string]$Unit,[string]$Subject,[string]$Location,$Value,$Threshold,[string]$Reason=''){
    return [ordered]@{id=$Id;unit=$Unit;subject=(Get-PortableMetricSubject $Subject);location=$Location;value=$Value;threshold=$Threshold;reason=$Reason}
}
function Get-ReachableScripts([string]$Start,$Graph){
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $pending=[Collections.Generic.Stack[string]]::new()
    foreach($neighbor in $Graph[$Start]){$pending.Push($neighbor)}
    while($pending.Count){
        $node=$pending.Pop()
        if($seen.Add($node)){foreach($neighbor in $Graph[$node]){$pending.Push($neighbor)}}
    }
    return ,$seen
}
function Get-CyclicChangedComponents($Snapshot){
    $graph=[Collections.Generic.Dictionary[string,string[]]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach($path in $Snapshot.Keys){
        if($graph.ContainsKey($path)){throw 'case-colliding-source-path'}
        $graph[$path]=[string[]]@($Snapshot[$path].imports|Where-Object {$_ -iin $Snapshot.Keys})
    }
    $handled=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase);$count=0
    foreach($node in @($graph.Keys|Sort-Object -CaseSensitive)){
        if($handled.Contains($node)){continue}
        $forward=Get-ReachableScripts $node $graph
        $null=$handled.Add($node)
        if(!$forward.Contains($node)){continue}
        $count++
        foreach($neighbor in $forward){
            if((Get-ReachableScripts $neighbor $graph).Contains($node)){$null=$handled.Add($neighbor)}
        }
    }
    return $count
}
function Get-SnapshotMetrics($Before,$After,[string[]]$Paths,[bool]$UseBase){
    $selected=if($UseBase){$Before}else{$After}
    foreach($p in $Paths){
        $old=if($Before.ContainsKey($p)){$Before[$p]}else{$null}
        $new=if($After.ContainsKey($p)){$After[$p]}else{$null}
        $current=if($UseBase){$old}else{$new}
        if(!$current){continue}
        $names=@(Get-OrdinalUniqueStrings (@(if($old){$old.symbols.Keys})+@(if($new){$new.symbols.Keys})))
        foreach($name in $names){
            $a=if($old -and $old.symbols.ContainsKey($name)){$old.symbols[$name]}else{$null}
            $b=if($new -and $new.symbols.ContainsKey($name)){$new.symbols[$name]}else{$null}
            if($a -and $b -and $a.text -ceq $b.text){continue}
            $symbol=if($UseBase){$a}else{$b}
            if($symbol){New-MeasurementMetric 'ps-cyclomatic-complexity' 'paths' "$p#$name" $p $symbol.value 12 $symbol.reason}
        }
        New-MeasurementMetric 'ps-static-import-fanout' 'edges' $p $p $current.imports.Count 8
        New-MeasurementMetric 'ps-unclassified-imports' 'commands' $p $p $current.dynamic $null
        foreach($target in $current.imports){
            New-MeasurementMetric 'ps-static-import-edge' 'count' "$p#$target" $p 1 $null
        }
    }
    $location=$Paths[0]
    New-MeasurementMetric 'ps-affected-script-components' 'components' 'changed-scope' $location $selected.Count $null
    New-MeasurementMetric 'ps-static-changed-scope-cycles' 'components' 'changed-scope' $location (Get-CyclicChangedComponents $selected) 0
}

try{$request=Read-MeasurementRequest $RequestJson}catch{exit 2}
$result=[ordered]@{version=$request.version;repository=$request.repository;operation=$request.operation;phase=$request.phase;base=$request.base;head=$request.head;revision=$request.revision;scope=$request.scope;status='not-measured';reason='';metrics=@()}
try{
    $paths=[string[]]@(Get-OrdinalUniqueStrings @($request.paths|Where-Object {$_ -imatch '\.(ps1|psm1)$'}))
    if(!$paths.Count){throw 'no-powershell-source'}
    if($paths.Count -gt 32){throw 'scope-file-bound'}
    $budget=[Diagnostics.Stopwatch]::StartNew()
    if($script:ExplicitMeasurementSource){
        $root=Get-PlainMeasurementPath $RepositoryPath $true
        $script:MeasurementLaunchRoot=Get-PlainMeasurementPath (Get-Location).Path $true
        $script:MeasurementGitExecutable=Get-PlainMeasurementPath $GitExecutable $false
        $sourceDirectory=Get-PlainMeasurementPath $PSScriptRoot $true
        if($script:MeasurementLaunchRoot -cne $sourceDirectory -or
            (Test-MeasurementPathContained $sourceDirectory $root) -or (Test-MeasurementPathContained $root $sourceDirectory) -or
            (Test-MeasurementPathContained $script:MeasurementGitExecutable $root) -or (Test-MeasurementPathContained $script:MeasurementGitExecutable $sourceDirectory)){
            throw 'explicit-source-boundary-mismatch'
        }
        if([IO.Path]::GetFileName($script:MeasurementGitExecutable) -inotmatch '^git(?:\.exe)?$'){throw 'unexpected-explicit-git-tool'}
    }else{$root=(Get-Location).Path}
    $top=(ConvertFrom-MeasurementUtf8 (Invoke-MeasurementGit $root @('rev-parse','--show-toplevel') 4096 $budget)).Trim()
    if([IO.Path]::GetFullPath($top) -ine [IO.Path]::GetFullPath($root)){throw 'candidate-root-mismatch'}
    $head=(ConvertFrom-MeasurementUtf8 (Invoke-MeasurementGit $root @('rev-parse','HEAD') 128 $budget)).Trim()
    if($head -cne $request.head){throw 'candidate-head-mismatch'}
    foreach($revision in @($request.base,$request.head)|Sort-Object -Unique){
        $type=(ConvertFrom-MeasurementUtf8 (Invoke-MeasurementGit $root @('cat-file','-t',$revision) 128 $budget)).Trim()
        if($type -cne 'commit'){throw 'revision-not-commit'}
    }
    $before=Get-SourceSnapshot (Get-GitPowerShellSources $root $request.base $paths $budget)
    $after=if($request.phase -ceq 'working'){Get-SourceSnapshot (Get-WorkingPowerShellSources $root $paths)}
           else{Get-SourceSnapshot (Get-GitPowerShellSources $root $request.head $paths $budget)}
    $metrics=@(Get-SnapshotMetrics $before $after $paths ($request.revision -ceq $request.base))
    if($metrics.Count -gt 64){throw 'metric-count-bound'}
    $result.status='measured';$result.metrics=$metrics
}catch{
    $result.status='not-measured';$result.metrics=@()
    $reason=$_.Exception.Message
    $result.reason=if($reason -cmatch '^[a-z][a-z0-9-]{0,63}$'){$reason}else{'measurement-unavailable'}
}
$json=ConvertTo-Json -InputObject $result -Depth 6 -Compress
if($json.Length -gt 32768){$result.status='not-measured';$result.reason='metric-output-bound';$result.metrics=@();$json=ConvertTo-Json -InputObject $result -Depth 6 -Compress}
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
[Console]::Out.WriteLine($json)

param([Parameter(Mandatory)][string]$RequestJson)
$ErrorActionPreference='Stop'
$r=$RequestJson|ConvertFrom-Json
$metrics=@(foreach($path in $r.paths|Where-Object {$_ -eq 'graph.txt'}){
    $lines=@(if($r.revision -eq 'working'){Get-Content -LiteralPath $path}else{git show "$($r.revision):$path"})
    if($r.revision -ne 'working' -and $LASTEXITCODE){throw 'fixture read failed'}
    $edges=@($lines|Where-Object {$_ -cmatch '^[A-Z]->[A-Z]$'}|Sort-Object -Unique)
    $modules=@($lines|Where-Object {$_ -cmatch '^module [A-Z]$'}|ForEach-Object {$_[-1]}|Sort-Object -Unique)
    foreach($m in $modules){
        @{id='fixture-fanout';unit='edges';subject=[string]$m;location=$path;value=@($edges|Where-Object {$_[0] -ceq $m}).Count;threshold=1;reason=''}
    }
    foreach($edge in $edges){
        @{id='fixture-edge';unit='count';subject=$edge.Replace('->',':');location=$path;value=1;threshold=$null;reason=''}
    }
    $cycleCount=@($edges|Where-Object {$_.Substring(3,1)+'->'+$_.Substring(0,1) -cin $edges}).Count/2
    @{id='fixture-two-node-cycles';unit='cycles';subject='graph';location=$path;value=$cycleCount;threshold=0;reason=''}
    @{id='fixture-modules';unit='components';subject='graph';location=$path;value=$modules.Count;threshold=$null;reason=''}
})
@{version=1;repository=$r.repository;operation=$r.operation;phase=$r.phase;base=$r.base;head=$r.head;revision=$r.revision;scope=$r.scope;status='measured';reason='';metrics=$metrics}|ConvertTo-Json -Depth 7 -Compress

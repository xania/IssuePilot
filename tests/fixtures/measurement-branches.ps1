param([Parameter(Mandatory)][string]$RequestJson)
$ErrorActionPreference='Stop'
$r=$RequestJson|ConvertFrom-Json
$metrics=@(foreach($path in $r.paths|Where-Object {$_ -eq 'logic.txt'}){
    $lines=@(if($r.revision -eq 'working'){Get-Content -LiteralPath $path}else{git show "$($r.revision):$path"})
    if($r.revision -ne 'working' -and $LASTEXITCODE){throw 'fixture read failed'}
    foreach($line in $lines){
        if($line -cmatch '^method ([A-Za-z]+): (.*)$'){
            $name=$Matches[1];$body=$Matches[2]
            # Fixture methodology: one base path, plus each if/while, &&
            # and switch case. This is a repo-specific test grammar, not a universal analyzer.
            $value=1+[regex]::Matches($body,'\b(if|while|case)\b|&&').Count
            @{id='fixture-complexity';unit='paths';subject=$name;location=$path;value=$value;threshold=3;reason=''}
        }
    }
})
@{version=1;repository=$r.repository;operation=$r.operation;phase=$r.phase;base=$r.base;head=$r.head;revision=$r.revision;scope=$r.scope;status='measured';reason='';metrics=$metrics}|ConvertTo-Json -Depth 7 -Compress

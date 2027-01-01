param([string]$RequestJson)
$r=$RequestJson|ConvertFrom-Json
$status=if($r.phase -ceq 'before-publish'){'hold'}else{'pass'}
@{version=1;repository=$r.repository;operation=$r.operation;phase=$r.phase;base=$r.base;head=$r.head;revision=$r.revision;scope=$r.scope;status=$status;reason=$(if($status -ceq 'hold'){'fixture_denied'}else{''});metrics=@()}|ConvertTo-Json -Depth 5 -Compress

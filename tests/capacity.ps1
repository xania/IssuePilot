$ErrorActionPreference='Stop'
$worker=Join-Path $PSScriptRoot '../common.ps1'
$t=$null;$e=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($worker,[ref]$t,[ref]$e)
if($e.Count){throw ($e|Out-String)}
foreach($name in 'Test-ImplementationKind','Test-CloudTriageKind','Test-JobCapacity','Enter-Lock'){
    $def=$ast.Find({param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $name},$true)
    if(!$def){throw "Missing function $name"}
    . ([scriptblock]::Create($def.Extent.Text))
}
if (!(Test-JobCapacity 'triage' @('implement','triage','cloud-review') 'Ollama' 1 3)) {throw 'Cloud triage cannot use third slot'}
if (Test-JobCapacity 'cloud-review' @('implement','triage','cloud-review','triage') 'Ollama' 1 3) {throw 'Exceeded cloud pool'}
if (Test-JobCapacity 'repair' @('implement','triage') 'Ollama' 1 3) {throw 'Concurrent local implementation allowed'}
if (!(Test-JobCapacity 'repair' @('triage','cloud-review','triage') 'Ollama' 1 3)) {throw 'Cloud work blocked local repair'}
if (Test-JobCapacity 'implement' @('repair') 'Codex' 5 3) {throw 'Provider override allowed a second implementation'}
if (!(Test-JobCapacity 'review' @('implement') 'Codex' 5 3)) {throw 'Independent cloud review blocked'}
if(!(Test-JobCapacity 'ci-gate' @('implement') 'Codex' 1 3) -or !(Test-JobCapacity 'implement' @('ci-gate') 'Codex' 1 3) -or (Test-JobCapacity 'ci-gate' @('ci-gate') 'Codex' 1 3)){throw 'Status-only gate consumes a model slot or duplicates itself'}
$locks=(New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-capacity-'+[guid]::NewGuid().ToString('N')))).FullName
$one=$null;$two=$null
try {
    $one=Enter-Lock 'implementation-agent'
    $two=Enter-Lock 'implementation-agent'
    if (!$one -or $two) {throw 'Cross-worker implementation lock not exclusive'}
    $three=Enter-Lock 'triage-agent-1'
    if(!$three){throw 'Separate triage lock unavailable'}
    $three.Dispose()
    $one.Dispose();$one=$null
    $two=Enter-Lock 'implementation-agent'
    if(!$two){throw 'Implementation slot not released'}
    'PASS: one global implementation slot; separate three-way cloud pool'
} finally {
    if($one){$one.Dispose()};if($two){$two.Dispose()}
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    $resolved=[IO.Path]::GetFullPath($locks)
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and ([IO.Path]::GetFileName($resolved) -match '^issuepilot-capacity-[a-f0-9]{32}$')){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

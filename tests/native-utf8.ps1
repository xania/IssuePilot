$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../native.ps1')
. (Join-Path $PSScriptRoot '../handoff.ps1')
# Load just the production logging wrapper; don't initialize actual user state.
$t=$null;$e=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../common.ps1'),[ref]$t,[ref]$e)
if($e.Count){throw ($e|Out-String)}
$def=$ast.Find({param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq 'Invoke-Checked'},$true)
. ([scriptblock]::Create($def.Extent.Text))
$script:engine=(Get-Process -Id $PID).Path
$script:fixture=Join-Path $PSScriptRoot 'fixtures/gh-utf8.ps1'
function gh { & $script:engine -NoProfile -File $script:fixture @args }
$root=(New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-native-utf8-'+[guid]::NewGuid().ToString('N')))).FullName
$runDir=$root;$repo='fixture/project';$n=36;$sha='a'*40;$script:claimedHandoffs=@()
$script:LogFile=Join-Path $root 'run.log'
$originalEncoding=[Console]::OutputEncoding
$oldDir=$env:ISSUEPILOT_UTF8_TEST_DIR
$oldTamper=$env:ISSUEPILOT_UTF8_TAMPER
$env:ISSUEPILOT_UTF8_TEST_DIR=$root
$env:ISSUEPILOT_UTF8_TAMPER=''
try {
    [Text.Encoding]::RegisterProvider([Text.CodePagesEncodingProvider]::Instance)
    $legacy=[Text.Encoding]::GetEncoding(850)
    [Console]::OutputEncoding=$legacy
    $text="Repair the case " + [char]0x2014 + " caf" + [char]0x00e9 + ", na" + [char]0x00ef + "ve, " + [char]0x03a9 + "."
    $id=Publish-AgentHandoff 'error-repair' $sha 44 1 $text
    $claimed=Claim-AgentHandoffs 'error-repair' $sha 44 $id
    if(!$claimed.EndsWith($text,[StringComparison]::Ordinal)){throw 'Unicode handoff was corrupted'}
    if($script:claimedHandoffs[0].text -cne $text){throw 'Unicode claim text changed'}
    if([Console]::OutputEncoding.CodePage -ne $legacy.CodePage){throw 'Caller console encoding was not restored'}
    Complete-AgentHandoffs 'done'
    $saved=Get-Content -LiteralPath (Join-Path $root 'comment.json') -Encoding utf8 -Raw|ConvertFrom-Json
    if($saved.body -cne "<!-- issuepilot-handoff:v1 target=local-implementation kind=error-repair issue=36 sha=$sha pr=44 round=1 state=done -->$([Environment]::NewLine)$text"){throw 'Done comment exact content mismatch'}
    foreach($tamper in 'get-body','get-actor','get-id','patch-body','patch-actor','patch-id') {
        $id=Publish-AgentHandoff 'error-repair' $sha 44 1 $text
        $script:claimedHandoffs=@()
        $env:ISSUEPILOT_UTF8_TAMPER=$tamper
        $rejected=$false
        try { Claim-AgentHandoffs 'error-repair' $sha 44 $id|Out-Null } catch {
            if($_.Exception.Message -notin 'Handoff changed before state update.','Handoff state update not verified.'){throw}
            $rejected=$true
        }
        $env:ISSUEPILOT_UTF8_TAMPER=''
        if(!$rejected -or $script:claimedHandoffs.Count){throw "Unverified handoff accepted: $tamper"}
    }
    'PASS: raw native UTF-8 under CP850, exact Unicode claim and done; six modified ID/actor/body cases rejected'
} finally {
    [Console]::OutputEncoding=$originalEncoding
    $env:ISSUEPILOT_UTF8_TEST_DIR=$oldDir
    $env:ISSUEPILOT_UTF8_TAMPER=$oldTamper
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    $resolved=[IO.Path]::GetFullPath($root)
    if($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and ([IO.Path]::GetFileName($resolved) -match '^issuepilot-native-utf8-[a-f0-9]{32}$')){Remove-Item -LiteralPath $resolved -Recurse -Force}
}

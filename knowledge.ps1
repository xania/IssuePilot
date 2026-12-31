# Local advisory knowledge. Repository, signature and environment determine an
# indexed bucket; model context is never a complete filesystem scan.
function Get-KnowledgeHash([string]$Text) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
}
function Get-KnowledgePilotMode($Config,[string]$RunId) {
    if(!$Config.PSObject.Properties['knowledgePilot']){return 'off'}
    switch -CaseSensitive ([string]$Config.knowledgePilot){
        'observe' {return 'observe'}
        'retrieve' {return 'retrieve'}
        'experiment' {if(([Convert]::ToInt32((Get-KnowledgeHash $RunId).Substring(0,2),16)%2) -eq 0){return 'observe'};return 'retrieve'}
        default {return 'off'}
    }
}
function Get-KnowledgeErrorSignature([string]$Diagnostic) {
    if($Diagnostic -match 'Hosted model quota exhausted|provenance hold'){return ''}
    if($Diagnostic -match '\bNU1900\b'){return 'NU1900'}
    if($Diagnostic -match '\bNU1301\b'){return 'NU1301'}
    if($Diagnostic -match '\bNAMED_PIPE_ACCESS\b'){return 'NAMED_PIPE_ACCESS'}
    if($Diagnostic -match 'Package restore/dependency access failed\.'){return 'PACKAGE_RESTORE_ACCESS'}
    if($Diagnostic -match 'Sandbox or process launch failed\.'){return 'SANDBOX_LAUNCH'}
    if($Diagnostic -match 'Model context window exceeded\.'){return 'CONTEXT_WINDOW'}
    # Quota, ambiguous task/review failures and provenance holds are explicitly
    # not retry triggers or advice. Do not search/consume context for them.
    return ''
}
function Get-KnowledgeBucket([string]$Root,[string]$Repository,[string]$Signature,[string]$Environment) {
    if($Repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -or
        $Signature -cnotmatch '^[A-Z0-9_]{1,80}$' -or !$Environment -or $Environment.Length -gt 160){throw 'Invalid knowledge scope'}
    Join-Path (Join-Path $Root 'records') (Get-KnowledgeHash "$($Repository.ToLowerInvariant())|$Signature|$Environment")
}
function New-KnowledgeRecord([string]$Repository,[string]$Signature,[string]$Environment,[string]$Commit,
    [int]$Issue,[ValidateSet('observation','failed-attempt')][string]$Kind,[string]$Context,[object[]]$Paths=@(),[string]$Approach='', [string]$Outcome='observed', [string]$Alternative='') {
    if($Commit -cnotmatch '^[a-f0-9]{40,64}$' -or $Issue -lt 0 -or !$Context.Trim() -or
        $Context -notmatch '^[A-Za-z0-9 .,()''_/-]{1,240}$' -or
        @($Approach,$Outcome,$Alternative|Where-Object {$_ -notmatch '^[A-Za-z0-9 .,()''_/-]{0,180}$'}).Count){throw 'Invalid knowledge observation'}
    if(@($Context,$Approach,$Outcome,$Alternative|Where-Object {$_ -match '(?i)ghp_|github_pat_|sk-[a-z0-9]{12,}|bearer[ ]+[a-z0-9_-]{16,}|[a-z0-9_-]{48,}' }).Count){throw 'Potential secret in knowledge record'}
    if($Paths.Count -gt 10){throw 'Too many knowledge dependencies'}
    $verifiedPaths=@(foreach($p in $Paths){
        if($p.path -notmatch '^[A-Za-z0-9_. /-]{1,160}$' -or $p.path.StartsWith('/') -or
            $p.path -match '(^|/)\.{1,2}(/|$)' -or $p.path -match '(^|/)\.git(/|$)' -or
            $p.blob -cnotmatch '^[a-f0-9]{40,64}$'){throw 'Invalid knowledge evidence path'}
        [ordered]@{path=[string]$p.path;blob=[string]$p.blob}
    })
    # No-path error facts describe only the exact tool environment. Code
    # observations require file hashes or the same commit.
    $scope=if($Kind -ceq 'failed-attempt' -and !$verifiedPaths.Count){'environment'}else{'code'}
    $identity=[ordered]@{repo=$Repository.ToLowerInvariant();signature=$Signature;environment=$Environment;kind=$Kind;scope=$scope;context=$Context;approach=$Approach;outcome=$Outcome;alternative=$Alternative;paths=$verifiedPaths}
    if($scope -ceq 'code' -and !$verifiedPaths.Count){$identity['commit']=$Commit}
    $id=Get-KnowledgeHash ($identity|ConvertTo-Json -Depth 6 -Compress)
    [pscustomobject]@{version=1;id=$id;repository=$identity.repo;signature=$Signature;environment=$Environment;sourceCommit=$Commit;sourceIssue=$Issue;kind=$Kind;scope=$scope;context=$Context;approach=$Approach;outcome=$Outcome;alternative=$Alternative;paths=$verifiedPaths;createdAt=[datetime]::UtcNow.ToString('o')}
}
function Write-KnowledgeJsonOnce([string]$Path,$Object) {
    $null=New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force
    $bytes=[Text.Encoding]::UTF8.GetBytes(($Object|ConvertTo-Json -Depth 8 -Compress))
    $temp="$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllBytes($temp,$bytes)
        try {[IO.File]::Move($temp,$Path)} catch [IO.IOException] {if(!(Test-Path -LiteralPath $Path -PathType Leaf)){throw}}
    } finally {if(Test-Path -LiteralPath $temp){Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue}}
}
function Save-KnowledgeRecord([string]$Root,$Record) {
    $bucket=Get-KnowledgeBucket $Root $Record.repository $Record.signature $Record.environment
    Write-KnowledgeJsonOnce (Join-Path $bucket "$($Record.id).json") $Record
}
# The append-only feedback journal is the source of truth. Each trial has one
# immutable event per fact. Unknown or merely returned facts are not negative.
function Get-KnowledgeUsefulness([string]$Root,[string]$Id) {
    if($Id -cnotmatch '^[a-f0-9]{64}$'){throw 'Invalid knowledge fact identity'}
    $folder=Join-Path (Join-Path $Root 'feedback') $Id
    $consulted=0L;$helped=0L;$noEffect=0L;$harmful=0L;$unused=0L;$unknown=0L
    if(Test-Path -LiteralPath $folder -PathType Container){
        foreach($file in @(Get-ChildItem -LiteralPath $folder -File -Filter '*.json')){
            try {
                if($file.BaseName -cnotmatch '^[a-f0-9]{64}$' -or $file.Length -gt 4096){continue}
                $event=Get-Content -LiteralPath $file.FullName -Raw|ConvertFrom-Json -ErrorAction Stop
                if($event.id -cne $Id -or $event.loaded -isnot [bool] -or !$event.loaded){continue}
                $consulted++
                if(!$event.PSObject.Properties['used'] -or $event.used -isnot [bool] -or !$event.PSObject.Properties['effect']){$unknown++;continue}
                switch -CaseSensitive ($event.effect){
                    'helped' {if($event.used){$helped++}else{$unknown++}}
                    'no-effect' {if($event.used){$noEffect++}else{$unknown++}}
                    'harmful' {if($event.used){$harmful++}else{$unknown++}}
                    'unused' {if(!$event.used){$unused++}else{$unknown++}}
                    default {$unknown++}
                }
            } catch {}
        }
    }
    $notHelpful=$noEffect+$harmful+$unused
    $assessed=$helped+$notHelpful
    [pscustomobject]@{
        consulted=$consulted;assessed=$assessed;helped=$helped;notHelpful=$notHelpful
        noEffect=$noEffect;harmful=$harmful;unused=$unused;unknown=$unknown
        score=if($assessed){[double]$helped/$assessed}else{$null}
        rankScore=$helped-2*$harmful-$unused
        disabled=($assessed -ge 100 -and $helped -eq 0)
    }
}
function Get-KnowledgeScore([string]$Root,[string]$Id) {
    (Get-KnowledgeUsefulness $Root $Id).rankScore
}
function Get-KnowledgeFactReport([string]$Root) {
    $records=Join-Path $Root 'records'
    if(!(Test-Path -LiteralPath $records -PathType Container)){return}
    foreach($bucket in @(Get-ChildItem -LiteralPath $records -Directory)){
        foreach($file in @(Get-ChildItem -LiteralPath $bucket.FullName -File -Filter '*.json')){
            try {
                if($file.Length -gt 8192 -or $file.BaseName -cnotmatch '^[a-f0-9]{64}$'){continue}
                $r=Get-Content -LiteralPath $file.FullName -Raw|ConvertFrom-Json -ErrorAction Stop
                if($r.version -ne 1 -or $r.id -cne $file.BaseName){continue}
                $expected=New-KnowledgeRecord $r.repository $r.signature $r.environment $r.sourceCommit ([int]$r.sourceIssue) $r.kind $r.context @($r.paths) $r.approach $r.outcome $r.alternative
                if($expected.id -cne $r.id -or $expected.scope -cne $r.scope -or [IO.Path]::GetFullPath((Get-KnowledgeBucket $Root $r.repository $r.signature $r.environment)) -ne $bucket.FullName){continue}
                $stats=Get-KnowledgeUsefulness $Root $r.id
                [pscustomobject]@{id=$r.id;repository=$r.repository;signature=$r.signature;sourceIssue=$r.sourceIssue;reportedAt=$r.createdAt;context=$r.context;consulted=$stats.consulted;assessed=$stats.assessed;helped=$stats.helped;notHelpful=$stats.notHelpful;unknown=$stats.unknown;score=$stats.score;disabled=$stats.disabled}
            }catch{}
        }
    }
}
function Find-KnowledgeRecords([string]$Root,[string]$Repository,[string]$Signature,[string]$Environment,[string]$Head,[scriptblock]$ResolveBlob) {
    $bucket=Get-KnowledgeBucket $Root $Repository $Signature $Environment
    if(!(Test-Path -LiteralPath $bucket)){return}
    $candidates=@(foreach($file in @(Get-ChildItem -LiteralPath $bucket -File -Filter '*.json' |Sort-Object LastWriteTime -Descending|Select-Object -First 100)){
        try {
            if($file.Length -gt 8192){continue}
            $r=Get-Content -LiteralPath $file.FullName -Raw|ConvertFrom-Json -ErrorAction Stop
            if($r.version -ne 1 -or $r.repository -ine $Repository -or $r.signature -cne $Signature -or $r.environment -cne $Environment -or
                $r.id -cnotmatch '^[a-f0-9]{64}$' -or $file.BaseName -cne $r.id){continue}
            $check=New-KnowledgeRecord $r.repository $r.signature $r.environment $r.sourceCommit ([int]$r.sourceIssue) $r.kind $r.context @($r.paths) $r.approach $r.outcome $r.alternative
            if($check.id -cne $r.id -or $r.scope -cne $check.scope){continue}
            if($r.scope -ceq 'code'){
                if(!$r.paths.Count -and $r.sourceCommit -cne $Head){continue}
                $valid=$true
                foreach($item in @($r.paths)){
                    if(!$ResolveBlob -or (& $ResolveBlob $item.path) -cne $item.blob){$valid=$false;break}
                }
                if(!$valid){
                    $stale=Join-Path (Join-Path (Join-Path $Root 'stale') $r.id) "$Head.json"
                    Write-KnowledgeJsonOnce $stale @{id=$r.id;head=$Head;reason='dependency-changed'}
                    continue
                }
            }
            $usefulness=Get-KnowledgeUsefulness $Root $r.id
            if(!$usefulness.disabled){[pscustomobject]@{record=$r;score=$usefulness.rankScore}}
        } catch {}
    })
    @($candidates|Sort-Object -Property @{Expression='score';Descending=$true},@{Expression={$_.record.createdAt};Descending=$true}|Select-Object -First 5|ForEach-Object {$_.record})
}
function New-KnowledgeTrial([string]$Root,[string]$Repository,[string]$Signature,[string]$Environment,[string]$Head,[int]$Issue,[string]$RunId,[string]$Mode,[scriptblock]$ResolveBlob) {
    if(!$Signature -or $Mode -cnotin 'observe','retrieve'){return}
    $lookup=[Diagnostics.Stopwatch]::StartNew()
    $returned=@(Find-KnowledgeRecords $Root $Repository $Signature $Environment $Head $ResolveBlob)
    $loaded=@(if($Mode -ceq 'retrieve'){$returned|Select-Object -First 3})
    $hints=''
    while($loaded.Count){
        $hints=ConvertTo-Json -InputObject @($loaded|ForEach-Object {@{id=$_.id;kind=$_.kind;context=$_.context;approach=$_.approach;outcome=$_.outcome;alternative=$_.alternative;sourceCommit=$_.sourceCommit;paths=$_.paths}}) -Depth 6 -Compress
        if($hints.Length -le 2500){break}
        $loaded=@($loaded|Select-Object -First ($loaded.Count-1));$hints=''
    }
    $lookup.Stop()
    [pscustomobject]@{root=$Root;repository=$Repository;signature=$Signature;environment=$Environment;head=$Head;issue=$Issue;id=(Get-KnowledgeHash "$RunId|$Repository|$Head|$Signature");mode=$Mode;deliveryConfirmed=$false;runId=(Split-Path $RunId -Leaf);recoveryQueued=$false;handoffCommentId=0;returned=@($returned|ForEach-Object {$_.id});loaded=@($loaded|ForEach-Object {$_.id});hints=$hints;estimatedContextTokens=[int][Math]::Ceiling($hints.Length/4.0);lookupMs=$lookup.ElapsedMilliseconds;timer=[Diagnostics.Stopwatch]::StartNew()}
}
function Read-KnowledgeFeedback([string[]]$Lines,[string[]]$Loaded) {
    $markers=@($Lines|Where-Object {$_.TrimStart() -match '^KNOWLEDGE_FEEDBACK_JSON'})
    $body=@($Lines|Where-Object {$_.TrimStart() -notmatch '^KNOWLEDGE_FEEDBACK_JSON'})
    $feedback=@()
    if($markers.Count -eq 1 -and $markers[0] -cmatch '^KNOWLEDGE_FEEDBACK_JSON: (.{1,1500})$'){
        try {
            $parsed=$Matches[1]|ConvertFrom-Json -NoEnumerate -ErrorAction Stop
            if($parsed -isnot [array] -or $parsed.Count -gt 3){throw 'Invalid feedback array'}
            $seen=@{}
            $feedback=@(foreach($f in $parsed){
                if(@($f.PSObject.Properties).Count -ne 3 -or $f.id -cnotin $Loaded -or $seen.ContainsKey($f.id) -or
                    $f.used -isnot [bool] -or $f.effect -cnotin 'helped','no-effect','harmful','unknown','unused' -or
                    (!$f.used -and $f.effect -cnotin 'unused','unknown') -or ($f.used -and $f.effect -ceq 'unused')){throw 'Invalid feedback'}
                $seen[$f.id]=$true
                [pscustomobject]@{id=$f.id;used=$f.used;effect=$f.effect}
            })
        } catch {$feedback=@()}
    }
    [pscustomobject]@{lines=$body;feedback=$feedback}
}
function Get-KnowledgeUsage([string]$AgentOutputFile) {
    if(!$AgentOutputFile){return $null}
    $path="$AgentOutputFile.jsonl"
    if(!(Test-Path -LiteralPath $path)){return $null}
    $totals=@{input=0L;cached=0L;output=0L;turns=0;complete=$true}
    if((Get-Item -LiteralPath $path).Length -gt 134217728){return $null}
    $jsonOptions=[System.Text.Json.JsonDocumentOptions]@{MaxDepth=1024}
    $outstandingTurns=0
    foreach($line in [IO.File]::ReadLines($path)){
        if([string]::IsNullOrWhiteSpace($line)){continue}
        $document=$null
        try {
            $document=[System.Text.Json.JsonDocument]::Parse($line,$jsonOptions)
            $event=$document.RootElement
            # Item diagnostics and command output can contain their own error
            # and turn-like fields. Only the model event envelope is evidence.
            # JsonDocument selects the last matching property. An ambiguous
            # measurement envelope must never conceal failure or add usage.
            if(@($event.EnumerateObject()|Where-Object {$_.Name -ceq 'type'}).Count -ne 1){$totals.complete=$false;continue}
            $type=$event.GetProperty('type').GetString()
            if($null -eq $type){$totals.complete=$false;continue}
            switch -CaseSensitive ($type){
                'turn.started' {$outstandingTurns++}
                'turn.failed' {$totals.complete=$false}
                'error' {$totals.complete=$false}
                'turn.completed' {
                    # Completion-only captures can supply usage but cannot
                    # satisfy a start that appears later in the capture.
                    if($outstandingTurns -gt 0){$outstandingTurns--}
                    if(@($event.EnumerateObject()|Where-Object {$_.Name -ceq 'usage'}).Count -ne 1){$totals.complete=$false;continue}
                    $usage=$event.GetProperty('usage')
                    $names=@($usage.EnumerateObject()|ForEach-Object Name)
                    if(@('input_tokens','cached_input_tokens','output_tokens'|Where-Object {$name=$_;@($names|Where-Object {$_ -ceq $name}).Count -ne 1}).Count){$totals.complete=$false;continue}
                    $inputCount=$usage.GetProperty('input_tokens').GetInt64()
                    $cachedCount=$usage.GetProperty('cached_input_tokens').GetInt64()
                    $outputCount=$usage.GetProperty('output_tokens').GetInt64()
                    if($inputCount -lt 0 -or $cachedCount -lt 0 -or $outputCount -lt 0 -or
                        $cachedCount -gt $inputCount -or $inputCount -gt [long]::MaxValue-$totals.input -or
                        $cachedCount -gt [long]::MaxValue-$totals.cached -or $outputCount -gt [long]::MaxValue-$totals.output){$totals.complete=$false;continue}
                    $totals.input += $inputCount;$totals.cached += $cachedCount;$totals.output += $outputCount;$totals.turns++
                }
            }
        } catch {$totals.complete=$false}
        finally {if($null -ne $document){$document.Dispose()}}
    }
    if($outstandingTurns -gt 0 -or (Test-Path -LiteralPath "$path.incomplete")){$totals.complete=$false}
    if($totals.turns){$totals.uncached=$totals.input-$totals.cached;return $totals}
    return $null
}
function Complete-KnowledgeTrial($Trial,$Feedback,[string]$Verdict,[string]$OutputFile,$ReviewDiscovery=$null) {
    if(!$Trial){return}
    $Trial.timer.Stop()
    $events=@(foreach($id in $Trial.returned){
        $selected=$id -cin $Trial.loaded
        $loaded=$selected -and $Trial.deliveryConfirmed
        $match=@(if($loaded){$Feedback|Where-Object id -ceq $id})
        $event=[pscustomobject]@{id=$id;returned=$true;selected=$selected;loaded=$loaded;used=if($match.Count -eq 1){$match[0].used}else{$null};effect=if($match.Count -eq 1){$match[0].effect}else{'unknown'};createdAt=[datetime]::UtcNow.ToString('o')}
        Write-KnowledgeJsonOnce (Join-Path (Join-Path (Join-Path $Trial.root 'feedback') $id) "$($Trial.id).json") $event
        $event
    })
    $record=@{version=1;trial=$Trial.id;repo=$Trial.repository;signature=$Trial.signature;environment=$Trial.environment;head=$Trial.head;issue=$Trial.issue;mode=$Trial.mode;deliveryConfirmed=$Trial.deliveryConfirmed;runId=$Trial.runId;recoveryQueued=$Trial.recoveryQueued;handoffCommentId=$Trial.handoffCommentId;records=$events;estimatedContextTokens=$Trial.estimatedContextTokens;actualModelUsage=Get-KnowledgeUsage $OutputFile;elapsedMs=$Trial.timer.ElapsedMilliseconds;lookupMs=$Trial.lookupMs;triageVerdict=$Verdict;verifiedRecovery='unknown';createdAt=[datetime]::UtcNow.ToString('o')}
    if($Trial.PSObject.Properties['phase']){
        $record['phase']=$Trial.phase;$record['base']=$Trial.base;$record['pr']=$Trial.pr
        $record['contextBytes']=$Trial.contextBytes
        if($Trial.phase -ceq 'review' -and $Trial.PSObject.Properties['reviewBriefDelivered'] -and $Trial.reviewBriefDelivered -is [bool]){
            $record['reviewBriefDelivered']=($Trial.deliveryConfirmed -eq $true -and $Trial.reviewBriefDelivered)
        }
    }
    if($ReviewDiscovery -and $Trial.deliveryConfirmed){$record['reviewDiscovery']=$ReviewDiscovery}
    Write-KnowledgeJsonOnce (Join-Path (Join-Path $Trial.root 'trials') "$($Trial.id).json") $record
}


function Read-KnowledgeObservations([string[]]$Lines,$Trial,[scriptblock]$ResolveBlob) {
    $markers=@($Lines|Where-Object {$_.TrimStart() -match '^KNOWLEDGE_OBSERVATIONS_JSON'})
    $body=@($Lines|Where-Object {$_.TrimStart() -notmatch '^KNOWLEDGE_OBSERVATIONS_JSON'})
    $records=@()
    if($Trial -and $markers.Count -eq 1 -and $markers[0] -cmatch '^KNOWLEDGE_OBSERVATIONS_JSON: (.{1,3000})$'){
        try {
            $parsed=$Matches[1]|ConvertFrom-Json -NoEnumerate -ErrorAction Stop
            if($parsed -isnot [array] -or $parsed.Count -gt 2){throw 'Invalid observations'}
            $records=@(foreach($item in $parsed){
                if(@($item.PSObject.Properties).Count -ne 6 -or $item.kind -cnotin 'observation','failed-attempt' -or
                    $item.paths -isnot [array] -or $item.paths.Count -lt 1 -or $item.paths.Count -gt 3 -or
                    @($item.context,$item.approach,$item.outcome,$item.alternative|Where-Object {$_ -isnot [string]}).Count){throw 'Invalid observation shape'}
                $paths=@(foreach($path in $item.paths){
                    if($path -isnot [string] -or $path -notmatch '^[A-Za-z0-9_. /-]{1,160}$' -or $path.StartsWith('/') -or $path -match '(^|/)\.{1,2}(/|$)' -or $path -match '(^|/)\.git(/|$)'){throw 'Invalid evidence path'}
                    $blob=& $ResolveBlob $path
                    if($blob -cnotmatch '^[a-f0-9]{40,64}$'){throw 'Evidence does not exist on candidate'}
                    @{path=$path;blob=$blob}
                })
                New-KnowledgeRecord $Trial.repository $Trial.signature $Trial.environment $Trial.head $Trial.issue $item.kind $item.context $paths $item.approach ("Agent reported "+$item.outcome) $item.alternative
            })
        } catch {$records=@()}
    }
    [pscustomobject]@{lines=$body;records=$records}
}
function Get-KnowledgeFailureContext([string]$Signature) {
    switch -CaseSensitive ($Signature){
        'NU1900' {'NuGet vulnerability information could not be retrieved.'}
        'NU1301' {'NuGet package source could not be reached.'}
        'NAMED_PIPE_ACCESS' {'A named pipe was denied in the observed environment.'}
        'PACKAGE_RESTORE_ACCESS' {'Package restore or dependency access failed.'}
        'SANDBOX_LAUNCH' {'Sandbox or process launch failed in this environment.'}
        'CONTEXT_WINDOW' {'Model context window was exceeded.'}
        default {'Known operation failure was observed.'}
    }
}


function Get-KnowledgeSum($Items,[string]$Property) {
    $sum=0L
    foreach($item in @($Items)){if($item -and $item.PSObject.Properties[$Property] -and $null -ne $item.$Property){$sum+=[long]$item.$Property}}
    return $sum
}
# Read durable invocation receipts separately from per-trial context feedback.
# No raw agent logs, prompt text or unverified token estimates are used here.
function Read-KnowledgeInvocations([string]$Root) {
    $folder=Join-Path $Root 'phase-invocations'
    if(!(Test-Path -LiteralPath $folder)){return}
    foreach($file in Get-ChildItem -LiteralPath $folder -File -Filter '*.json'){
        try{
            if($file.Length -gt 4096 -or $file.BaseName -cnotmatch '^[a-f0-9]{64}$'){continue}
            $r=Get-Content -LiteralPath $file.FullName -Raw|ConvertFrom-Json -ErrorAction Stop
            if($r.version -ne 1 -or $r.id -cne $file.BaseName -or $r.trial -cnotmatch '^[a-f0-9]{64}$' -or
                $r.repo -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -or $r.phase -cnotin 'implementation','review' -or
                $r.role -cnotin 'implementation','independent-review','preliminary-review' -or
                $r.mode -cnotin 'record','observe','retrieve' -or $r.state -cnotin 'started','returned','failed','paused','cancelled' -or
                $r.provider -cnotin 'Codex','Ollama','unknown' -or $r.model -cnotmatch '^[A-Za-z0-9_.:/-]{1,100}$' -or
                $r.issue -le 0 -or $r.pr -lt 0 -or $r.head -cnotmatch '^[a-f0-9]{40,64}$' -or $r.base -cnotmatch '^[a-f0-9]{40,64}$' -or
                ($null -ne $r.launched -and $r.launched -isnot [bool]) -or $r.usageComplete -isnot [bool]){continue}
            if($null -ne $r.usage){
                if(@($r.usage.input,$r.usage.cached,$r.usage.output,$r.usage.turns|Where-Object {$_ -notmatch '^[0-9]+$'}).Count -or
                    $r.usage.cached -gt $r.usage.input -or $r.usage.turns -le 0){continue}
            }
            $r
        }catch{}
    }
}
function Get-InvocationUsageSummary($Invocations) {
    $items=@($Invocations|Where-Object {$_})
    # Pre-launch pauses are not billable. Unknown launch/usage remains unknown.
    $possible=@($items|Where-Object {$_.launched -ne $false})
    $samples=@($possible|Where-Object {$null -ne $_.usage})
    $usage=@($samples|ForEach-Object {$_.usage})
    $input=Get-KnowledgeSum $usage input
    $cached=Get-KnowledgeSum $usage cached
    [pscustomobject]@{
        invocations=$items.Count;confirmedLaunched=@($items|Where-Object {$_.launched -eq $true}).Count
        notLaunched=$items.Count-$possible.Count;usageSamples=$samples.Count
        missingUsage=$possible.Count-$samples.Count;partialUsage=@($samples|Where-Object {!$_.usageComplete}).Count
        input=$input;cached=$cached;uncached=$input-$cached;output=(Get-KnowledgeSum $usage output)
    }
}
# Explicit baseline comparison: cohorts remain separate and matched by
# environment/model/role/issue or, for end-to-end totals, issue and model.
function Get-KnowledgeInvocationReport([string]$Root,[switch]$TotalsByIssue) {
    $items=@(Read-KnowledgeInvocations $Root)
    $fields=@('repo','issue','environment','provider','model','mode')
    if(!$TotalsByIssue){$fields+=@('phase','role')}
    foreach($group in @($items|Group-Object -Property $fields)){
        $first=$group.Group[0];$metrics=Get-InvocationUsageSummary $group.Group
        [pscustomobject]@{
            repo=$first.repo;issue=$first.issue;environment=$first.environment;provider=$first.provider;model=$first.model;mode=$first.mode
            phase=if(!$TotalsByIssue){$first.phase}else{'all'};role=if(!$TotalsByIssue){$first.role}else{'all'}
            prs=@($group.Group.pr|Sort-Object -Unique);metrics=$metrics
        }
    }
}
function Get-KnowledgeBaselineComparison([string]$Root) {
    $rows=@(Get-KnowledgeInvocationReport $Root)
    foreach($group in @($rows|Group-Object -Property repo,issue,environment,provider,model,phase,role)){
        $baseline=@($group.Group|Where-Object mode -in 'record','observe')
        $retrieve=@($group.Group|Where-Object mode -eq 'retrieve')
        foreach($control in $baseline){foreach($candidate in $retrieve){
            [pscustomobject]@{repo=$control.repo;issue=$control.issue;environment=$control.environment;provider=$control.provider;model=$control.model;phase=$control.phase;role=$control.role
                baselineMode=$control.mode;baseline=$control.metrics;retrieve=$candidate.metrics
                comparableCompleteSamples=($control.model -cne 'unknown' -and $control.provider -cne 'unknown' -and $control.metrics.usageSamples -gt 0 -and $candidate.metrics.usageSamples -gt 0 -and
                    !$control.metrics.missingUsage -and !$candidate.metrics.missingUsage -and !$control.metrics.partialUsage -and !$candidate.metrics.partialUsage)
                interpretation='Descriptive usage only; task and candidate equivalence not established.'
            }
        }}
    }
}

function Get-KnowledgePilotReport([string]$Root,[string]$RunsRoot,[switch]$ByIssue) {
    $folder=Join-Path $Root 'trials'
    $invocations=@(Read-KnowledgeInvocations $Root)
    if(!(Test-Path -LiteralPath $folder) -and !$invocations.Count){return}
    $trials=@(foreach($file in @(if(Test-Path -LiteralPath $folder){Get-ChildItem -LiteralPath $folder -File -Filter '*.json'})){
        try{if($file.Length -le 16384){$r=Get-Content -LiteralPath $file.FullName -Raw|ConvertFrom-Json -ErrorAction Stop;if($r.version -eq 1){$r}}}catch{}
    })
    # A crash or early return may have invocation receipts but no completed contextual trial.
    $known=@($trials|ForEach-Object {$_.trial})
    foreach($group in @($invocations|Group-Object trial)){
        if($group.Name -cin $known){continue}
        $first=$group.Group[0]
        $trials+=@([pscustomobject]@{version=1;trial=$first.trial;repo=$first.repo;signature=$first.signature;environment=$first.environment;head=$first.head;issue=$first.issue;pr=$first.pr;phase=$first.phase;mode=$first.mode;records=@();actualModelUsage=$null;triageVerdict='unknown';contextMeasured=$false;estimatedContextTokens=0;contextBytes=0;elapsedMs=0;lookupMs=0;createdAt=$first.createdAt})
    }
    $groupFields=@('repo','signature','environment','mode','phase')
    if($ByIssue){$groupFields+=@('issue','pr')}
    foreach($group in @($trials|Group-Object -Property $groupFields)){
        $items=@($group.Group)
        $records=@($items|ForEach-Object {@($_.records)}|Where-Object {$_})
        $groupInvocations=@($invocations|Where-Object {$_.trial -cin @($items.trial)})
        $invokedTrials=@($groupInvocations|ForEach-Object {$_.trial})
        $measured=Get-InvocationUsageSummary $groupInvocations
        # Legacy trial-only records predate per-invocation accounting; never double count.
        $legacy=@($items|Where-Object {$_.trial -cnotin $invokedTrials})
        $usage=@($legacy|Where-Object {$_.actualModelUsage})
        $actualInput=(Get-KnowledgeSum @($usage|ForEach-Object {$_.actualModelUsage}) input)+$measured.input
        $actualCached=(Get-KnowledgeSum @($usage|ForEach-Object {$_.actualModelUsage}) cached)+$measured.cached
        $reviewInvocations=@($groupInvocations|Where-Object {$_.role -ceq 'independent-review' -and $_.launched -eq $true})
        $recoveries=@($items|ForEach-Object {Get-KnowledgeRecoveryEvidence $_ $RunsRoot}|Where-Object {$_})
        $repairAttempts=@($recoveries|ForEach-Object {@($_.attempts)}|Where-Object {$_})
        $repairUsage=@($repairAttempts|Where-Object {$null -ne $_.input_tokens -and $null -ne $_.cached_input_tokens -and $null -ne $_.output_tokens})
        $reviewPopulation=@(if($items[0].PSObject.Properties['phase'] -and $items[0].phase -ceq 'review'){
            $reviewIds=@($legacy|ForEach-Object {$_.trial})+@($reviewInvocations|ForEach-Object {$_.trial})
            $items|Where-Object {$_.trial -cin $reviewIds}
        })
        $discovery=@($reviewPopulation|Where-Object {$_.PSObject.Properties['reviewDiscovery'] -and $_.reviewDiscovery}|ForEach-Object {$_.reviewDiscovery})
        $reviewCount=$reviewPopulation.Count
        # Delivery evidence is dispatcher-owned and independent of whether the
        # model returned a usable discovery marker. Older rows may lack it.
        $delivery=@(foreach($review in $reviewPopulation){
            if($review.PSObject.Properties['reviewBriefDelivered'] -and $review.reviewBriefDelivered -is [bool]){
                $review.reviewBriefDelivered
            }elseif($review.PSObject.Properties['reviewDiscovery'] -and $review.reviewDiscovery -and
                $review.reviewDiscovery.PSObject.Properties['briefAvailable'] -and $review.reviewDiscovery.briefAvailable -is [bool]){
                $review.reviewDiscovery.briefAvailable
            }
        })
        [pscustomobject]@{
            repo=$items[0].repo;signature=$items[0].signature;environment=$items[0].environment;mode=$items[0].mode;phase=if($items[0].PSObject.Properties['phase']){$items[0].phase}else{'error-triage'}
            issue=if($ByIssue){$items[0].issue}else{$null}
            pr=if($ByIssue -and $items[0].PSObject.Properties['pr']){$items[0].pr}else{$null}
            reviewRounds=$reviewCount
            trials=$items.Count;misses=@($items|Where-Object {!$_.records.Count}).Count
            returned=$records.Count;selected=@($records|Where-Object {$_.PSObject.Properties['selected'] -and $_.selected}).Count;loaded=@($records|Where-Object loaded).Count
            used=@($records|Where-Object {$_.used -eq $true}).Count
            explicitlyUnused=@($records|Where-Object {$_.used -eq $false}).Count
            helped=@($records|Where-Object effect -eq 'helped').Count
            neutral=@($records|Where-Object effect -eq 'no-effect').Count
            harmed=@($records|Where-Object effect -eq 'harmful').Count
            unknown=@($records|Where-Object effect -eq 'unknown').Count
            estimatedContextTokens=Get-KnowledgeSum $items estimatedContextTokens
            contextBytes=Get-KnowledgeSum $items contextBytes
            deliveryConfirmed=@($items|Where-Object {$_.PSObject.Properties['deliveryConfirmed'] -and $_.deliveryConfirmed}).Count
            actualUsageSamples=$usage.Count+$measured.usageSamples
            invocationAttempts=$measured.invocations
            missingUsageSamples=$legacy.Count-$usage.Count+$measured.missingUsage
            partialUsageSamples=$measured.partialUsage
            modelIdentities=@($groupInvocations|ForEach-Object {"$($_.provider)/$($_.model)"}|Sort-Object -Unique)
            actualInputTokens=$actualInput
            actualCachedTokens=$actualCached
            actualUncachedTokens=$actualInput-$actualCached
            actualOutputTokens=(Get-KnowledgeSum @($usage|ForEach-Object {$_.actualModelUsage}) output)+$measured.output
            reviewDiscoverySamples=$discovery.Count
            reviewDiscoveryMissing=$reviewCount-$discovery.Count
            reviewsWithBrief=@($delivery|Where-Object {$_ -eq $true}).Count
            reviewBriefDeliveryUnknown=$reviewCount-$delivery.Count
            reviewZeroNewFindings=@($discovery|Where-Object {$_.newTotal -eq 0 -and ($_.PSObject.Properties['reportedOmitted'] -and $null -ne $_.reportedOmitted -and $_.reportedOmitted -eq 0) -and (!$_.PSObject.Properties['uncertainNew'] -or !$_.uncertainNew)}).Count
            reviewFindingsFromBrief=Get-KnowledgeSum $discovery briefOnly
            reviewFindingsIndependentAdditional=Get-KnowledgeSum $discovery independentOnly
            reviewFindingsBoth=Get-KnowledgeSum $discovery both
            reviewFindingsUnknown=Get-KnowledgeSum $discovery unknown
            reviewNewFindings=Get-KnowledgeSum $discovery newTotal
            reviewBlockingFindings=Get-KnowledgeSum $discovery blocking
            reviewFindingCapReached=@($discovery|Where-Object capReached).Count
            reviewFindingOmissionSamples=@($discovery|Where-Object {$_.PSObject.Properties['reportedOmitted'] -and $null -ne $_.reportedOmitted}).Count
            reviewFindingsReportedOmitted=Get-KnowledgeSum $discovery reportedOmitted
            reviewFindingRetentionOverflow=Get-KnowledgeSum $discovery retentionOverflow
            reviewDiscoveryHistoryOverflow=@($discovery|Where-Object {$_.PSObject.Properties['identityOverflow'] -and $_.identityOverflow}).Count
            reviewDiscoveryUncertainNew=Get-KnowledgeSum $discovery uncertainNew
            elapsedMs=Get-KnowledgeSum $items elapsedMs
            lookupMs=Get-KnowledgeSum $items lookupMs
            repairProposed=@($items|Where-Object triageVerdict -eq 'REPAIR').Count
            humanReview=@($items|Where-Object triageVerdict -eq 'HUMAN_REVIEW').Count
            repairQueued=@($items|Where-Object {$_.PSObject.Properties['recoveryQueued'] -and $_.recoveryQueued}).Count
            repairHandoffCompleted=@($recoveries|Where-Object state -eq 'done').Count
            repairHandoffBlocked=@($recoveries|Where-Object state -eq 'blocked').Count
            recoveryUnknown=$items.Count-$recoveries.Count
            repairAttempts=$repairAttempts.Count
            repairUsageSamples=$repairUsage.Count
            repairInputTokens=Get-KnowledgeSum $repairUsage input_tokens
            repairCachedTokens=Get-KnowledgeSum $repairUsage cached_input_tokens
            repairOutputTokens=Get-KnowledgeSum $repairUsage output_tokens
        }
    }
}


# Reporting only: correlate actual local trusted-dispatcher handoff responses
# and existing implementation attempt metrics. Do not read raw agent output or
# infer recovery from a model verdict. A completed handoff is not a merged PR.
function Get-KnowledgeRecoveryEvidence($Trial,[string]$RunsRoot) {
    if(!$RunsRoot -or !(Test-Path -LiteralPath $RunsRoot) -or !$Trial.PSObject.Properties['handoffCommentId'] -or
        $Trial.handoffCommentId -notmatch '^[1-9][0-9]*\z' -or $Trial.repo -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -or
        $Trial.issue -notmatch '^[1-9][0-9]*\z' -or $Trial.head -cnotmatch '^(?:[a-f0-9]{40}|[a-f0-9]{64})\z'){return}
    $key=$Trial.repo.ToLowerInvariant().Replace('/','!')+'!'+$Trial.issue
    $id=[string]$Trial.handoffCommentId
    $found=@(foreach($parent in @(Get-ChildItem -LiteralPath $RunsRoot -Directory|Sort-Object LastWriteTime -Descending|Select-Object -First 500)){
        if($parent.LastWriteTimeUtc -lt ([datetimeoffset]$Trial.createdAt).UtcDateTime){continue}
        foreach($run in @(Get-ChildItem -LiteralPath $parent.FullName -Directory -Filter "$key-*")){
            if(!(Test-Path -LiteralPath (Join-Path $run.FullName "handoff-$id-done.json")) -and !(Test-Path -LiteralPath (Join-Path $run.FullName "handoff-$id-blocked.json"))){continue}
            $log=Join-Path $run.FullName 'run.log'
            if(!(Test-Path -LiteralPath $log)){continue}
            $outcome='';$attempts=@()
            foreach($line in [IO.File]::ReadLines($log)){
                if($line.StartsWith('Implementation attempt ')){
                    try{$attempts+=($line.Substring('Implementation attempt '.Length)|ConvertFrom-Json -ErrorAction Stop)}catch{}
                } elseif($line.StartsWith('{') -and $line -match ('"id"\s*:\s*'+[regex]::Escape($id)+'(?:[,}])')){
                    try {
                        $response=$line|ConvertFrom-Json -ErrorAction Stop
                        if([string]$response.id -cne $id -or !$response.login -or $response.body -isnot [string]){continue}
                        $header=($response.body -split '\r?\n',2)[0]
                        if($header -cmatch '^<!-- issuepilot-handoff:v1 target=local-implementation kind=error-repair issue=(\d+) sha=([a-f0-9]{40,64}) pr=\d+ round=1 state=(done|blocked) -->$' -and
                            [int]$Matches[1] -eq $Trial.issue -and $Matches[2] -ceq $Trial.head){$outcome=$Matches[3]}
                    } catch {}
                }
            }
            if($outcome){[pscustomobject]@{state=$outcome;attempts=$attempts;checkedAt=$run.LastWriteTimeUtc}}
        }
    })
    $found|Sort-Object checkedAt -Descending|Select-Object -First 1
}

# Trusted dispatcher support for PR-label-driven, additive CI selection.
. "$PSScriptRoot/ci-plan.ps1"

function Read-CiGroupRequest([string]$Text) {
    $markers=@($Text -split '\r?\n' | Where-Object {$_.TrimStart() -match '^CI_GROUPS_JSON'})
    if (!$markers.Count) {return}
    if ($markers.Count -ne 1 -or $markers[0] -cnotmatch '^CI_GROUPS_JSON: (.{1,256})$') {throw 'Malformed CI group proposal'}
    $payload=$Matches[1]
    $doc=[System.Text.Json.JsonDocument]::Parse($payload)
    try {
        $value=$doc.RootElement
        if ($value.ValueKind -ne 'Array' -or $value.GetArrayLength() -lt 1 -or $value.GetArrayLength() -gt 5) {throw 'Invalid CI group proposal'}
        $valid=@(Get-CiRegressionGroups)+@('full-regression','targeted')
        $groups=@(foreach($entry in $value.EnumerateArray()){
            if ($entry.ValueKind -ne 'String' -or $entry.GetString() -cnotin $valid) {throw 'Invalid CI group'}
            $entry.GetString()
        })
        if (@($groups|Sort-Object -Unique).Count -ne $groups.Count) {throw 'Duplicate CI group'}
        return $groups
    } finally {$doc.Dispose()}
}

function Get-CiSelectionFreshness([string]$Repository,[int]$Number,[string]$Head,[string[]]$CurrentLabels,[string[]]$CheckNames) {
    Assert-Repository $Repository
    if ($Number -le 0 -or $Head -cnotmatch '^[a-f0-9]{40}\z') {return 'unverified'}
    try {
        $raw=Invoke-Checked gh @('api',"repos/$Repository/issues/$Number/events?per_page=100",'--paginate','--jq','.[]|select(.event=="labeled" or .event=="unlabeled")|{event,label:.label.name,created_at}')
        $events=@(foreach($line in ($raw -split '\r?\n')) {
            if($line){$e=$line|ConvertFrom-Json -ErrorAction Stop;if($e.label -clike 'ci:*'){$e}}
        })
        $labels=@(Get-CiRequestedLabels $CurrentLabels)
        $all=@(Get-CiRegressionGroups)
        $groups=if (!$labels.Count -or 'ci:full-regression' -cin $labels) {$all}
            else {@($all|Where-Object {"ci:$_" -cin $labels})}
        $expected=@('Plan CI','build')+@($groups|ForEach-Object {"Regression ($_)"})
        if (@($expected|Where-Object {$_ -cnotin $CheckNames}).Count) {return 'pending'}
        if(!$events.Count){if($labels.Count){return 'unverified'};return 'passed'}
        $after=($events|ForEach-Object {[datetimeoffset]$_.created_at}|Sort-Object -Descending|Select-Object -First 1)
        $raw=Invoke-Checked gh @('api',"repos/$Repository/commits/$Head/check-runs?filter=latest&per_page=100",'--paginate','--jq','.check_runs[]|{name,head_sha,status,conclusion,started_at,app:.app.slug}')
        $runs=@(foreach($line in ($raw -split '\r?\n')){if($line){$line|ConvertFrom-Json -ErrorAction Stop}})
        foreach($name in $expected){
            $matching=@($runs|Where-Object {$_.name -ceq $name -and $_.head_sha -ceq $Head -and $_.app -ceq 'github-actions' -and
                $_.status -ceq 'completed' -and $_.conclusion -ceq 'success' -and $_.started_at -and [datetimeoffset]$_.started_at -ge $after})
            if(!$matching.Count){return 'pending'}
        }
        return 'passed'
    } catch {return 'unverified'}
}


function ConvertTo-CiLabels([string[]]$Groups) {
    $valid=@(Get-CiRegressionGroups)+@('full-regression','targeted')
    if (@($Groups|Where-Object {$_ -cnotin $valid}).Count) {throw 'Invalid CI group'}
    if(!$Groups.Count){return}
    if ('full-regression' -cin $Groups) {return 'ci:full-regression'}
    @('ci:targeted')+@($Groups|Where-Object {$_ -cne 'targeted'}|ForEach-Object {"ci:$_"})
}
function Ensure-CiLabels([string]$Repository,[string[]]$Names) {
    Assert-Repository $Repository
    $allowed=@('ci:targeted','ci:full-regression')+@(Get-CiRegressionGroups|ForEach-Object {"ci:$_"})
    if(@($Names|Where-Object {$_ -cnotin $allowed}).Count){throw 'Invalid CI label'}
    $raw=Invoke-Checked gh @('api',"repos/$Repository/labels?per_page=100",'--paginate','--jq','.[].name')
    $existing=@($raw -split '\r?\n')
    foreach($name in @($Names|Sort-Object -Unique)){
        if($name -cnotin $existing){$null=Invoke-Checked gh @('label','create',$name,'-R',$Repository,'--color','5319e7')}
    }
}

function Request-CiExpansion([string[]]$Groups,[string]$Sha,[string]$BaseSha) {
    # Called by the trusted review coordinator, not by a model.
    if ($repo -cne 'xania/IssuePilot' -or !$Groups.Count) {return}
    $current=Get-HybridPR
    if(!(Test-HybridPR $current $Sha $BaseSha)){throw 'PR changed before CI expansion'}
    $existing=@($current.labels | ForEach-Object {$_.name})
    $ciLabels=@(Get-CiRequestedLabels $existing)
    # No CI request means full regression. A reviewer must never narrow it
    # by adding a targeted label; full already includes every proposed group.
    if(!$ciLabels.Count -or 'ci:full-regression' -cin $ciLabels){return}
    $requested=@(ConvertTo-CiLabels $Groups | Where-Object {$_ -cne 'ci:targeted'})
    $additional=@($requested|Where-Object {$_ -cnotin $existing})
    if(!$additional.Count){return}
    Ensure-CiLabels $repo $additional
    if(!(Test-HybridPR (Get-HybridPR) $Sha $BaseSha)){throw 'PR changed before label update'}
    # Persist the request before mutation. A crash cannot make the old
    # successful narrow run satisfy the newly requested coverage.
    $record=@{pr=$current.number;sha=$Sha;base=$BaseSha;labels=$additional;requestedAt=[datetime]::UtcNow.ToString('o');phase='awaiting-rerun'}
    Write-HybridRecord 'ci-expansion' $record
    $null=Invoke-Checked gh (@('pr','edit',$current.url)+@($additional|ForEach-Object {'--add-label';$_}))
    $fresh=Get-HybridPR
    if(!(Test-HybridPR $fresh $Sha $BaseSha) -or @($additional|Where-Object {$_ -cnotin @($fresh.labels | ForEach-Object {$_.name})}).Count){throw 'CI expansion labels not confirmed'}
}

function Advance-CiExpansion($Record,$Current,[string]$Sha,[string]$BaseSha) {
    if(!$Record -or $Record.sha -cne $Sha -or $Record.base -cne $BaseSha -or $Record.pr -ne $Current.number){return 'none'}
    if($Record.phase -ceq 'rerun-requested'){return 'requested'}
    if($Record.phase -cne 'awaiting-rerun' -or !(Test-HybridPR $Current $Sha $BaseSha) -or
        @($Record.labels|Where-Object {$_ -cnotin @($Current.labels | ForEach-Object {$_.name})}).Count){return 'unverified'}
    try {
        $raw=Invoke-Checked gh @('api',"repos/$repo/actions/workflows/ci.yml/runs?head_sha=$Sha&event=pull_request&per_page=50",
            '--jq','.workflow_runs[]|{id,head_sha,status,run_attempt,pulls:[.pull_requests[].number],created_at}')
        $runs=@(foreach($line in ($raw -split '\r?\n')){if($line){$line|ConvertFrom-Json -ErrorAction Stop}})
        $run=$runs|Where-Object {$_.head_sha -ceq $Sha -and $Current.number -in $_.pulls -and $_.id -match '^[1-9][0-9]*\z'}|Sort-Object created_at -Descending|Select-Object -First 1
        if(!$run -or $run.status -cne 'completed'){return 'pending'}
        if(!(Test-HybridPR (Get-HybridPR) $Sha $BaseSha)){return 'unverified'}
        # Record the exact run to avoid an automatic repeat if a response is lost.
        $Record.phase='rerun-requested'
        $Record|Add-Member -NotePropertyName runId -NotePropertyValue $run.id -Force
        Write-HybridRecord 'ci-expansion' $Record
        $null=Invoke-Checked gh @('run','rerun',[string]$run.id,'-R',$repo)
        return 'pending'
    } catch {return 'unverified'}
}

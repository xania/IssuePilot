$ErrorActionPreference = 'Stop'
$dir = $env:FIXTURE
function Get-Sample([int]$id) {
    $status = Get-Content "$dir/$id"
    @{state='open';repository_url='https://api.github.com/repos/fixture/project';number=$id;title="Job $id";body=$(if(Test-Path "$dir/missing-goal$id"){$null}else{"example"})
      created_at=([datetime]::new(2026,1,1).AddDays($id-1).ToString("yyyy-MM-ddTHH:mm:ss")+"Z");labels=@(@{name=$status});issue_dependencies_summary=@{blocked_by=[int]($id -eq 7)}}
}
function Read-FixturePR($Id) {
    $p=Get-Content "$dir/pr$Id" -Raw | ConvertFrom-Json
    if ($Id -in '15','17','32','33','45') {
        $head = & $env:REAL_GIT -C "$dir/remote" rev-parse "refs/heads/$($p.headRefName)"
        $p.headRefOid=$head
        $p | Add-Member -NotePropertyName baseRefOid -NotePropertyValue (& $env:REAL_GIT -C "$dir/remote" rev-parse "refs/heads/$($p.baseRefName)") -Force
        if (!$p.PSObject.Properties['isDraft']) { $p | Add-Member -NotePropertyName isDraft -NotePropertyValue $true }
        $p | Add-Member -NotePropertyName mergeable -NotePropertyValue 'MERGEABLE' -Force
        $p | Add-Member -NotePropertyName mergeStateStatus -NotePropertyValue 'CLEAN' -Force
        $p | Add-Member -NotePropertyName reviewDecision -NotePropertyValue 'APPROVED' -Force
        $p | ConvertTo-Json -Compress | Set-Content "$dir/pr$Id"
        & $env:REAL_GIT -C "$dir/remote" update-ref "refs/pull/$Id/head" $head
    }
    return $p
}
if ($args[0] -eq 'api') {
    if($args[1] -cmatch '^repos/fixture/project/commits/([a-f0-9]{40})/(check-runs|status)\?'){
        $sha=$Matches[1];$endpoint=$Matches[2]
        if($endpoint -eq 'check-runs'){@{name='tests';head_sha=$sha;status='completed';conclusion='success';id=456;details_url='https://github.com/fixture/project/actions/runs/123/job/456';suite=11;app=15368}|ConvertTo-Json -Compress}
        else {@{sha=$sha;statuses=@()}|ConvertTo-Json -Compress}
        exit 0
    }

    if ($args[1] -cmatch '^repos/fixture/project/compare/([a-f0-9]{40})\.\.\.([a-f0-9]{40})\?') {
        $base=$Matches[1]; $head=$Matches[2]
        $behind=[int](& $env:REAL_GIT -C "$dir/remote" rev-list --count "$head..$base")
        if ($LASTEXITCODE) { throw 'Missing comparison commit' }
        $status=if ($behind) { 'diverged' } else { 'ahead' }
        @{base_commit=@{sha=$base};status=$status;behind_by=$behind} | ConvertTo-Json -Compress
        exit 0
    }
    if ($args[1] -cmatch '^repos/fixture/project/git/ref/heads/(.+)$') {
        $ref="refs/heads/$($Matches[1])"
        $sha=& $env:REAL_GIT -C "$dir/remote" rev-parse --verify $ref
        if ($LASTEXITCODE) { throw 'Missing fixture branch' }
        @{ref=$ref;object=@{type='commit';sha=$sha}} | ConvertTo-Json -Compress
        exit 0
    }
    if ($args[1] -eq 'user') { 'fixture'; exit 0 }
    if ($args[1] -eq '--method' -and $args[2] -in 'POST','PATCH') {
        $body=(Get-Content -LiteralPath $args[5] -Raw|ConvertFrom-Json).body
        if ($args[2] -eq 'POST' -and $args[3] -match '/issues/(\d+)/comments$') {
            $issueId=[int]$Matches[1]
            $seqPath="$dir/handoff-sequence";$sequence=if(Test-Path $seqPath){[long](Get-Content $seqPath)+1}else{1L}
            $sequence|Set-Content $seqPath
            @{id=$sequence;issue=$issueId;body=$body;login='fixture'}|ConvertTo-Json -Compress|Set-Content "$dir/handoff-$sequence.json"
            $sequence; exit 0
        }
        if ($args[2] -eq 'PATCH' -and $args[3] -match '/issues/comments/(\d+)$') {
            $p="$dir/handoff-$($Matches[1]).json";$c=Get-Content $p -Raw|ConvertFrom-Json;$c.body=$body;$c|ConvertTo-Json -Compress|Set-Content $p
            $c|ConvertTo-Json -Compress;exit 0
        }
        throw 'Unexpected handoff write fixture'
    }
    if ($args[1] -match '/issues/comments/(\d+)$') { Get-Content "$dir/handoff-$($Matches[1]).json" -Raw;exit 0 }
    if ($args[1] -match '/issues/(\d+)/comments$') {
        $issueId=[int]$Matches[1]
        foreach($f in Get-ChildItem -LiteralPath $dir -File -Filter 'handoff-*.json'){ $c=Get-Content $f.FullName -Raw|ConvertFrom-Json;if($c.issue -eq $issueId){$c|ConvertTo-Json -Compress} }
        exit 0
    }
    if ($args[1] -eq '-X') {
        $ids=if($env:ISSUEPILOT_ERROR_TEST -eq '1' -and (Test-Path "$dir/18")){18,19,20}else{1..7}
        $items=@($ids | ForEach-Object {Get-Sample $_})
        ConvertTo-Json -InputObject @(@{total_count=$items.Count;incomplete_results=$false;items=$items}) -Depth 9 -Compress
    } elseif ($args[1] -match '/issues/(\d+)$') { Get-Sample $Matches[1] | ConvertTo-Json -Depth 6 -Compress }
    else { 'implement','in-progress','agent-review','human-review','technical-hold','error','changes-requested','agent-approved' }
} elseif ($args[0] -eq 'repo') { 'main' }
elseif ($args[0] -eq 'issue') {
    $id = $args[2]
    switch ($args[1]) {
        'view' { $item=Get-Sample $id; $item.closedByPullRequestsReferences=@()
            if (Test-Path "$dir/pr$id") {
                $pr = Get-Content "$dir/pr$id" -Raw | ConvertFrom-Json
                if ($pr.baseRefName -eq 'main' -and $pr.body -match "Closes #$id\b") {
                    $item.closedByPullRequestsReferences=@(@{url=$pr.url})
                }
            }
            $item | ConvertTo-Json -Depth 6 -Compress }
        'close' { 'closed' | Set-Content "$dir/$id" }
        'edit' { if ($args -contains '--add-label') { $args[[array]::IndexOf($args,'--add-label')+1] | Set-Content "$dir/$id" } }
        'comment' { 'comment' | Add-Content "$dir/comments$id"; 'ok' }
    }
} elseif ($args[0] -eq 'pr') {
    $id = $args[2] -replace '^(?:pr|https://github.com/fixture/project/pull/)',''
    if ($args[1] -eq 'checks') {
        if (!(Test-Path -LiteralPath "$dir/pr$id")) {throw 'Unexpected checks fixture'}
        if ($id -eq '33'){
            $status=Get-Content "$dir/checks33"
            if($status -eq 'pending'){
                if((Get-Content "$dir/33") -eq 'agent-approved'){'pending after approval'|Add-Content "$dir/pending33"}
                '[{"bucket":"pending","name":"tests","state":"IN_PROGRESS","workflow":"CI"}]'
                exit 8
            }
        }
        if ($args -contains '--required') { (Read-FixturePR $id).headRefOid | Add-Content "$dir/required$id" }
        '[{"bucket":"pass","name":"tests","state":"SUCCESS","workflow":"CI"}]'
    } elseif ($args[1] -eq 'comment' -and $id -eq '46') {
        'unexpected public review'|Add-Content "$dir/public-review46"
    } elseif ($args[1] -eq 'comment' -and $id -eq '45') {
        if($args -notcontains '--body'){throw 'Expected compact public review status only'}
        $body=$args[[array]::IndexOf($args,'--body')+1]
        if($body -match 'PHASE_FINDINGS_JSON|KNOWLEDGE_|Preserve fixture isolation|Fix private fixture contract'){throw 'Machine phase data leaked into GitHub comment'}
        $body|Add-Content "$dir/public-review45"
    } elseif ($args[1] -eq 'ready') {
        $p=Read-FixturePR $id; $p.isDraft=$false; $p|ConvertTo-Json -Compress|Set-Content "$dir/pr$id"
    } elseif ($args[1] -eq 'merge') {
        $p=Read-FixturePR $id
        if ($args -contains '--admin' -or $args -notcontains '--match-head-commit' -or $args[-1] -ne $p.headRefOid -or $p.isDraft) {throw 'Unsafe fixture merge'}
        $p.state='MERGED';$p|ConvertTo-Json -Compress|Set-Content "$dir/pr$id"
        $p.headRefOid | Set-Content "$dir/merged$id"
        'closed' | Set-Content "$dir/$id"
    } elseif ($args[1] -eq 'list') {
        $id = ($args[[array]::IndexOf($args,'--head')+1] -split '-')[-1]
        if ((Test-Path "$dir/pr$id") -and ($args -contains 'all' -or (Get-Content "$dir/pr$id" | ConvertFrom-Json).state -eq 'OPEN')) { '['+(Read-FixturePR $id | ConvertTo-Json -Compress)+']' } else { '[]' }
    } elseif ($args[1] -eq 'create') {
        $branch = $args[[array]::IndexOf($args,'--head')+1]
        $id = ($branch -split '-')[-1]
        $sha = & $env:REAL_GIT -C "$dir/remote" rev-parse "refs/heads/$branch"
        & $env:REAL_GIT -C "$dir/remote" update-ref "refs/pull/$id/head" $sha
        $url="https://github.com/fixture/project/pull/$id"
        $fixtureBase=& $env:REAL_GIT -C "$dir/remote" rev-parse refs/heads/main
        @{number=[int]$id;body=$args[[array]::IndexOf($args,'--body')+1];state='OPEN';headRefOid=$sha;baseRefName='main';baseRefOid=$fixtureBase;headRefName=$branch;url=$url;isCrossRepository=$false} | ConvertTo-Json -Compress | Set-Content "$dir/pr$id"
        $url
    } elseif ($args[1] -eq 'view') {
        # The reopened worker's explicit --json lookup must request its exact
        # base identity, not accidentally pass because this fixture overreturns.
        if($id -eq '4' -and '-R' -in $args -and $args -contains '--json'){
            $fields=$args[[array]::IndexOf($args,'--json')+1] -split ','
            if('headRefOid' -in $fields -and 'baseRefName' -in $fields -and 'baseRefOid' -notin $fields){throw 'Reopened PR lookup omitted exact target base'}
        }
        if (Test-Path "$dir/archived$id") { Get-Content "$dir/archived$id" }
        else { Read-FixturePR $id | ConvertTo-Json -Compress }
    } elseif ($args[1] -eq 'edit') {
        $file = "$dir/pr$id"
        $pr = Get-Content $file -Raw | ConvertFrom-Json
        $pr.body = Get-Content $args[[array]::IndexOf($args,'--body-file')+1] -Raw
        $pr | ConvertTo-Json -Compress | Set-Content $file
    }
} else { throw 'Unexpected gh call' }
exit 0

$ErrorActionPreference = 'Stop'
$dir = $env:FIXTURE
function Get-Sample([int]$id) {
    $status = Get-Content "$dir/$id"
    @{state='open';repository_url='https://api.github.com/repos/fixture/project';number=$id;title="Job $id";body='example'
      created_at=("2026-01-{0:00}T00:00:00Z" -f $id);labels=@(@{name=$status});issue_dependencies_summary=@{blocked_by=[int]($id -eq 7)}}
}
function Read-FixturePR($Id) {
    $p=Get-Content "$dir/pr$Id" -Raw | ConvertFrom-Json
    if ($Id -eq '17') {
        $head = & $env:REAL_GIT -C "$dir/remote" rev-parse "refs/heads/$($p.headRefName)"
        $p.headRefOid=$head
        $p | Add-Member -NotePropertyName baseRefOid -NotePropertyValue (& $env:REAL_GIT -C "$dir/remote" rev-parse refs/heads/main) -Force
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
    if ($args[1] -match '^repos/fixture/project/commits/([0-9a-f]{40})/check-runs\?per_page=100$') {
        $sha=$Matches[1]
        if ($sha -ne (Read-FixturePR 17).headRefOid) { throw 'Unexpected CI evidence commit' }
        @{head_sha=$sha;details_url='https://github.com/fixture/project/actions/runs/17/job/1';status='completed';conclusion='success'} | ConvertTo-Json -Compress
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
    else { 'implement','in-progress','agent-review','human-review','error','changes-requested','agent-approved' }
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
    if ($args[1] -eq 'checks') {
        if ($args[2] -ne 'pr17') {throw 'Unexpected checks fixture'}
        '[{"bucket":"pass","name":"tests","state":"SUCCESS","workflow":"CI","link":"https://github.com/fixture/project/actions/runs/17/job/1"}]'
    } elseif ($args[1] -eq 'ready') {
        $p=Read-FixturePR 17; $p.isDraft=$false; $p|ConvertTo-Json -Compress|Set-Content "$dir/pr17"
    } elseif ($args[1] -eq 'merge') {
        $p=Read-FixturePR 17
        if ($args -contains '--admin' -or $args -notcontains '--match-head-commit' -or $args[-1] -ne $p.headRefOid -or $p.isDraft) {throw 'Unsafe fixture merge'}
        $p.state='MERGED';$p|ConvertTo-Json -Compress|Set-Content "$dir/pr17"
        'merged' | Set-Content "$dir/merged17"
        'closed' | Set-Content "$dir/17"
    } elseif ($args[1] -eq 'list') {
        $id = ($args[[array]::IndexOf($args,'--head')+1] -split '-')[-1]
        if ((Test-Path "$dir/pr$id") -and ($args -contains 'all' -or (Get-Content "$dir/pr$id" | ConvertFrom-Json).state -eq 'OPEN')) { if($id -eq '17'){ '['+(Read-FixturePR $id | ConvertTo-Json -Compress)+']' } else { '['+(Get-Content "$dir/pr$id")+']' } } else { '[]' }
    } elseif ($args[1] -eq 'create') {
        $branch = $args[[array]::IndexOf($args,'--head')+1]
        $id = ($branch -split '-')[-1]
        $sha = & $env:REAL_GIT -C "$dir/remote" rev-parse "refs/heads/$branch"
        & $env:REAL_GIT -C "$dir/remote" update-ref "refs/pull/$id/head" $sha
        @{number=[int]$id;body=$args[[array]::IndexOf($args,'--body')+1];state='OPEN';headRefOid=$sha;baseRefName='main';headRefName=$branch;url="pr$id";isCrossRepository=$false} | ConvertTo-Json -Compress | Set-Content "$dir/pr$id"
        "pr$id"
    } elseif ($args[1] -eq 'view') {
        $id = $args[2] -replace '^pr',''
        if (Test-Path "$dir/archived$id") { Get-Content "$dir/archived$id" }
        else { if($id -eq '17'){ Read-FixturePR $id | ConvertTo-Json -Compress } else { Get-Content "$dir/pr$id" } }
    } elseif ($args[1] -eq 'edit') {
        $file = "$dir/$($args[2])"
        $pr = Get-Content $file -Raw | ConvertFrom-Json
        $pr.body = Get-Content $args[[array]::IndexOf($args,'--body-file')+1] -Raw
        $pr | ConvertTo-Json -Compress | Set-Content $file
    }
} else { throw 'Unexpected gh call' }
exit 0

$ErrorActionPreference = 'Stop'
$dir = $env:FIXTURE
function Get-Sample([int]$id) {
    $status = Get-Content "$dir/$id"
    @{state='open';repository_url='https://api.github.com/repos/fixture/project';number=$id;title="Job $id";body='example'
      created_at=("2026-01-{0:00}T00:00:00Z" -f $id);labels=@(@{name=$status});issue_dependencies_summary=@{blocked_by=[int]($id -eq 7)}}
}
if ($args[0] -eq 'api') {
    if ($args[1] -eq '-X') {
        $items = @(1..7 | ForEach-Object {Get-Sample $_})
        ConvertTo-Json -InputObject @(@{total_count=7;incomplete_results=$false;items=$items}) -Depth 9 -Compress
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
    if ($args[1] -eq 'list') {
        $id = ($args[[array]::IndexOf($args,'--head')+1] -split '-')[-1]
        if ((Test-Path "$dir/pr$id") -and ($args -contains 'all' -or (Get-Content "$dir/pr$id" | ConvertFrom-Json).state -eq 'OPEN')) { '['+(Get-Content "$dir/pr$id")+']' } else { '[]' }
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
        else { Get-Content "$dir/pr$id" }
    } elseif ($args[1] -eq 'edit') {
        $file = "$dir/$($args[2])"
        $pr = Get-Content $file -Raw | ConvertFrom-Json
        $pr.body = Get-Content $args[[array]::IndexOf($args,'--body-file')+1] -Raw
        $pr | ConvertTo-Json -Compress | Set-Content $file
    }
} else { throw 'Unexpected gh call' }
exit 0

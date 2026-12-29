function Open-IssueWorktree {
    param([string] $BranchName, [string] $DefaultPath)
    $ref = "refs/heads/$BranchName"
    $git = @('-C',$local)
    $localTip = Invoke-Checked git ($git + @('for-each-ref','--format=%(objectname)',$ref))
    $remote = Invoke-Checked git ($git + @('ls-remote','--heads','origin',$ref))
    if (-not $remote -and -not $localTip) {
        if (Test-Path -LiteralPath (Join-Path $DefaultPath '.git')) {
            # Resume a detached worktree left by an earlier review or failure.
            $dir = Invoke-Checked git @('-C',$DefaultPath,'rev-parse','--path-format=absolute','--git-common-dir')
            $head = Invoke-Checked git @('-C',$DefaultPath,'rev-parse','--abbrev-ref','HEAD')
            if ($dir -ne $commonDir -or $head -ne 'HEAD') {
                throw "Unexpected checkout in $DefaultPath."
            }
            $null = Invoke-Checked git @('-C',$DefaultPath,'merge','--ff-only','--no-autostash',$baseSha)
        } else {
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $DefaultPath) -Force
            $null = Invoke-Checked git ($git + @('worktree','add','--detach',$DefaultPath,$baseSha))
        }
        return $DefaultPath
    }
    if ($remote) {
        $null = Invoke-Checked git ($git + @('fetch','--no-tags','origin',"${ref}:refs/remotes/origin/$BranchName"))
    }
    $path = Invoke-Checked git ($git + @('for-each-ref','--format=%(worktreepath)',$ref))
    if ($path -and [IO.Path]::GetFullPath($path) -ne [IO.Path]::GetFullPath($DefaultPath)) {
        throw "Issue branch already checked out outside the managed workspace: $path"
    }
    if (-not $path) {
        # Never overwrite a retained checkout that does not point at this branch.
        if (Test-Path -LiteralPath (Join-Path $DefaultPath '.git')) {
            throw "Retained worktree at $DefaultPath is not registered on $BranchName. Inspect it before retrying; no files were removed."
        }
        $path = $DefaultPath
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
        $add = $git + @('worktree','add')
        if ($localTip) {
            $null = Invoke-Checked git ($add + @($path,$BranchName))
        } else {
            $null = Invoke-Checked git ($add + @('-b',$BranchName,$path,"refs/remotes/origin/$BranchName"))
        }
    }
    $dir = Invoke-Checked git @('-C',$path,'rev-parse','--path-format=absolute','--git-common-dir')
    if ($dir -ne $commonDir -or (Invoke-Checked git @('-C',$path,'symbolic-ref','HEAD')) -cne $ref) {
        throw "Unexpected branch in $path."
    }
    if ($remote -and $localTip) {
        # Keep local commits and pending edits. Never reset or force-push.
        $null = Invoke-Checked git @('-C',$path,'merge','--ff-only','--no-autostash',"refs/remotes/origin/$BranchName")
    }
    return $path
}

function Save-IssueChanges([string] $Message) {
    $head = Invoke-Checked git @('-C',$worktree,'rev-parse','--abbrev-ref','HEAD')
    if ($head -cnotin 'HEAD',$branch) { throw "Unexpected branch in $worktree." }
    $null = Invoke-Checked git @('-C',$worktree,'add','-A')
    $changed = Invoke-Checked git @('-C',$worktree,'diff','--cached','--name-only')
    if ($changed.Trim()) {
        $null = Invoke-Checked git @('-C',$worktree,'diff','--cached','--check')
        $null = Invoke-Checked git @('-C',$worktree,'commit','-m',$Message)
    }
    # Keep a detached commit reachable before releasing the worktree.
    if ($head -eq 'HEAD' -and (Invoke-Checked git @('-C',$worktree,'rev-parse','HEAD')) -ne $baseSha) {
        $null = Invoke-Checked git @('-C',$worktree,'switch','-c',$branch)
    }
}

function Write-LocalCleanupWarning([string] $Message) {
    $message = "Local cleanup: $Message"
    # Diagnostics are best-effort as well: never replace the task's real outcome.
    try { Add-Content -LiteralPath $script:LogFile -Value $message -ErrorAction Stop } catch {}
    Write-Warning $message -WarningAction Continue
}

function Remove-WorktreeSafely([string] $Path) {
    try {
        # Normal Git removal only. A worktree with submodules or pending edits
        # may be intentionally retained; never force removal or delete its files.
        $null = Invoke-Checked git @('-C',$local,'worktree','remove',$Path)
        Write-Host "Removed worktree: $Path"
        return $true
    } catch {
        Write-LocalCleanupWarning "Worktree retained at ${Path}: $_"
        return $false
    }
}

function Remove-IssueWorktree([switch] $SavePending) {
    if (-not $worktree) { return $false }
    try {
        if ([IO.Path]::GetFullPath($worktree) -ne [IO.Path]::GetFullPath($managedPath) -or
            [IO.Path]::GetFullPath($worktree) -eq [IO.Path]::GetFullPath($local)) { return $false }
        if ($stage -eq 'commit') {
            Write-LocalCleanupWarning "Commit did not finish. Worktree retained at $worktree."
            return $false
        }
        # The success path has already committed/published the task. Don't create
        # extra commits during cleanup; normal Git removal protects dirty files.
        if ($SavePending) { Save-IssueChanges "Save pending work for issue #$n" }
        return (Remove-WorktreeSafely $worktree)
    } catch {
        Write-LocalCleanupWarning "Could not preserve pending work. Worktree retained at ${worktree}: $_"
        return $false
    }
}

function Get-RepositoryLabels {
    $raw = Invoke-Checked gh @('api', "repos/$repo/labels?per_page=100", '--paginate', '--jq', '.[].name')
    return $raw -split '\r?\n'
}

function Initialize-Label([string] $Name, [string] $Color) {
    if (@(Get-RepositoryLabels) -contains $Name) { return }
    try {
        $null = Invoke-Checked gh @('label','create','--repo',$repo,'--color',$Color,'--',$Name)
        Write-Host "Created GitHub label '$Name' in $repo."
    } catch {
        # A concurrent worker may have created it first.
        if (@(Get-RepositoryLabels) -notcontains $Name) {
            throw "Cannot create label '$Name' in $repo. Check label permissions and $script:LogFile."
        }
    }
}

function Set-IssueStatus([string] $Label, [string] $Color) {
    Initialize-Label $Label $Color
    $edit = @('issue','edit',"$n",'--repo',$repo,'--add-label',$Label)
    foreach ($existing in (Get-Issue $n).labels) {
        if ($existing.name -in $statusLabels -and $existing.name -ne $Label) {
            $edit += @('--remove-label',$existing.name)
        }
    }
    $null = Invoke-Checked gh $edit
    Write-Host "Issue #$n status: $Label"
}

function Close-CompletedIssue([int] $Number) {
    $null = Invoke-Checked gh @('issue','close',"$Number",'--repo',$repo,'--reason','completed')
    Write-Host "Closed issue #$Number as completed."
}

function Get-Issue {
    param([int] $Number)
    $raw = Invoke-Checked gh @('issue','view',"$Number",'--repo',$repo,'--json','number,title,body,state,labels,url')
    return ($raw | ConvertFrom-Json)
}

function Resolve-Checkout {
    $destination = Join-Path $root $repo
    $candidates = if ($checkout) { $checkout } else {
        $destination
        $current = git rev-parse --show-toplevel 2>$null
        if ($LASTEXITCODE -eq 0) { $current }
        foreach ($parent in @($root,(Join-Path $root $repo.Split('/')[0]))) {
            if (Test-Path -LiteralPath $parent) {
                Get-ChildItem -LiteralPath $parent -Directory | ForEach-Object { $_.FullName }
            }
        }
    }
    foreach ($path in ($candidates | Select-Object -Unique)) {
        if (!(Test-Path -LiteralPath (Join-Path $path '.git'))) { continue }
        $url = git -C $path remote get-url origin 2>$null
        if ($LASTEXITCODE -eq 0 -and (Get-GitHubRepository $url) -eq $repo) { return $path }
    }
    if ($checkout -or (Test-Path -LiteralPath $destination)) { throw "No matching origin at $destination." }
    $null = Invoke-Checked git @('clone',"https://github.com/$repo.git",$destination)
    return $destination
}

function Assert-PushDestination([string]$Path,[string]$Repository) {
    # Remote URLs may contain credentials. Never include them in the command log.
    $urls = @(git -C $Path remote get-url --push --all origin)
    if ($LASTEXITCODE -or $urls.Count -ne 1 -or (Get-GitHubRepository $urls[0]) -ne $Repository) {
        throw "Unexpected push destination for $Repository."
    }
}

function Sync-Repository {
    $lock = $null
    while (!$lock) {
        Test-Cancellation
        $lock = Enter-Lock (Get-Key $repo 'prepare')
        if (!$lock) { Start-Sleep -Milliseconds 200 }
    }
    try {
        $path = Resolve-Checkout
        Assert-PushDestination $path $repo
        $null = Invoke-Checked git @('-C',$path,'fetch','--no-tags','origin',"refs/heads/${base}:refs/remotes/origin/$base")
        return $path
    } finally { $lock.Dispose() }
}

function Remove-PublishedBranch {
    # Only remove a managed tip that is still exactly the commit we pushed.
    if (!$published -or $worktree -or !$local) { return }
    try {
        $remoteTip = Invoke-Checked git @('-C',$local,'ls-remote','--heads','origin',"refs/heads/$branch")
        $checkedOut = Invoke-Checked git @('-C',$local,'for-each-ref','--format=%(worktreepath)',"refs/heads/$branch")
        if (!$checkedOut -and $remoteTip -and ($remoteTip -split '\s+')[0] -eq $published) {
            $null = Invoke-Checked git @('-C',$local,'update-ref','-d',"refs/heads/$branch",$published)
        }
    } catch {
        Write-LocalCleanupWarning "Published branch $branch retained: $_"
    }
}

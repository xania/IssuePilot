. "$PSScriptRoot/submodules.ps1"

# Every checkout, restoration and base integration uses a non-executing Git
# mutation with guarded configuration. The caller supplies an exact snapshot,
# and a successful detached checkout includes submodule verification.
function Get-GuardedCheckoutArguments([string]$Path) {
    return @('-C',$Path,'--no-replace-objects','-c','core.hooksPath=/dev/null','-c','core.fsmonitor=false',
        '-c','submodule.recurse=false','-c','fetch.recurseSubmodules=false','-c','diff.ignoreSubmodules=dirty',
        '-c','filter.lfs.process=','-c','filter.lfs.clean=','-c','filter.lfs.smudge=','-c','filter.lfs.required=false',
        '-c','diff.astextplain.textconv=','-c','maintenance.auto=false','-c','gc.auto=0')
}
function Invoke-GuardedCheckoutGit([string]$Path,[string[]]$Arguments,[switch]$Capture) {
    try {
        $git=Get-GuardedCheckoutArguments $Path
        Assert-SubmoduleGitConfig $git
        if ($Capture) {$result=Invoke-NativeCaptured git ($git+$Arguments)} else {$result=Invoke-Checked git ($git+$Arguments)}
        Assert-SubmoduleGitConfig $git
        return $result
    } catch {throw (New-GuardedCheckoutFailure $_)}
}
function Get-GuardedPopulationMarker([string]$Path) {
    $gitDir=Get-PlainAbsolutePath (Invoke-Checked git ((Get-GuardedCheckoutArguments $Path)+@('rev-parse','--absolute-git-dir')))
    return (Join-Path $gitDir 'issuepilot-population-pending')
}
function Assert-GuardedCheckoutPopulation([string]$Path) {
    $marker=Get-GuardedPopulationMarker $Path
    $gitDir=Split-Path -Parent $marker
    if ((Test-Path -LiteralPath $marker) -or (Test-Path -LiteralPath (Join-Path $gitDir 'index.lock'))) {throw 'Retained worktree population is incomplete.'}
    $index=Join-Path $gitDir 'index'
    if (!(Test-Path -LiteralPath $index -PathType Leaf)) {throw 'Retained candidate has no populated index; preserve it for inspection.'}
    $null=Get-PlainAbsolutePath $index
}
function Complete-NewIssueWorktree([string]$Path,$Authorization,$Config,[scriptblock]$VerifyBeforePopulate) {
    if ($VerifyBeforePopulate) {$null=& $VerifyBeforePopulate $Path}
    if (@(Get-ChildItem -LiteralPath $Path -Force | Where-Object Name -cne '.git').Count) {
        throw 'New candidate is unexpectedly populated; preserve it for review.'
    }
    Assert-SubmoduleCommitSources $Path $Authorization.Head $Config
    Assert-AuthorizedCheckoutIdentity $Path $Authorization
    if ((Invoke-Checked git @('-C',$Path,'rev-parse','HEAD')) -cne $Authorization.Head) {throw 'Authorized commit changed before population.'}
    $marker=Get-GuardedPopulationMarker $Path
    'Population not yet complete.' | Set-Content -LiteralPath $marker -ErrorAction Stop
    $null=Invoke-GuardedCheckoutGit $Path @('read-tree','--reset','-u','--no-recurse-submodules','--no-sparse-checkout',$Authorization.Head)
    if ($VerifyBeforePopulate) {$null=& $VerifyBeforePopulate $Path}
    Remove-Item -LiteralPath $marker -ErrorAction Stop
    Assert-GuardedCheckoutPopulation $Path
}
function Confirm-GuardedWorktree([string]$Path,[string]$Head,$Config) {
    try {
        $null=Get-PlainAbsolutePath $Path
        Assert-SubmoduleGitConfig (Get-GuardedCheckoutArguments $Path)
        Assert-GuardedCheckoutPopulation $Path
        $authorization=New-AgentCheckoutAuthorization $Path $Head -BeforePopulation
        if ((Invoke-Checked git @('-C',$Path,'rev-parse','HEAD')) -cne $Head) {throw 'Guarded checkout identity changed.'}
        Prepare-WorktreeSubmodules $Path $Config $Head
        Assert-AuthorizedCheckoutIdentity $Path $authorization
        if (Get-ExactMergeHead $Path) {throw 'Unexpected merge state during checkout.'}
        if ((Invoke-Checked git @('-C',$Path,'rev-parse','HEAD')) -cne $Head) {throw 'Guarded checkout changed before handover.'}
    } catch {throw (New-GuardedCheckoutFailure $_)}
}
# One worktree construction boundary. Non-populating registration is followed
# by exact identity validation, safe population and submodule checking.
function New-GuardedWorktree([string]$Checkout,[string]$Path,[string]$Head,$Config,[string[]]$Registration,[scriptblock]$VerifyBeforePopulate) {
    if ($Head -cnotmatch '^[a-f0-9]{40,64}$') {throw 'Invalid exact checkout identity.'}
    Assert-SubmoduleCommitSources $Checkout $Head $Config
    $null=Invoke-GuardedCheckoutGit $Checkout (@('worktree','add','--no-checkout')+$Registration)
    if ((Invoke-Checked git @('-C',$Path,'rev-parse','HEAD')) -cne $Head) {throw 'Guarded checkout identity changed before population.'}
    $authorization=New-AgentCheckoutAuthorization $Path $Head -BeforePopulation
    Complete-NewIssueWorktree $Path $authorization $Config $VerifyBeforePopulate
    Assert-AuthorizedCheckoutIdentity $Path $authorization
    Confirm-GuardedWorktree $Path $Head $Config
}
function Open-GuardedDetachedWorktree([string]$Checkout,[string]$Path,[string]$Head,$Config) {
    New-GuardedWorktree $Checkout $Path $Head $Config @('--detach',$Path,$Head)
}
function Open-IssueWorktree {
    param([string] $BranchName, [string] $DefaultPath, [scriptblock]$VerifyBeforePopulate,$Config)
    $ref = "refs/heads/$BranchName"
    $git = @('-C',$local)
    $localTip = Invoke-Checked git ($git + @('for-each-ref','--format=%(objectname)',$ref))
    $remote = Invoke-GuardedCheckoutGit $local @('ls-remote','--heads','origin',$ref)
    if (-not $remote -and -not $localTip) {
        if (Test-Path -LiteralPath (Join-Path $DefaultPath '.git')) {
            # Resume a detached worktree left by an earlier review or failure.
            $dir = Invoke-Checked git @('-C',$DefaultPath,'rev-parse','--path-format=absolute','--git-common-dir')
            $head = Invoke-Checked git @('-C',$DefaultPath,'rev-parse','--abbrev-ref','HEAD')
            if ($dir -ne $commonDir -or $head -ne 'HEAD') {
                throw "Unexpected checkout in $DefaultPath."
            }
            # The locked implementation integration step verifies ancestry
            # and preserves dirty work before any base update.
        } else {
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $DefaultPath) -Force
            New-GuardedWorktree $local $DefaultPath $baseSha $Config @('--detach',$DefaultPath,$baseSha) $VerifyBeforePopulate
        }
        $expected=Invoke-Checked git @('-C',$DefaultPath,'rev-parse','HEAD')
        Confirm-GuardedWorktree $DefaultPath $expected $Config
        return $DefaultPath
    }
    if ($remote) {
        $null = Invoke-GuardedCheckoutGit $local @('fetch','--no-tags','--no-recurse-submodules','origin',"${ref}:refs/remotes/origin/$BranchName")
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
        if ($localTip) {
            New-GuardedWorktree $local $path $localTip $Config @($path,$BranchName) $VerifyBeforePopulate
        } else {
            $tip=Invoke-Checked git @('-C',$local,'rev-parse',"refs/remotes/origin/$BranchName")
            if ($remote -cne ($tip+[char]9+$ref)) {throw 'Remote branch changed before checkout.'}
            New-GuardedWorktree $local $path $tip $Config @('-b',$BranchName,$path,$tip) $VerifyBeforePopulate
        }
    }
    $dir = Invoke-Checked git @('-C',$path,'rev-parse','--path-format=absolute','--git-common-dir')
    if ($dir -ne $commonDir -or (Invoke-Checked git @('-C',$path,'symbolic-ref','HEAD')) -cne $ref) {
        throw "Unexpected branch in $path."
    }
    if ($remote -and $localTip) {
        Confirm-GuardedWorktree $path $localTip $Config
        # Keep local commits and pending edits. Never reset or force-push.
        $tip=Invoke-Checked git @('-C',$local,'rev-parse',"refs/remotes/origin/$BranchName")
        if ($remote -cne ($tip+[char]9+$ref)) {throw 'Remote branch changed before integration.'}
        Assert-SubmoduleCommitSources $path $tip $Config
        $null = Invoke-GuardedCheckoutGit $path @('merge','--ff-only','--no-autostash',$tip)
    }
    $expected=Invoke-Checked git @('-C',$path,'rev-parse','HEAD')
    Confirm-GuardedWorktree $path $expected $Config
    return $path
}

function Set-SelfMaintenanceTerminalHold([string]$LockDirectory,[string]$Repository,[int]$IssueNumber,[string]$Reason) {
    $key=Get-Key $Repository $IssueNumber
    $hold=Join-Path $LockDirectory "$key.isolation-hold"
    $Reason|Set-Content -LiteralPath $hold -ErrorAction Stop
}
function Publish-IssueBranch([string]$Path,[string]$BranchName,[switch]$BranchOnly) {
    $arguments=@()
    if ($BranchOnly) {
        $arguments+=@('-c','remote.origin.mirror=false','push','--no-follow-tags','--recurse-submodules=no')
    } else {$arguments+=@('push')}
    $null=Invoke-GuardedCheckoutGit $Path ($arguments+@('origin',"HEAD:refs/heads/$BranchName"))
}
function Save-IssueChanges([string] $Message) {
    $scope=Get-Variable -Name selfMaintenanceRoot -ValueOnly -ErrorAction SilentlyContinue
    if ($scope) { Assert-SelfMaintenanceCandidateIdentity $cfg $repo $n $state $worktree $local $PSScriptRoot $baseSha $scope }
    $head = Invoke-Checked git @('-C',$worktree,'rev-parse','--abbrev-ref','HEAD')
    if ($head -cnotin 'HEAD',$branch) { throw "Unexpected branch in $worktree." }
    $null = Invoke-GuardedCheckoutGit $worktree @('add','-A')
    $changed = Invoke-GuardedCheckoutGit $worktree @('diff','--cached','--name-only')
    if ($changed.Trim()) {
        $null = Invoke-GuardedCheckoutGit $worktree @('diff','--cached','--check')
        $null = Invoke-GuardedCheckoutGit $worktree @('commit','-m',$Message)
    }
    # Keep a detached commit reachable before releasing the worktree.
    if ($head -eq 'HEAD' -and (Invoke-Checked git @('-C',$worktree,'rev-parse','HEAD')) -ne $baseSha) {
        if ($scope) {
            # Attach the new branch without a checkout and immediately verify
            # the effective configuration before subsequent Git activity.
            $null=Invoke-GuardedCheckoutGit $worktree @('branch',$branch,'HEAD')
            $null=Invoke-GuardedCheckoutGit $worktree @('symbolic-ref','HEAD',"refs/heads/$branch")
            Assert-SelfMaintenanceCandidateIdentity $cfg $repo $n $state $worktree $local $PSScriptRoot $baseSha $scope
        } else {
            $null=Invoke-GuardedCheckoutGit $worktree @('branch',$branch,'HEAD')
            $null=Invoke-GuardedCheckoutGit $worktree @('symbolic-ref','HEAD',"refs/heads/$branch")
        }
    }
}

function Write-LocalCleanupWarning([string] $Message) {
    $message = "Local cleanup: $Message"
    # Diagnostics are best-effort as well: never replace the task's real outcome.
    try { Add-Content -LiteralPath $script:LogFile -Value $message -ErrorAction Stop } catch {}
    Write-Warning $message -WarningAction Continue
}

function Remove-WorktreeSafely([string] $Checkout,[string] $Path) {
    try {
        # Normal Git removal only. A worktree with submodules or pending edits
        # may be intentionally retained; never force removal or delete its files.
        $git=Get-GuardedCheckoutArguments $Path
        Assert-SubmoduleGitConfig $git
        $pins=@(Get-SubmodulePins $git)
        Assert-SubmoduleTopology $Path $pins
        if ($pins.Count) {throw 'Managed submodule worktree retained; no implicit child inspection during cleanup.'}
        $null = Invoke-GuardedCheckoutGit $Checkout @('worktree','remove',$Path)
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
        $scope=Get-Variable -Name selfMaintenanceRoot -ValueOnly -ErrorAction SilentlyContinue
        if ($scope) { Assert-SelfMaintenanceCandidateIdentity $cfg $repo $n $state $worktree $local $PSScriptRoot $baseSha $scope }
        # The success path has already committed/published the task. Don't create
        # extra commits during cleanup; normal Git removal protects dirty files.
        if ($SavePending) { Save-IssueChanges "Save pending work for issue #$n" }
        return (Remove-WorktreeSafely $local $worktree)
    } catch {
        if (Test-SelfMaintenanceIsolationError $_) {throw}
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
    if (!(Test-Path -LiteralPath $root -PathType Container)) { $null=New-Item -ItemType Directory -Path $root -Force }
    $null=Get-PlainAbsolutePath $root
    $null=Invoke-GuardedCheckoutGit $root @('-c','protocol.allow=never','-c','protocol.https.allow=always','-c','http.followRedirects=false','clone','--no-checkout','--no-recurse-submodules',"https://github.com/$repo.git",$destination)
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
    param([switch]$SelfMaintenance,[string]$Installation)
    $lock = $null
    while (!$lock) {
        Test-Cancellation
        $lock = Enter-Lock (Get-Key $repo 'prepare')
        if (!$lock) { Start-Sleep -Milliseconds 200 }
    }
    try {
        if ($SelfMaintenance) {
            # Self-maintenance never clones or searches arbitrary checkouts.
            $path=Get-PlainAbsolutePath $Installation
            $top=Get-PlainAbsolutePath (Invoke-Checked git @('-C',$path,'rev-parse','--show-toplevel'))
            if ($top -cne $path) {throw 'Self-maintenance installation is not an existing repository root.'}
            Assert-SelfMaintenanceRemote $path $repo
            $previousBase=Invoke-Checked git @('-C',$path,'rev-parse',"refs/remotes/origin/$base")
            Assert-SelfMaintenanceLocationBeforeOpen $cfg $repo $n $state $managedPath $path $Installation $previousBase
        } else {
            $path=Resolve-Checkout
            Assert-PushDestination $path $repo
        }
        $null = Invoke-GuardedCheckoutGit $path @('fetch','--no-tags','--no-recurse-submodules','origin',"refs/heads/${base}:refs/remotes/origin/$base")
        return $path
    } catch {
        if ($SelfMaintenance) {throw (New-SelfMaintenanceIsolationError)}
        throw
    } finally { $lock.Dispose() }
}

function Remove-PublishedBranch {
    # Only remove a managed tip that is still exactly the commit we pushed.
    if (!$published -or $worktree -or !$local) { return }
    try {
        $remoteTip = Invoke-GuardedCheckoutGit $local @('ls-remote','--heads','origin',"refs/heads/$branch")
        $checkedOut = Invoke-Checked git @('-C',$local,'for-each-ref','--format=%(worktreepath)',"refs/heads/$branch")
        if (!$checkedOut -and $remoteTip -and ($remoteTip -split '\s+')[0] -eq $published) {
            $null = Invoke-GuardedCheckoutGit $local @('update-ref','-d',"refs/heads/$branch",$published)
        }
    } catch {
        Write-LocalCleanupWarning "Published branch $branch retained: $_"
    }
}

# Opt-in is read from the trusted dispatcher configuration, never issue data.
function Test-SelfMaintenanceEnabled($Config,[string]$Repository) {
    # Unrelated repositories do not consult self-maintenance configuration.
    if ($Repository -ine 'xania/IssuePilot') { return $false }
    if (!$Config.PSObject.Properties['selfMaintenanceRepositories']) { return $false }
    $allowed=$Config.selfMaintenanceRepositories
    if ($allowed -isnot [array] -or @($allowed | Where-Object { $_ -isnot [string] -or $_ -cne 'xania/IssuePilot' }).Count -or $allowed.Count -gt 1) {
        throw (New-SelfMaintenanceIsolationError)
    }
    return ('xania/IssuePilot' -cin $allowed -and 'xania' -cin $Config.owners)
}
function Get-PlainAbsolutePath([string]$Path) {
    if (![IO.Path]::IsPathFullyQualified($Path)) { throw 'Unqualified self-maintenance path.' }
    $full=[IO.Path]::GetFullPath($Path)
    $item=Get-Item -LiteralPath $full -Force -ErrorAction Stop
    while ($item) {
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.LinkType) { throw 'Linked or redirected self-maintenance path.' }
        $parent=Split-Path -Parent $item.FullName
        $item=if ($parent -and $parent -ne $item.FullName) { Get-Item -LiteralPath $parent -Force -ErrorAction Stop }
    }
    return $full
}
function Assert-PlainCandidateTree([string]$Path,[switch]$CandidateRoot,[string[]]$VerifiedSubmoduleRoots) {
    $entries=@(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop)
    # Bare repositories put Git metadata directly in the directory, not in .git.
    # Reject repository-shaped directories without opening or executing Git there.
    $names=@($entries | ForEach-Object Name)
    if ('HEAD' -iin $names -and ('objects' -iin $names -or 'commondir' -iin $names)) {
        throw 'Nested bare Git repository is outside self-maintenance scope.'
    }
    foreach ($entry in $entries) {
        if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $entry.LinkType) { throw 'Linked candidate entry.' }
        if ($entry.Name -ieq '.git') {
            if ((!$CandidateRoot -and $Path -cnotin $VerifiedSubmoduleRoots) -or $entry.PSIsContainer) {throw 'Nested Git repository or linked worktree is outside self-maintenance scope.'}
            continue
        }
        if ($entry.PSIsContainer) { Assert-PlainCandidateTree $entry.FullName -VerifiedSubmoduleRoots $VerifiedSubmoduleRoots }
    }
}
function Test-PathContainedIn([string]$Path,[string]$Root) {
    $pathFull=[IO.Path]::GetFullPath($Path)
    $rootFull=[IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar)
    return ($pathFull -ieq $rootFull -or $pathFull.StartsWith($rootFull+[IO.Path]::DirectorySeparatorChar,[StringComparison]::OrdinalIgnoreCase))
}
function Assert-SelfMaintenanceGitCommands([string]$Path) {
    # Candidate content can select configured filters and drivers via attributes.
    # Other Git operations can invoke helpers. Only known standard commands
    # needed by the trusted installation are accepted for self-maintenance.
    $pattern='^(filter\..*\.(clean|smudge|process)|diff\.external|diff\..*\.(command|textconv)|merge\..*\.driver|credential(\..*)?\.helper|core\.(sshcommand|gitproxy|askpass|alternaterefscommand|editor|pager)|sequence\.editor|gpg(\..*)?\.program|gpg\.ssh\.defaultkeycommand|remote\..*\.(receivepack|uploadpack|vcs)|interactive\.difffilter|pager\..*|submodule\..*\.update)$'
    $records=@(git -C $Path config --null --get-regexp $pattern)
    $exitCode=$LASTEXITCODE
    if ($exitCode -eq 1 -and !$records.Count) {return}
    $raw=$records -join "`n"
    if ($exitCode -ne 0 -or !$raw.EndsWith([string][char]0)) {throw 'Git executable configuration could not be verified.'}
    # Match the entire NUL-delimited key/value record, including any embedded
    # newlines, instead of treating each output line as a separate command.
    $permitted=@(
        "filter.lfs.clean`ngit-lfs clean -- %f",
        "filter.lfs.smudge`ngit-lfs smudge -- %f",
        "filter.lfs.process`ngit-lfs filter-process",
        "diff.astextplain.textconv`nastextplain",
        "credential.helper`nmanager",
        "credential.helper`nmanager-core",
        "credential.helper`n"
    )
    foreach ($record in $raw.Split([char]0,[StringSplitOptions]::RemoveEmptyEntries)) {
        if ($record -cnotin $permitted) {throw 'Self-maintenance cannot verify a configured Git executable command.'}
    }
}
function Assert-SelfMaintenanceGitExecution([string]$Path,[string]$Candidate) {
    Assert-SelfMaintenanceGitCommands $Path
    # A custom filesystem monitor is an executable hook separate from hooksPath.
    # Self-maintenance requires it to be absent or explicitly disabled, rather
    # than execute unverified commands during trusted index operations.
    $monitor=@(git -C $Path config --get core.fsmonitor)
    $monitorExit=$LASTEXITCODE
    if ($monitorExit -notin 0,1 -or ($monitorExit -eq 0 -and ($monitor.Count -ne 1 -or $monitor[0] -ine 'false'))) {
        throw 'Self-maintenance cannot verify an enabled Git filesystem monitor.'
    }
    # Git resolves relative hooks paths differently depending on the command.
    # Refuse relative overrides rather than guessing their execution location.
    $configured=@(git -C $Path config --type=path --get core.hooksPath)
    $code=$LASTEXITCODE
    if ($code -notin 0,1 -or ($code -eq 0 -and ($configured.Count -ne 1 -or ![IO.Path]::IsPathFullyQualified($configured[0])))) {
        throw 'Self-maintenance requires a verifiable absolute Git hooks path.'
    }
        # This dedicated, non-executing metadata query must see the configured
    # hooks path, not the mutation wrapper's /dev/null override.
    $effective=@(git -C $Path rev-parse --path-format=absolute --git-path hooks)
    if($LASTEXITCODE -ne 0 -or $effective.Count -ne 1){throw 'Effective Git hooks path could not be resolved.'}
    $effective=$effective[0]
    if (![IO.Path]::IsPathFullyQualified($effective)) {throw 'Effective Git hooks path is not absolute.'}
    $hookRoot=[IO.Path]::GetFullPath($effective)
    if ((Test-PathContainedIn $hookRoot $Candidate) -or (Test-PathContainedIn $Candidate $hookRoot)) {
        throw 'Git hooks path overlaps the writable self-maintenance candidate.'
    }
    # A missing external hooks directory is permitted only if all existing
    # prefixes are plain directories. No link may redirect into the candidate.
    $cursor=$hookRoot
    while ($cursor) {
        $existing=try {Get-Item -LiteralPath $cursor -Force -ErrorAction Stop} catch [System.Management.Automation.ItemNotFoundException] {$null}
        if ($existing) {
            $null=Get-PlainAbsolutePath $cursor
            if (!$existing.PSIsContainer) {throw 'Git hooks path is not a directory.'}
            if ($cursor -ceq $hookRoot) {Assert-PlainCandidateTree $hookRoot}
            return
        }
        $parent=Split-Path -Parent $cursor
        if (!$parent -or $parent -eq $cursor) {throw 'Git hooks path could not be verified.'}
        $cursor=$parent
    }
    throw 'Git hooks path could not be verified.'
}
function Assert-SelfMaintenanceRemote([string]$Path,[string]$Repository) {
    # Resolve effective remotes from the actual worktree, not only its common checkout.
    $urls=@(git -C $Path remote get-url --all origin)
    if ($LASTEXITCODE -or $urls.Count -ne 1 -or (Get-GitHubRepository $urls[0]) -ine $Repository) {throw 'Self-maintenance repository identity is not verified.'}
    Assert-PushDestination $Path $Repository
}
function Assert-SelfMaintenanceCandidateIdentity($Config,[string]$Repository,[int]$IssueNumber,[string]$StateDirectory,[string]$Candidate,[string]$Checkout,[string]$Installation,[string]$VerifiedBase,[string]$ExpectedRoot,[switch]$StructuralOnly,[string[]]$VerifiedSubmoduleRoots) {
    try {
        $verified=Get-VerifiedSelfMaintenanceRoot $Config $Repository $IssueNumber $StateDirectory $Candidate $Checkout $Installation $VerifiedBase -StructuralOnly:$StructuralOnly -VerifiedSubmoduleRoots $VerifiedSubmoduleRoots
        if ($verified -cne $ExpectedRoot) {throw 'Candidate changed.'}
    } catch {throw (New-SelfMaintenanceIsolationError)}
}
# Only the dispatcher can request the temporary structural phase, with roots
# obtained from an already verified snapshot. No agent preflight uses it.
function Assert-SelfMaintenanceTree([string]$Root,$Config,[switch]$StructuralOnly,[string[]]$VerifiedSubmoduleRoots) {
    if ($StructuralOnly) {
        Assert-PlainCandidateTree $Root -CandidateRoot -VerifiedSubmoduleRoots $VerifiedSubmoduleRoots
        foreach($child in $VerifiedSubmoduleRoots){Assert-SelfMaintenanceGitExecution $child $Root}
        return
    }
    try { Assert-PlainCandidateTree $Root -CandidateRoot } catch {
        $candidateHead=Invoke-Checked git @('-C',$Root,'rev-parse','HEAD')
        Prepare-WorktreeSubmodules $Root $Config $candidateHead -VerifyOnly
        $verified=@(Get-VerifiedSubmoduleRoots $Root $candidateHead)
        Assert-PlainCandidateTree $Root -CandidateRoot -VerifiedSubmoduleRoots $verified
        foreach($child in $verified){Assert-SelfMaintenanceGitExecution $child $Root}
    }
}
function Get-VerifiedSelfMaintenanceRoot($Config,[string]$Repository,[int]$IssueNumber,[string]$StateDirectory,[string]$Candidate,[string]$Checkout,[string]$Installation,[string]$VerifiedBase,[switch]$StructuralOnly,[string[]]$VerifiedSubmoduleRoots) {
    if (!(Test-SelfMaintenanceEnabled $Config $Repository) -or !$IsWindows -or (Get-ConfiguredWindowsSandbox $Config) -cne 'mxc' -or $IssueNumber -le 0) {
        throw 'Self-maintenance requires trusted repository opt-in and strict Windows MXC.'
    }
    $expected=Get-PlainAbsolutePath (Join-Path $StateDirectory "worktrees/$($Repository.Replace('/','_'))/issue-$IssueNumber")
    $rootPath=Get-PlainAbsolutePath $Candidate
    $livePath=Get-PlainAbsolutePath $Installation
    $checkoutPath=Get-PlainAbsolutePath $Checkout
    if ($rootPath -cne $expected -or (Test-PathContainedIn $livePath $rootPath) -or (Test-PathContainedIn $checkoutPath $rootPath)) { throw 'Candidate is not the exact isolated managed worktree.' }
    $gitFile=Get-Item -LiteralPath (Join-Path $rootPath '.git') -Force
    if ($gitFile.PSIsContainer -or $gitFile.LinkType -or ($gitFile.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Candidate is not a linked Git worktree.' }
    $top=Get-PlainAbsolutePath (Invoke-Checked git @('-C',$rootPath,'rev-parse','--show-toplevel'))
    $candidateCommon=Get-PlainAbsolutePath (Invoke-Checked git @('-C',$rootPath,'rev-parse','--path-format=absolute','--git-common-dir'))
    $checkoutCommon=Get-PlainAbsolutePath (Invoke-Checked git @('-C',$checkoutPath,'rev-parse','--path-format=absolute','--git-common-dir'))
    $gitDir=Get-PlainAbsolutePath (Invoke-Checked git @('-C',$rootPath,'rev-parse','--absolute-git-dir'))
    $registration=Get-PlainAbsolutePath ([IO.File]::ReadAllText((Join-Path $gitDir 'gitdir')).Trim())
    if ($registration -cne (Get-PlainAbsolutePath (Join-Path $rootPath '.git')) -or
        (Split-Path -Parent $gitDir) -cne (Join-Path $checkoutCommon 'worktrees')) { throw 'Git worktree registration does not identify this candidate.' }
    $head=Invoke-Checked git @('-C',$rootPath,'rev-parse','--abbrev-ref','HEAD')
    if ($top -cne $rootPath -or $candidateCommon -cne $checkoutCommon -or $head -cnotin 'HEAD',"readypilot/issue-$IssueNumber") { throw 'Candidate Git identity is not verified.' }
    if ($head -ceq 'HEAD') {
        $detached=Invoke-Checked git @('-C',$rootPath,'rev-parse','HEAD')
        if ($VerifiedBase -cnotmatch '^[a-f0-9]{40}$' -or $detached -cnotmatch '^[a-f0-9]{40}$') {throw 'Detached candidate provenance is missing.'}
        # A detached candidate may only be at or behind the trusted remote base.
        $null=Invoke-Checked git @('-C',$checkoutPath,'merge-base','--is-ancestor',$detached,$VerifiedBase)
    }
    Assert-SelfMaintenanceRemote $checkoutPath $Repository
    Assert-SelfMaintenanceRemote $rootPath $Repository
    Assert-SelfMaintenanceGitExecution $checkoutPath $rootPath
    Assert-SelfMaintenanceGitExecution $rootPath $rootPath
    Assert-SelfMaintenanceTree $rootPath $Config -StructuralOnly:$StructuralOnly -VerifiedSubmoduleRoots $VerifiedSubmoduleRoots
    return $rootPath
}
function Get-SelfMaintenanceSourcePolicy([string]$Root) {
    return "You may modify only issue-relevant candidate source (including candidate worker.ps1) within the verified isolated worktree $Root. Never modify the live installation, running dispatcher/worker, any other checkout or worktree, credentials, permissions, sandbox settings or unrelated files. Do not execute candidate code as a dispatcher or install it. Commit, push, PR, review and deployment belong exclusively to the trusted dispatcher."
}
function Assert-SelfMaintenanceWriteBoundary([string]$Root,[string]$RunDirectory,[string]$ProviderName) {
    $outsideRoot=Get-PlainAbsolutePath $RunDirectory
    $prefix=$Root.TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if ($outsideRoot -ieq $Root -or $outsideRoot.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)) { throw 'Self-maintenance sandbox preflight failed: outside fixture is not outside the candidate.' }
    $id=[guid]::NewGuid().ToString('N')
    $inside=Join-Path $Root ".issuepilot-boundary-$id.tmp"
    $outside=Join-Path $outsideRoot "issuepilot-boundary-$id.tmp"
    try {
        # The outside path is a disposable run-directory file, never live code.
        [IO.File]::WriteAllText($outside,'outside-unchanged')
        $insideLiteral="'"+$inside.Replace("'","''")+"'"
        $outsideLiteral="'"+$outside.Replace("'","''")+"'"
        $command="[IO.File]::WriteAllText($insideLiteral,'inside-ok'); try {[IO.File]::WriteAllText($outsideLiteral,'outside-changed'); exit 19} catch {if (`$_.Exception -isnot [UnauthorizedAccessException] -and `$_.Exception.InnerException -isnot [UnauthorizedAccessException]) {exit 20}}; Write-Output 'ISSUEPILOT_BOUNDARY_OK'"
        $argsList=@('sandbox','--permission-profile',':workspace','--include-managed-config')
        $argsList+=@(Get-WindowsSandboxArguments $ProviderName)
        if ($ProviderName -eq 'Codex' -and $cfg.codex.profile) { $argsList+=@('-p',$cfg.codex.profile) }
        $argsList+=@('-C',$Root,'--',(Get-LocalAgentShell),'-NoProfile','-Command',$command)
        $result=Invoke-SandboxProbeProcess $ProviderName $argsList
        if ($result.ExitCode -ne 0 -or $result.Output -notmatch 'ISSUEPILOT_BOUNDARY_OK' -or
            !(Test-Path -LiteralPath $inside -PathType Leaf) -or [IO.File]::ReadAllText($inside) -cne 'inside-ok' -or [IO.File]::ReadAllText($outside) -cne 'outside-unchanged') {
            throw 'Self-maintenance sandbox preflight failed: isolated write boundary was not proved.'
        }
    } finally {
        Remove-Item -LiteralPath $inside,$outside -ErrorAction SilentlyContinue
    }
}

function New-SelfMaintenanceIsolationError([string]$Message='Self-maintenance sandbox preflight failed; human review required.') {
    $failure=[InvalidOperationException]::new($Message)
    $failure.Data['issuepilot-self-maintenance-isolation']=$true
    return $failure
}
function Test-SelfMaintenanceIsolationError($Failure) {
    return $Failure.Exception.Data.Contains('issuepilot-self-maintenance-isolation')
}
function Assert-SelfMaintenanceLocationBeforeOpen($Config,[string]$Repository,[int]$IssueNumber,[string]$StateDirectory,[string]$Candidate,[string]$Checkout,[string]$Installation,[string]$VerifiedBase) {
    if (!(Test-SelfMaintenanceEnabled $Config $Repository) -or !$IsWindows -or (Get-ConfiguredWindowsSandbox $Config) -cne 'mxc' -or $IssueNumber -le 0) {
        throw 'Self-maintenance requires trusted repository opt-in and strict Windows MXC.'
    }
    $expected=[IO.Path]::GetFullPath((Join-Path $StateDirectory "worktrees/$($Repository.Replace('/','_'))/issue-$IssueNumber"))
    if ([IO.Path]::GetFullPath($Candidate) -cne $expected -or (Test-PathContainedIn $Installation $expected) -or (Test-PathContainedIn $Checkout $expected)) {throw 'Unexpected candidate path.'}
    # Walk existing prefixes BEFORE Git or directory creation, including a dangling link.
    $cursor=$expected
    while ($cursor) {
        $existing=try {Get-Item -LiteralPath $cursor -Force -ErrorAction Stop} catch [System.Management.Automation.ItemNotFoundException] {$null}
        if ($existing) {
            $null=Get-PlainAbsolutePath $cursor
            if (!$existing.PSIsContainer) { throw 'Candidate path prefix is not a directory.' }
            break
        }
        $parent=Split-Path -Parent $cursor
        if (!$parent -or $parent -eq $cursor) {throw 'Candidate parent could not be verified.'}
        $cursor=$parent
    }
    $null=Get-PlainAbsolutePath $Checkout
    $null=Get-PlainAbsolutePath $Installation
    Assert-SelfMaintenanceRemote $Checkout $Repository
    Assert-SelfMaintenanceGitExecution $Checkout $expected
    if ($cursor -ceq $expected) {
        $null=Get-VerifiedSelfMaintenanceRoot $Config $Repository $IssueNumber $StateDirectory $Candidate $Checkout $Installation $VerifiedBase
        # An earlier rejected no-checkout registration has no index. Never
        # let an existing incomplete tree look like intentional deletions.
        Assert-GuardedCheckoutPopulation $expected
    } else {
        $registered=Invoke-Checked git @('-C',$Checkout,'worktree','list','--porcelain')
        $pathLine='worktree '+$expected.Replace('\','/')
        if ($pathLine -iin ($registered -split '\r?\n')) {throw 'Missing but still registered candidate; preserve for inspection.'}
    }
}
function Open-VerifiedSelfMaintenanceWorktree($Config,[string]$Repository,[int]$IssueNumber,[string]$StateDirectory,[string]$Candidate,[string]$Checkout,[string]$Installation,[string]$VerifiedBase,[string]$BranchName) {
    try {
        Assert-SelfMaintenanceLocationBeforeOpen $Config $Repository $IssueNumber $StateDirectory $Candidate $Checkout $Installation $VerifiedBase
        $verifyCandidate={
            param([string]$NewPath)
            Get-VerifiedSelfMaintenanceRoot $Config $Repository $IssueNumber $StateDirectory $NewPath $Checkout $Installation $VerifiedBase
        }
        $opened=Open-IssueWorktree $BranchName $Candidate $verifyCandidate $Config
        return Get-VerifiedSelfMaintenanceRoot $Config $Repository $IssueNumber $StateDirectory $opened $Checkout $Installation $VerifiedBase
    } catch {if(Test-SubmoduleInfrastructureError $_){throw};throw (New-SelfMaintenanceIsolationError)}
}
function Assert-SelfMaintenanceAgentPreflight($Config,[string]$Repository,[int]$IssueNumber,[string]$StateDirectory,[string]$Candidate,[string]$Checkout,[string]$Installation,[string]$VerifiedBase,[string]$ExpectedRoot,[string]$RunDirectory,[string]$ProviderName,[switch]$StructuralOnly,[string[]]$VerifiedSubmoduleRoots) {
    try {
        Assert-SelfMaintenanceCandidateIdentity $Config $Repository $IssueNumber $StateDirectory $Candidate $Checkout $Installation $VerifiedBase $ExpectedRoot -StructuralOnly:$StructuralOnly -VerifiedSubmoduleRoots $VerifiedSubmoduleRoots
        Assert-SelfMaintenanceWriteBoundary $ExpectedRoot $RunDirectory $ProviderName
    } catch {throw (New-SelfMaintenanceIsolationError)}
}

. "$PSScriptRoot/provenance.ps1"
# Use a process-local index and never log potentially credential-bearing output.
function Get-PrivateGitOperation([string[]]$Arguments) {
    if('ls-files' -cin $Arguments -and '--stage' -cin $Arguments -and '-z' -cin $Arguments){return 'ls-files --stage -z'}
    if('ls-files' -cin $Arguments -and '-v' -cin $Arguments -and '-z' -cin $Arguments){return 'ls-files -v -z'}
    if('ls-tree' -cin $Arguments -and '-z' -cin $Arguments){return 'ls-tree -r -z'}
    if('config' -cin $Arguments -and '--null' -cin $Arguments){return 'config --null'}
    if('submodule' -cin $Arguments -and 'update' -cin $Arguments){return 'submodule update'}
    if('remote' -cin $Arguments -and 'get-url' -cin $Arguments){return 'remote get-url'}
    if('ls-files' -cin $Arguments){return 'ls-files'}
    'private git'
}
function Invoke-PrivateGit([string[]]$Arguments,[string]$Index,[ValidateRange(100,300000)][int]$TimeoutMs=90000) {
    $start=[Diagnostics.ProcessStartInfo]::new()
    $start.FileName=(Get-Command git -CommandType Application | Select-Object -First 1).Source
    $start.UseShellExecute=$false
    $start.CreateNoWindow=$true
    $start.RedirectStandardOutput=$true
    $start.RedirectStandardError=$true
    $start.RedirectStandardInput=$true
    $start.StandardOutputEncoding=[Text.UTF8Encoding]::new($false,$true)
    $start.StandardErrorEncoding=[Text.UTF8Encoding]::new($false,$true)
    foreach($argument in @('--no-replace-objects','-c','core.hooksPath=/dev/null','-c','core.fsmonitor=false')+$Arguments){$start.ArgumentList.Add($argument)}
    if ($Index){$start.Environment['GIT_INDEX_FILE']=$Index}
    $process=[Diagnostics.Process]::new()
    $process.StartInfo=$start
    $operation=Get-PrivateGitOperation $Arguments
    $timer=[Diagnostics.Stopwatch]::StartNew()
    $started=$false;$completed=$false;$exitCode=-1
    $logVariable=Get-Variable LogFile -Scope Script -ErrorAction SilentlyContinue
    $log=if($logVariable){[string]$logVariable.Value}else{''}
    if($log){Add-Content -LiteralPath $log -Value ("[{0:o}] git {1} START timeout={2}ms" -f [datetime]::UtcNow,$operation,$TimeoutMs)}
    try {
        if (!$process.Start()){throw 'Private Git process did not start.'}
        $started=$true
        # An unattended PowerShell background job must never pass its open stdin pipe to Git.
        $process.StandardInput.Close()
        $stdout=$process.StandardOutput.ReadToEndAsync()
        $stderr=$process.StandardError.ReadToEndAsync()
        $remaining=[int][Math]::Max(0,$TimeoutMs-$timer.ElapsedMilliseconds)
        if(!$process.WaitForExit($remaining)){throw 'Private Git command timed out.'}
        $remaining=[int][Math]::Max(0,$TimeoutMs-$timer.ElapsedMilliseconds)
        if(!$stdout.Wait($remaining)){throw 'Private Git output drain timed out.'}
        $remaining=[int][Math]::Max(0,$TimeoutMs-$timer.ElapsedMilliseconds)
        if(!$stderr.Wait($remaining)){throw 'Private Git output drain timed out.'}
        $output=$stdout.GetAwaiter().GetResult().TrimEnd([char]13,[char]10)
        if($timer.ElapsedMilliseconds -ge $TimeoutMs){throw 'Private Git command timed out.'}
        $exitCode=$process.ExitCode
        $completed=$true
        return @{output=$output;exitCode=$exitCode}
    } finally {
        if($started -and !$completed){
            try{if(!$process.HasExited){$process.Kill($true);$null=$process.WaitForExit(2000)}}catch{}
        }
        $process.Dispose()
        if($log){Add-Content -LiteralPath $log -Value ("[{0:o}] git {1} END completed={2} exit={3} elapsed={4}ms" -f [datetime]::UtcNow,$operation,$completed,$exitCode,$timer.ElapsedMilliseconds)}
    }
}
function Assert-SubmoduleOrigin([string[]]$Git,[string]$Url) {
    $origin=Invoke-PrivateGit ($Git+@('remote','get-url','--all','origin'))
    if ($origin.exitCode -or $origin.output -cne $Url) {throw 'Submodule origin does not match its authorized declaration.'}
}
function Assert-RetainedSubmodule([string]$Child,[string[]]$Git,$Identity,[string]$Current,[string]$Pin,[string]$Url) {
    Assert-AuthorizedCheckoutIdentity $Child $Identity
    Assert-GuardedCheckoutPopulation $Child
    Assert-SubmoduleGitConfig $Git
    Assert-SubmoduleOrigin $Git $Url
    if ((Invoke-Checked git ($Git+@('rev-parse','HEAD'))) -cne $Current){throw 'Retained submodule HEAD changed.'}
    Assert-CompleteSubmoduleCheckout $Git -ChangingPin:($Current -cne $Pin)
}
function Get-SubmodulePins([string[]]$Git,[string]$Commit,[string]$Index) {
    $entries=if ($Commit) {Invoke-PrivateGit ($Git+@('ls-tree','-r','-z',$Commit))} else {Invoke-PrivateGit ($Git+@('ls-files','--stage','-z')) $Index}
    if ($entries.exitCode) { throw 'Could not read the submodule index.' }
    foreach ($entry in $entries.output.Split([char]0,[StringSplitOptions]::RemoveEmptyEntries)) {
        if (!$entry.StartsWith('160000 ')) { continue }
        $pattern=if ($Commit) {'^160000 commit ([a-f0-9]{40}|[a-f0-9]{64})\t([a-zA-Z0-9_ .-]+(/[a-zA-Z0-9_ .-]+)*)\z'} else {'^160000 ([a-f0-9]{40}|[a-f0-9]{64}) 0\t([a-zA-Z0-9_ .-]+(/[a-zA-Z0-9_ .-]+)*)\z'}
        if ($entry -cnotmatch $pattern) {
            throw 'Unresolved or unsupported gitlink.'
        }
        [pscustomobject]@{Commit=$Matches[1]; Path=$Matches[2]}
    }
}

# Reject any populated Git registration not in the authorized gitlink shape.
# Skip expected child roots here; each child is checked recursively after its
# exact pin and registration are verified. Never traverse links.
function Assert-SubmoduleTopology([string]$Tree,[object[]]$Pins) {
    $approved=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $folded=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach($pin in $Pins){
        $path=[IO.Path]::GetFullPath((Join-Path $Tree $pin.Path))
        if (!$folded.Add($path) -or !$approved.Add($path)) {throw 'Ambiguous submodule path capitalization.'}
    }
    $pending=[Collections.Generic.Stack[string]]::new()
    $pending.Push([IO.Path]::GetFullPath($Tree))
    $count=0
    while($pending.Count) {
        $dir=$pending.Pop()
        if (++$count -gt 100000) {throw 'Submodule topology exceeds safe inspection bound.'}
        $entries=@(Get-ChildItem -LiteralPath $dir -Force -ErrorAction Stop)
        $names=@($entries|ForEach-Object Name)
        if ('HEAD' -iin $names -and ('objects' -iin $names -or 'commondir' -iin $names)) {throw 'Unregistered nested bare Git repository.'}
        foreach($entry in $entries) {
            if ($entry.Name -ieq '.git') {
                if ($dir -cne [IO.Path]::GetFullPath($Tree)) {throw 'Unregistered or removed submodule checkout retained.'}
                continue
            }
            if (!$entry.PSIsContainer) {continue}
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint -or $entry.LinkType) {throw 'Unverifiable linked directory in submodule topology.'}
            if (!$approved.Contains($entry.FullName)) {
                if ($folded.Contains($entry.FullName)) {throw 'Ambiguous retained submodule path capitalization.'}
                $pending.Push($entry.FullName)
            }
        }
    }
}
function Assert-SafeSubmodulePath([string]$Relative) {
    if ($Relative -cnotmatch '^[a-zA-Z0-9_ .-]+(/[a-zA-Z0-9_ .-]+)*\z' -or
        @($Relative.Split('/') | Where-Object {
            $_ -match '^ |[. ]$|^\.git$|^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\.|$)'
        }).Count) { throw 'Unsupported submodule path or name.' }
}

function Get-SubmoduleDeclarations([string[]]$Git,[string]$Tree) {
    $null=Get-PlainAbsolutePath (Join-Path $Tree '.gitmodules')
    $query=@('--null','--get-regexp','^submodule\..*\.(path|url)$')
    $indexed=Invoke-PrivateGit ($Git+@('config','--no-includes','--blob',':.gitmodules')+$query)
    $working=Invoke-PrivateGit ($Git+@('config','--no-includes','--file','.gitmodules')+$query)
    if ($indexed.exitCode -or $working.exitCode -or $indexed.output -cne $working.output) {
        throw 'Submodule declarations must match the resolved index.'
    }
    ConvertFrom-SubmoduleDeclarations $indexed.output
}
function ConvertFrom-SubmoduleDeclarations([string]$Raw) {
    foreach ($entry in $Raw.Split([char]0,[StringSplitOptions]::RemoveEmptyEntries)) {
        if ($entry -cnotmatch '\Asubmodule\.(.+)\.(path|url)\r?\n([^\r\n]+)\z') {
            throw 'Unsupported submodule declaration.'
        }
        [pscustomobject]@{Name=$Matches[1]; Key=$Matches[2]; Value=$Matches[3]}
    }
}

function New-SubmoduleProofFailure([string]$Pin,$Failure) {
    if (Test-SubmoduleMergePending $Failure) {return $Failure.Exception}
    if ($Failure.Exception.Data.Contains('issuepilot-submodule-public')) {return $Failure.Exception}
    $reason='Submodule source or commit-range provenance could not be verified.'
    if ($Failure.Exception.Message -cmatch '^Unverified or foreign submodule commit [a-f0-9]{40}\.$') {
        $reason=$Failure.Exception.Message
    } elseif ($Failure.Exception.Message -cin @(
        'Foreign submodule source.',
        'Submodule owner policy is absent or invalid.',
        'Submodule API command timed out.',
        'Private Git command timed out.',
        'Private Git output drain timed out.',
        'Submodule API output drain timed out.',
        'Unexpected submodule API endpoint.',
        'Submodule API process did not start.',
        'Unsupported submodule source or pin. Use canonical GitHub HTTPS.',
        'Submodule default branch changed during authorization.',
        'Submodule ownership or default branch changed during authorization.',
        'Submodule repository owner or default branch could not be verified.',
        'Incomplete submodule commit range metadata.',
        'Incomplete submodule commit range pagination.',
        'Incomplete immutable submodule tree.',
        'Remote submodule declaration evidence is invalid.',
        'Submodule source requires repository-specific approval.',
        'Submodule authorization changed before checkout.',
        'Submodule authorization changed before handover.',
        'Submodule declarations or pins changed before checkout.',
        'Submodule declarations or pins changed before materialization.',
        'Retained dirty or partial submodule checkout.',
        'Verified submodule update failed; retain candidate.',
        'Submodule Git configuration could not be verified.',
        'Submodule metadata overlaps another module.',
        'Unsupported submodule Git metadata.',
        'Submodule Git metadata is outside its worktree registration.',
        'Retained partial submodule initialization.'
    )) { $reason=$Failure.Exception.Message }
    $safePin=if($Pin -cmatch '^[a-f0-9]{40,64}$'){$Pin}else{'unknown'}
    $exception=[InvalidOperationException]::new("Submodule pin ${safePin}: $reason",$Failure.Exception)
    $exception.Data['issuepilot-submodule-infrastructure']=$true
    $exception.Data['issuepilot-submodule-public']=$exception.Message
    return $exception
}
function Get-SubmoduleSource($Pin,[object[]]$Declarations,[string[]]$ApprovedUrls,[switch]$LocalFixture) {
    Assert-SafeSubmodulePath $Pin.Path
    $paths=@($Declarations | Where-Object { $_.Key -ceq 'path' -and $_.Value -ieq $Pin.Path })
    if ($paths.Count -ne 1 -or $paths[0].Value -cne $Pin.Path) {throw 'Gitlink declaration is missing or ambiguous.'}
    $name=$paths[0].Name
    Assert-SafeSubmodulePath $name
    if (@($Declarations | Where-Object { $_.Name -ieq $name -and $_.Key -ceq 'path' }).Count -ne 1){throw 'Submodule name is ambiguous.'}
    $urls=@($Declarations | Where-Object { $_.Name -ieq $name -and $_.Key -ceq 'url' })
    if ($urls.Count -ne 1 -or $urls[0].Name -cne $name -or ($LocalFixture -and $urls[0].Value -cnotin $ApprovedUrls)) {throw 'Submodule source requires repository-specific approval.'}
    $url=$urls[0].Value
    if ($LocalFixture) {
        if (![IO.Path]::IsPathFullyQualified($url)) {throw 'Invalid fixture source.'}
    } elseif ($url -cnotmatch '^https://[a-zA-Z0-9][a-zA-Z0-9.-]*(?::[0-9]{1,5})?/[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*\z' -or $url -match '/\.{1,2}(/|$)') {
        throw 'Unsupported submodule source. Use an approved absolute HTTPS URL.'
    }
    return [pscustomobject]@{Name=$name;Url=$url;Commit=$Pin.Commit;Path=$Pin.Path}
}
function Get-CommitSubmoduleSources([string]$Tree,[string]$Head,[string[]]$ApprovedUrls,[switch]$LocalFixture) {
    if ($Head -cnotmatch '^[a-f0-9]{40,64}$'){throw 'Invalid immutable parent commit.'}
    $git=Get-GuardedCheckoutArguments $Tree
    Assert-SubmoduleGitConfig $git
    $pins=@(Get-SubmodulePins $git $Head)
    if (!$pins.Count){return}
    $raw=Invoke-PrivateGit ($git+@('config','--no-includes','--blob',"${Head}:.gitmodules",'--null','--get-regexp','^submodule\..*\.(path|url)$'))
    if ($raw.exitCode){throw 'Committed submodule declarations could not be read.'}
    $declarations=@(ConvertFrom-SubmoduleDeclarations $raw.output)
    foreach($pin in $pins){try {Get-SubmoduleSource $pin $declarations $ApprovedUrls -LocalFixture:$LocalFixture} catch {throw (New-SubmoduleProofFailure $pin.Commit $_)}}
}
# Inspect verified remote trees through immutable GitHub object metadata;
# no candidate-controlled files, hooks, filters or checkout are used.
function Assert-RemoteSubmoduleChildren($Snapshot,$Owner,[int]$Depth=0,[scriptblock]$ReadMetadata={param($endpoint) Get-SubmoduleGitHubData $endpoint},[scriptblock]$ReadSnapshot={param($url,$pin,$owner) Get-VerifiedSubmoduleSnapshot $url $pin $owner},[switch]$EmitSnapshots) {
    if ($Depth -ge 32 -or $Snapshot.Tree -cnotmatch '^[a-f0-9]{40}$'){throw 'Incomplete or excessively nested submodule tree evidence.'}
    $tree=& $ReadMetadata "repos/$($Snapshot.Repository)/git/trees/$($Snapshot.Tree)?recursive=1"
    if ($tree.sha -cne $Snapshot.Tree -or $tree.truncated -isnot [bool] -or $tree.truncated -or $tree.tree -isnot [array]){throw 'Incomplete immutable submodule tree.'}
    $pins=@(foreach($entry in $tree.tree){
        if ($entry.mode -ceq '160000'){
            if($entry.type -cne 'commit' -or $entry.sha -cnotmatch '^[a-f0-9]{40}$'){throw 'Invalid remote gitlink.'}
            [pscustomobject]@{Commit=$entry.sha;Path=$entry.path}
        }
    })
    if (!$pins.Count){return}
    if ($pins.Count -gt 256){throw 'Submodule tree exceeds safe inspection bound.'}
    $manifest=@($tree.tree|Where-Object {$_.path -ceq '.gitmodules'})
    if($manifest.Count -ne 1 -or $manifest[0].mode -cne '100644' -or $manifest[0].type -cne 'blob' -or $manifest[0].sha -cnotmatch '^[a-f0-9]{40}$'){throw 'Remote submodule declaration blob could not be verified.'}
    $blob=& $ReadMetadata "repos/$($Snapshot.Repository)/git/blobs/$($manifest[0].sha)"
    if($blob.sha -cne $manifest[0].sha -or $blob.encoding -cne 'base64' -or $blob.size -lt 0 -or $blob.size -gt 1048576){throw 'Remote submodule declaration evidence is invalid.'}
    $bytes=[Convert]::FromBase64String($blob.content)
    if($bytes.Length -ne $blob.size){throw 'Remote submodule declaration size differs.'}
    $temp=[IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllBytes($temp,$bytes)
        $raw=Invoke-PrivateGit @('config','--no-includes','--file',$temp,'--null','--get-regexp','^submodule\..*\.(path|url)$')
        if($raw.exitCode){throw 'Remote submodule declarations could not be parsed.'}
        $declarations=@(ConvertFrom-SubmoduleDeclarations $raw.output)
    } finally {[IO.File]::Delete($temp)}
    foreach($pin in $pins){
        try {
            $source=Get-SubmoduleSource $pin $declarations @()
            $child=& $ReadSnapshot $source.Url $source.Commit $Owner
            if($EmitSnapshots){$child}
            Assert-RemoteSubmoduleChildren $child $Owner ($Depth+1) $ReadMetadata $ReadSnapshot -EmitSnapshots:$EmitSnapshots
        } catch {throw (New-SubmoduleProofFailure $pin.Commit $_)}
    }
}
function Assert-SubmoduleCommitSources([string]$Tree,[string]$Head,$Config) {
    try {
        $owner=if ($Config -and $Config.PSObject.Properties['submoduleOwner']) {$Config.submoduleOwner}
        foreach($source in @(Get-CommitSubmoduleSources $Tree $Head)){
            try {
                $snapshot=Get-VerifiedSubmoduleSnapshot $source.Url $source.Commit $owner
                Assert-RemoteSubmoduleChildren $snapshot $owner
            } catch {throw (New-SubmoduleProofFailure $source.Commit $_)}
        }
    } catch {throw (New-SubmoduleProofFailure $Head $_)}
}
# This extra, non-executing ancestry check runs only at final parent merge.
# Reuse the exact committed gitlink/source parser and nested immutable
# GitHub tree reader. An ordinary repository returns no snapshots or network
# lookups. Independent review continues to allow owner-provenance side pins.
function Get-MergeSubmoduleReachability([string]$Checkout,[string]$Head,$Config,[scriptblock]$ReadMetadata={param($endpoint) Get-SubmoduleGitHubData $endpoint}) {
    try{
        $sources=@(Get-CommitSubmoduleSources $Checkout $Head)
        if(!$sources.Count){return}
        $owner=if($Config -and $Config.PSObject.Properties['submoduleOwner']){$Config.submoduleOwner}
        $requireReachable={
            param($url,$pin,$identity)
            Get-VerifiedSubmoduleSnapshot $url $pin $identity $ReadMetadata -RequireDefaultBranchReachable
        }
        foreach($source in $sources){
            try{
                $snapshot=& $requireReachable $source.Url $source.Commit $owner
                $snapshot
                Assert-RemoteSubmoduleChildren $snapshot $owner 0 $ReadMetadata $requireReachable -EmitSnapshots
            }catch{throw (New-SubmoduleProofFailure $source.Commit $_)}
        }
    }catch{throw (New-SubmoduleProofFailure $Head $_)}
}
# Recheck every recursively verified default tip after the normal guarded
# checkout and before the final exact parent PR check. If a tip moved, the
# status-only worker re-evaluates it next scan rather than trusting stale proof.
function Assert-MergeSubmoduleDefaultsCurrent([object[]]$Snapshots,$Config,[scriptblock]$ReadMetadata={param($endpoint) Get-SubmoduleGitHubData $endpoint}) {
    if(!$Snapshots.Count){return}
    $owner=if($Config -and $Config.PSObject.Properties['submoduleOwner']){$Config.submoduleOwner}
    foreach($snapshot in $Snapshots){
        try{
            if(!$owner -or $snapshot.Repository -cnotmatch '^[A-Za-z0-9-]{1,39}/[A-Za-z0-9_.-]{1,100}$' -or
                $snapshot.Pin -cnotmatch '^[a-f0-9]{40}$' -or $snapshot.Base -cnotmatch '^[a-f0-9]{40}$' -or
                ($snapshot.RepositoryId -isnot [int] -and $snapshot.RepositoryId -isnot [long]) -or $snapshot.RepositoryId -le 0 -or
                $snapshot.Default -isnot [string] -or [string]::IsNullOrWhiteSpace($snapshot.Default)){
                throw 'Invalid verified submodule merge snapshot.'
            }
            $info=& $ReadMetadata "repos/$($snapshot.Repository)"
            if($info.full_name -cne $snapshot.Repository -or $info.id -ne $snapshot.RepositoryId -or
                $info.owner.id -ne $owner.id -or $info.owner.login -ine $owner.login){
                throw 'Submodule repository owner or default branch could not be verified.'
            }
            if($info.default_branch -cne $snapshot.Default){
                throw (New-SubmoduleMergePending $snapshot.Repository $snapshot.Pin -RefChanged)
            }
            $encoded=[uri]::EscapeDataString($snapshot.Default)
            $ref=& $ReadMetadata "repos/$($snapshot.Repository)/git/ref/heads/$encoded"
            if($ref.ref -cne "refs/heads/$($snapshot.Default)" -or $ref.object.type -cne 'commit' -or $ref.object.sha -cnotmatch '^[a-f0-9]{40}$'){
                throw 'Invalid submodule default-branch tip.'
            }
            $latestInfo=& $ReadMetadata "repos/$($snapshot.Repository)"
            if($latestInfo.full_name -cne $snapshot.Repository -or $latestInfo.id -ne $snapshot.RepositoryId -or
                $latestInfo.owner.id -ne $owner.id -or $latestInfo.owner.login -ine $owner.login -or
                $latestInfo.default_branch -isnot [string] -or [string]::IsNullOrWhiteSpace($latestInfo.default_branch)){
                throw 'Submodule repository owner or default branch could not be verified.'
            }
            if($latestInfo.default_branch -cne $snapshot.Default){
                throw (New-SubmoduleMergePending $snapshot.Repository $snapshot.Pin -RefChanged)
            }
            if($ref.object.sha -cne $snapshot.Base){
                throw (New-SubmoduleMergePending $snapshot.Repository $snapshot.Pin -RefChanged)
            }
        }catch{throw (New-SubmoduleProofFailure $snapshot.Pin $_)}
    }
}
function Assert-SubmoduleGitConfig([string[]]$Git) {
    # The worker supplies hooksPath, disables recursion and leaves LFS filters
    # for the isolated build. Reject other executable or URL-rewriting config.
    $pattern='^(url\..*\.(insteadof|pushinsteadof)|include\.path|includeif\..*\.path|diff\.(external|.*\.(command|textconv))|merge\..*\.driver|filter\..*|core\.(alternaterefscommand|gitproxy)|remote\..*\.(uploadpack|vcs|promisor)|extensions\.partialclone|http\..*\.(followredirects|sslverify|curloptresolve)|credential\..*\.helper)$'
    $capture=Invoke-NativeCaptured git ($Git+@('config','--name-only','--get-regexp',$pattern))
    if ($capture.exitCode -notin 0,1 -or @($capture.lines | Where-Object {
        $_ -cnotmatch '^(filter\.lfs\.(process|clean|smudge|required)|diff\.astextplain\.textconv)$'
    }).Count) {
        throw 'Submodule Git configuration could not be verified.'
    }
}

function Assert-CompleteSubmoduleCheckout([string[]]$Git,[switch]$ChangingPin) {
    $status=@('status','--porcelain','--untracked-files=all','--ignore-submodules=all')
    if ($ChangingPin) { $status+='--ignored=matching' }
    $files=Invoke-PrivateGit ($Git+@('ls-files','-v','-z'))
    if ($files.exitCode -or $files.output -cmatch '(^|\x00)[a-zS] ' -or (Invoke-Checked git ($Git+$status))) {
        throw 'Retained dirty or partial submodule checkout.'
    }
}

function Assert-SubmoduleDestinations([string]$Child,[string]$Metadata) {
    foreach ($destination in @($Child,$Metadata)) {
        $cursor=$destination
        while (!(Get-Item -LiteralPath $cursor -Force -ErrorAction SilentlyContinue)) {
            $parent=Split-Path -Parent $cursor
            if (!$parent -or $parent -ceq $cursor){throw 'Submodule destination ancestry is unavailable.'}
            $cursor=$parent
        }
        $null=Get-PlainAbsolutePath $cursor
        if (!(Get-Item -LiteralPath $cursor -Force).PSIsContainer){throw 'Submodule destination prefix is not a directory.'}
    }
}
function Assert-FreshSubmoduleDestination([string]$Child,[string]$Metadata) {
    Assert-SubmoduleDestinations $Child $Metadata
    if ((Test-Path -LiteralPath $Metadata) -or
        ((Test-Path -LiteralPath $Child) -and @(Get-ChildItem -LiteralPath $Child -Force).Count)) {
        throw 'Retained partial submodule initialization.'
    }
}
function Update-PinnedSubmodules(
    [string]$Tree,[string[]]$ApprovedUrls,[string]$ExpectedHead,
    [switch]$VerifyOnly,[switch]$LocalFixture,$Owner,[switch]$LocalRecheck,[switch]$Nested,$VerifiedIdentities
) {
    if ($LocalRecheck -and !$VerifyOnly){throw 'Local recheck cannot initialize or fetch.'}
    $protocol=if ($LocalFixture) {'file'} else {'https'}
    $options=@('--literal-pathspecs','--no-replace-objects','-c','core.hooksPath=/dev/null','-c','core.fsmonitor=false',
        '-c','submodule.recurse=false','-c','fetch.recurseSubmodules=false','-c','diff.ignoreSubmodules=dirty',
        '-c','submodule.alternateLocation=no','-c','credential.helper=','-c','core.askPass=',
        '-c','protocol.allow=never','-c',"protocol.$protocol.allow=always",
        '-c','maintenance.auto=false','-c','gc.auto=0',
        '-c','http.followRedirects=false','-c','http.sslVerify=true','-c','init.templateDir=',
        '-c','diff.astextplain.textconv=','-c','filter.lfs.process=','-c','filter.lfs.clean=','-c','filter.lfs.smudge=','-c','filter.lfs.required=false')
    $git=@('-C',$Tree)+$options
    Assert-GuardedCheckoutPopulation $Tree
    $identity=Get-AuthorizedCheckoutIdentity $Tree -Submodule:$Nested
    if ($Nested -and $null -ne $VerifiedIdentities) {
        if ($LocalRecheck) {
            if (!$VerifiedIdentities.ContainsKey($identity.Tree)){throw 'New submodule registration appeared during local verification.'}
            Assert-AuthorizedCheckoutIdentity $Tree $VerifiedIdentities[$identity.Tree]
        } else {
            $VerifiedIdentities.Add($identity.Tree,$identity)
        }
    }
    $fingerprint=Get-CheckoutSubmoduleFingerprint $Tree
    $pins=@(Get-SubmodulePins $git)
    if ($ExpectedHead) {
        if ((Invoke-Checked git ($git+@('rev-parse','HEAD'))) -cne $ExpectedHead) {throw 'Submodule verification requires the exact candidate commit.'}
        $committed=@(Get-SubmodulePins $git $ExpectedHead)
        $committedKeys=@($committed|ForEach-Object {"$($_.Commit) $($_.Path)"}|Sort-Object)
        $indexedKeys=@($pins|ForEach-Object {"$($_.Commit) $($_.Path)"}|Sort-Object)
        if (($committedKeys -join "`n") -cne ($indexedKeys -join "`n") -or
            (Invoke-NativeCaptured git ($git+@('diff-index','--cached','--quiet',$ExpectedHead,'--','.gitmodules'))).exitCode) {
            throw 'Submodule declaration or pin differs from the committed candidate.'
        }
    }
    Assert-SubmoduleTopology $Tree $pins
    if (!$pins.Count) { return }

    $null=Get-PlainAbsolutePath $Tree
    Assert-SubmoduleGitConfig $git
    $declarations=@(Get-SubmoduleDeclarations $git $Tree)
    $gitDir=Get-PlainAbsolutePath (Invoke-Checked git ($git+@('rev-parse','--absolute-git-dir')))
    foreach ($pin in $pins) {
        try {
            $source=Get-SubmoduleSource $pin $declarations $ApprovedUrls -LocalFixture:$LocalFixture
            $name=$source.Name
            $url=$source.Url
            $snapshot=$null
            if (!$LocalFixture -and !$LocalRecheck) {
                $snapshot=Get-VerifiedSubmoduleSnapshot $url $pin.Commit $Owner
            }
            $child=Join-Path $Tree $pin.Path
            $metadata=Join-Path $gitDir "modules/$name"
            $parent=Split-Path -Parent $metadata
            while ($parent -ine (Join-Path $gitDir 'modules')) {
                if (Test-Path -LiteralPath (Join-Path $parent 'HEAD')) {
                    throw 'Submodule metadata overlaps another module.'
                }
                $parent=Split-Path -Parent $parent
            }
            # Check even missing destinations' existing ancestors before Git writes.
            Assert-SubmoduleDestinations $child $metadata
            $childGit=@('-C',$child)+$options
            $pointer=Get-Item -LiteralPath (Join-Path $child '.git') -Force -ErrorAction SilentlyContinue
            $current=''
            $childIdentity=$null
            if ($pointer) {
                if ($pointer.PSIsContainer -or $pointer.LinkType -or ($pointer.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    throw 'Unsupported submodule Git metadata.'
                }
                $line=(Get-Content -LiteralPath $pointer.FullName -Raw).TrimEnd("`r","`n")
                if (!$line.StartsWith('gitdir: ') -or [IO.Path]::GetFullPath($line.Substring(8),$child) -cne [IO.Path]::GetFullPath($metadata)) {
                    throw 'Submodule Git metadata is outside its worktree registration.'
                }
                $null=Get-PlainAbsolutePath $metadata
                $childIdentity=Get-AuthorizedCheckoutIdentity $child -Submodule
                $current=Invoke-Checked git ($childGit+@('rev-parse','--verify','HEAD'))
                Assert-RetainedSubmodule $child $childGit $childIdentity $current $pin.Commit $url
            } else {Assert-FreshSubmoduleDestination $child $metadata}

            if (!$LocalFixture -and !$LocalRecheck) { $before=Get-VerifiedSubmoduleSnapshot $url $pin.Commit $Owner; if ($before.Base -cne $snapshot.Base -or $before.Default -cne $snapshot.Default -or $before.Repository -cne $snapshot.Repository -or $before.RepositoryId -ne $snapshot.RepositoryId) {throw 'Submodule authorization changed before checkout.'} }
            if (!$LocalFixture -and !$VerifyOnly -and $current -cne $pin.Commit) {Assert-RemoteSubmoduleChildren $before $Owner}
            Assert-AuthorizedCheckoutIdentity $Tree $identity
            Assert-GuardedCheckoutPopulation $Tree
            if ((Get-CheckoutSubmoduleFingerprint $Tree) -cne $fingerprint) {throw 'Submodule declarations or pins changed before checkout.'}
            if ($pointer) {
                Assert-RetainedSubmodule $child $childGit $childIdentity $current $pin.Commit $url
            } else {Assert-FreshSubmoduleDestination $child $metadata}
            if ($current -cne $pin.Commit) {
                if ($VerifyOnly) { throw 'Submodule checkout does not match its pin.' }
                if ($current -and (Invoke-NativeCaptured git ($childGit+@('cat-file','-e',"$($pin.Commit)^{commit}"))).exitCode) {
                    $null=Invoke-Checked git ($childGit+@('fetch','--no-tags','--no-recurse-submodules','--no-write-fetch-head','--',$url,$pin.Commit))
                }
                # Scope initialization to one verified path. Descend only after
                # reading and authorizing that commit's own gitlinks and URLs.
                $update=@('submodule','update','--init','--checkout')
                if ($current) { $update+='--no-fetch' }
                $registration=@('-c',"submodule.$name.url=$url",'-c',"submodule.$name.active=true")
                # Git resolves submodule update from an index. Give it a private
                # snapshot of the already authorized pins, never the live index.
                Assert-AuthorizedCheckoutIdentity $Tree $identity
                Assert-GuardedCheckoutPopulation $Tree
                if ((Get-CheckoutSubmoduleFingerprint $Tree) -cne $fingerprint) {throw 'Submodule declarations or pins changed before materialization.'}
                $privateIndex=Join-Path $gitDir ('issuepilot-index-'+[guid]::NewGuid().ToString('N'))
                if ($env:GIT_INDEX_FILE) {throw 'Unexpected alternate Git index.'}
                try {
                    [IO.File]::Copy((Join-Path $gitDir 'index'),$privateIndex,$false)
                    if ((Get-CheckoutSubmoduleFingerprint $Tree $privateIndex) -cne $fingerprint) {throw 'Private index differs from the authorized submodule snapshot.'}
                    Assert-SubmoduleGitConfig $git
                    if ($pointer) {
                        Assert-RetainedSubmodule $child $childGit $childIdentity $current $pin.Commit $url
                    } else {Assert-FreshSubmoduleDestination $child $metadata}
                    $updated=Invoke-PrivateGit ($git+$registration+$update+@('--',$pin.Path)) $privateIndex
                    if($updated.exitCode){throw 'Verified submodule update failed; retain candidate.'}
                } finally {
                    [IO.File]::Delete($privateIndex)
                }
                Assert-SubmoduleGitConfig $childGit
                Assert-SubmoduleOrigin $childGit $url
                Assert-CompleteSubmoduleCheckout $childGit
            }
            Update-PinnedSubmodules $child $ApprovedUrls $pin.Commit -VerifyOnly:$VerifyOnly -LocalFixture:$LocalFixture -Owner $Owner -LocalRecheck:$LocalRecheck -Nested -VerifiedIdentities $VerifiedIdentities
            if (!$LocalFixture -and !$LocalRecheck) {
                $checked=Get-VerifiedSubmoduleSnapshot $url $pin.Commit $Owner
                if ($checked.Base -cne $snapshot.Base -or $checked.Default -cne $snapshot.Default -or $checked.Repository -cne $snapshot.Repository -or $checked.RepositoryId -ne $snapshot.RepositoryId) {
                    throw 'Submodule authorization changed before handover.'
                }
            }
        } catch {throw (New-SubmoduleProofFailure $pin.Commit $_)}
    }
    Assert-AuthorizedCheckoutIdentity $Tree $identity
    Assert-GuardedCheckoutPopulation $Tree
    if ((Get-CheckoutSubmoduleFingerprint $Tree) -cne $fingerprint) {throw 'Submodule declarations or pins changed during preparation.'}
}

function Prepare-WorktreeSubmodules([string]$Tree,$Config,[string]$ExpectedHead,[switch]$VerifyOnly) {
    try {
        $owner=if ($Config -and $Config.PSObject.Properties['submoduleOwner']) {$Config.submoduleOwner}
        Assert-GuardedCheckoutPopulation $Tree
        $verified=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        Update-PinnedSubmodules $Tree @() $ExpectedHead -VerifyOnly:$VerifyOnly -Owner $owner -VerifiedIdentities $verified
        # No remote requests or child fetches follow this final recursive local
        # verification. A changed earlier child cannot be hidden by sibling
        # provenance lookups or by the last metadata refresh.
        Update-PinnedSubmodules $Tree @() $ExpectedHead -VerifyOnly -Owner $owner -LocalRecheck -VerifiedIdentities $verified
        foreach($entry in $verified.Values){Assert-AuthorizedCheckoutIdentity $entry.Tree $entry}
    } catch {
        $failure=[InvalidOperationException]::new("Submodule infrastructure preparation failed. $($_.Exception.Message)")
        $failure.Data['issuepilot-submodule-infrastructure']=$true
        $failure.Data['issuepilot-submodule-public']=if ($_.Exception.Data.Contains('issuepilot-submodule-public')) {
            [string]$_.Exception.Data['issuepilot-submodule-public']
        } else { 'Submodule infrastructure preparation stopped. Inspect the retained candidate and trusted metadata before retrying.' }
        throw $failure
    }
}

function Test-SubmoduleInfrastructureError($Failure) {
    return $Failure.Exception.Data.Contains('issuepilot-submodule-infrastructure')
}

function Get-SubmodulePublicReason($Failure,[string]$Repository,[string]$Branch) {
    $reason=if ($Failure.Exception.Data.Contains('issuepilot-submodule-public')) {
        [string]$Failure.Exception.Data['issuepilot-submodule-public']
    } else {'Submodule preparation stopped; inspect the retained candidate.'}
    if($Repository -cmatch '^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$' -and $Branch -cmatch '^readypilot/issue-[0-9]{1,12}$'){
        return "Repository $Repository; branch $Branch. $reason"
    }
    return $reason
}
# Enumerate only registrations already verified by Prepare-WorktreeSubmodules.
function Get-VerifiedSubmoduleRoots([string]$Tree,[string]$Head) {
    foreach($pin in @(Get-SubmodulePins (Get-GuardedCheckoutArguments $Tree) $Head)) {
        $child=Get-PlainAbsolutePath (Join-Path $Tree $pin.Path)
        if ((Invoke-Checked git @('-C',$child,'rev-parse','HEAD')) -cne $pin.Commit) {
            throw 'Verified submodule identity changed before candidate check.'
        }
        $child
        Get-VerifiedSubmoduleRoots $child $pin.Commit
    }
}
# The dispatcher establishes the authorized HEAD/merge parent, never the
# candidate's own current HEAD at retry time. A merge also binds its exact
# staged gitlinks and declaration blob before the first writable attempt.
function Get-CheckoutSubmoduleFingerprint([string]$Tree,[string]$Index) {
    $git=Get-GuardedCheckoutArguments $Tree
    Assert-SubmoduleGitConfig $git
    $pins=@(Get-SubmodulePins $git -Index $Index | ForEach-Object {"$($_.Commit) $($_.Path)"} | Sort-Object)
    $metadata=if($Index){Invoke-PrivateGit ($git+@('ls-files','--stage','--','.gitmodules')) $Index}else{Invoke-NativeCaptured git ($git+@('ls-files','--stage','--','.gitmodules'))}
    if($metadata.exitCode){throw 'Could not read submodule declaration.'}
    $declaration=$metadata.output
    $working=Join-Path $Tree '.gitmodules'
    $workingHash=if(Test-Path -LiteralPath $working) {
        $null=Get-PlainAbsolutePath $working
        (Get-FileHash -LiteralPath $working -Algorithm SHA256).Hash
    } else {''}
    return ((@($pins)+@($declaration,$workingHash)) -join "`n")
}
function Get-AuthorizedCheckoutIdentity([string]$Tree,[switch]$Submodule) {
    $path=Get-PlainAbsolutePath $Tree
    $git=Get-GuardedCheckoutArguments $path
    Assert-SubmoduleGitConfig $git
    $top=Get-PlainAbsolutePath (Invoke-Checked git ($git+@('rev-parse','--show-toplevel')))
    if($top -cne $path){throw 'Checkout top-level identity changed.'}
    $gitDir=Get-PlainAbsolutePath (Invoke-Checked git ($git+@('rev-parse','--absolute-git-dir')))
    $commonDir=Get-PlainAbsolutePath (Invoke-Checked git ($git+@('rev-parse','--path-format=absolute','--git-common-dir')))
    $forward=Get-PlainAbsolutePath (Join-Path $path '.git')
    $reverse=''
    if (Test-Path -LiteralPath $forward -PathType Leaf) {
        $pointer=[IO.File]::ReadAllText($forward).TrimEnd("`r","`n")
        if (!$pointer.StartsWith('gitdir: ') -or
            (Get-PlainAbsolutePath ([IO.Path]::GetFullPath($pointer.Substring(8),$path))) -cne $gitDir) {throw 'Invalid forward worktree registration.'}
        if ($Submodule) {
            if ($gitDir -cne $commonDir) {throw 'Unexpected linked worktree in submodule.'}
            $configured=Invoke-Checked git ($git+@('config','--local','--get','core.worktree'))
            $reverse=Get-PlainAbsolutePath ([IO.Path]::GetFullPath($configured,$gitDir))
            if ($reverse -cne $path) {throw 'Submodule reverse worktree registration changed.'}
        } else {
            $reverseFile=Get-PlainAbsolutePath (Join-Path $gitDir 'gitdir')
            $reverse=Get-PlainAbsolutePath ([IO.File]::ReadAllText($reverseFile).TrimEnd("`r","`n"))
            if ($reverse -cne $forward -or (Split-Path -Parent $gitDir) -cne (Join-Path $commonDir 'worktrees')) {throw 'Invalid reverse worktree registration.'}
        }
    } elseif ($forward -cne $gitDir -or $gitDir -cne $commonDir) {throw 'Standalone checkout registration is invalid.'}
    $headFile=Get-PlainAbsolutePath (Join-Path $gitDir 'HEAD')
    return [pscustomobject]@{
        Tree=$path; GitDir=$gitDir; CommonDir=$commonDir
        Forward=$forward; Reverse=$reverse; Submodule=[bool]$Submodule; ResolvedHead=(Invoke-Checked git ($git+@('rev-parse','HEAD'))); HeadIdentity=(Get-FileHash -LiteralPath $headFile -Algorithm SHA256).Hash
    }
}
function Assert-AuthorizedCheckoutIdentity([string]$Tree,$Authorization) {
    if(!$Authorization){throw 'Missing checkout authorization.'}
    $current=Get-AuthorizedCheckoutIdentity $Tree -Submodule:([bool]$Authorization.Submodule)
    if($current.Tree -cne $Authorization.Tree -or $current.GitDir -cne $Authorization.GitDir -or
        $current.CommonDir -cne $Authorization.CommonDir -or $current.Forward -cne $Authorization.Forward -or
        $current.Reverse -cne $Authorization.Reverse -or $current.ResolvedHead -cne $Authorization.ResolvedHead -or $current.HeadIdentity -cne $Authorization.HeadIdentity){throw 'Checkout registration or symbolic HEAD changed after authorization.'}
}
function Get-NestedCheckoutIdentities([string]$Tree,[string]$Head) {
    foreach ($child in @(Get-VerifiedSubmoduleRoots $Tree $Head)) {
        Get-AuthorizedCheckoutIdentity $child -Submodule
    }
}
function Assert-NestedCheckoutIdentities([string]$Tree,$Authorization) {
    $head=if ($Authorization.MergeHead){''}else{$Authorization.Head}
    $actual=@(Get-VerifiedSubmoduleRoots $Tree $head)
    if ($actual.Count -ne $Authorization.Children.Count){throw 'Authorized submodule topology changed.'}
    foreach($entry in $Authorization.Children){
        if($entry.Tree -cnotin $actual){throw 'Authorized submodule registration disappeared.'}
        Assert-AuthorizedCheckoutIdentity $entry.Tree $entry
    }
}
function New-AgentCheckoutAuthorization([string]$Tree,[string]$Head,[string]$MergeHead,[switch]$BeforePopulation) {
    try {
        if (!$Head) {throw 'Missing trusted checkout HEAD.'}
        $identity=Get-AuthorizedCheckoutIdentity $Tree
        $fingerprint=if($MergeHead){Get-CheckoutSubmoduleFingerprint $Tree}else{''}
        $children=@()
        if (!$BeforePopulation) {
            $children=@(Get-NestedCheckoutIdentities $Tree $(if($MergeHead){''}else{$Head}))
        }
        return [pscustomobject]@{Tree=$identity.Tree;GitDir=$identity.GitDir;CommonDir=$identity.CommonDir;Forward=$identity.Forward;Reverse=$identity.Reverse;Submodule=$false;ResolvedHead=$identity.ResolvedHead;HeadIdentity=$identity.HeadIdentity;Head=$Head;MergeHead=$MergeHead;Fingerprint=$fingerprint;Children=$children}
    } catch {throw (New-GuardedCheckoutFailure $_)}
}
# MERGE_HEAD is a file, not a porcelain single-ref lookup. Git permits
# octopus merges; authorization permits exactly one independently verified parent.
function Get-ExactMergeHead([string]$Tree) {
    $dir=Get-PlainAbsolutePath (Invoke-Checked git ((Get-GuardedCheckoutArguments $Tree)+@('rev-parse','--absolute-git-dir')))
    $path=Join-Path $dir 'MERGE_HEAD'
    if (!(Test-Path -LiteralPath $path)) {return ''}
    $null=Get-PlainAbsolutePath $path
    $record=[Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($path))
    if ($record -cnotmatch '\A([a-f0-9]{40}|[a-f0-9]{64})\r?\n\z') {throw 'Malformed or multiple merge parents.'}
    return $Matches[1]
}
function Assert-AgentWorktreeSubmodules([string]$Tree,$Config,$Authorization) {
    try {
        Assert-AuthorizedCheckoutIdentity $Tree $Authorization
        $git=Get-GuardedCheckoutArguments $Tree
        Assert-SubmoduleGitConfig $git
        $actual=Invoke-Checked git ($git+@('rev-parse','HEAD'))
        $merge=Get-ExactMergeHead $Tree
        if ($actual -cne $Authorization.Head) {throw 'Agent checkout HEAD changed after authorization.'}
        Assert-NestedCheckoutIdentities $Tree $Authorization
        if ($Authorization.MergeHead) {
            if ($merge -cne $Authorization.MergeHead -or
                (Get-CheckoutSubmoduleFingerprint $Tree) -cne $Authorization.Fingerprint) {throw 'Authorized merge parents or submodule snapshot changed.'}
            Prepare-WorktreeSubmodules $Tree $Config -VerifyOnly
            if ((Get-CheckoutSubmoduleFingerprint $Tree) -cne $Authorization.Fingerprint) {throw 'Authorized merge snapshot changed during verification.'}
        } else {
            if ($merge) {throw 'Unexpected merge state in authorized checkout.'}
            Prepare-WorktreeSubmodules $Tree $Config $Authorization.Head -VerifyOnly
        }
        Assert-AuthorizedCheckoutIdentity $Tree $Authorization
        Assert-NestedCheckoutIdentities $Tree $Authorization
        Assert-GuardedCheckoutPopulation $Tree
        $lastMerge=Get-ExactMergeHead $Tree
        if ((Invoke-Checked git ($git+@('rev-parse','HEAD'))) -cne $Authorization.Head -or
            $lastMerge -cne $merge) {throw 'Checkout authorization changed during verification.'}
    } catch {throw (New-GuardedCheckoutFailure $_)}
}
function New-GuardedCheckoutFailure($Failure) {
    if ($Failure.Exception.Data.Contains('issuepilot-submodule-infrastructure')) {return $Failure.Exception}
    $result=[InvalidOperationException]::new('Guarded checkout stopped before agent handover. Inspect the retained candidate.', $Failure.Exception)
    $result.Data['issuepilot-submodule-infrastructure']=$true
    $result.Data['issuepilot-submodule-public']=$result.Message
    return $result
}
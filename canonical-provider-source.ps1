# Additive source resolver. Not called by any execution gate until separately
# reviewed/enrolled. Inputs must come from trusted dispatcher configuration.
. "$PSScriptRoot/phase-report.ps1"

function Assert-CanonicalProviderPath([string]$Path) {
    if($Path -cnotmatch '\A[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*\z' -or $Path.Length -gt 160 -or
        @($Path.Split('/')|Where-Object {$_ -in '.','..','.git' -or $_ -match '\.$|^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\.|$)'}).Count){
        throw 'Unsafe registered provider path.'
    }
}
function Invoke-CanonicalProviderApi([string]$Endpoint,[string]$Projection,[int]$Limit) {
    # Existing canonical gh transport uses github.com, bounded process lifetime,
    # and logs neither response bodies nor credentials.
    $capture=Invoke-ObservedSubmoduleApi $Endpoint @('--jq',$Projection)
    if($capture.exitCode -ne 0 -or $capture.output -isnot [string] -or $capture.output.Length -gt $Limit){throw 'Canonical provider source unavailable.'}
    ConvertFrom-UniquePhaseJson $capture.output
}
function Get-CanonicalProviderDefault([string]$Repository) {
    if($Repository -cnotmatch '\A[A-Za-z0-9-]+/[A-Za-z0-9_.-]+\z' -or $Repository.Split('/')[1] -in '.','..'){throw 'Unsafe registered repository.'}
    $metadata=Invoke-CanonicalProviderApi "repos/$Repository" '{full_name,default_branch}' 1024
    if($metadata.full_name -isnot [string] -or $metadata.full_name -ine $Repository -or $metadata.default_branch -isnot [string] -or
        $metadata.default_branch -cnotmatch '\A[A-Za-z0-9_][A-Za-z0-9_./-]{0,180}\z' -or
        $metadata.default_branch -match '\.\.|//|(^|/)\.|\.lock(/|$)|[./]$'){throw 'Canonical default branch identity unavailable.'}
    $branch=$metadata.default_branch
    $encoded=($branch.Split('/')|ForEach-Object {[uri]::EscapeDataString($_)}) -join '/'
    $ref=Invoke-CanonicalProviderApi "repos/$Repository/git/ref/heads/$encoded" '{ref,object:{type:.object.type,sha:.object.sha}}' 1024
    if($ref.ref -isnot [string] -or $ref.ref -cne "refs/heads/$branch" -or $ref.object.type -isnot [string] -or
        $ref.object.type -cne 'commit' -or $ref.object.sha -isnot [string] -or $ref.object.sha -cnotmatch '\A[a-f0-9]{40}\z'){throw 'Canonical default commit identity unavailable.'}
    [pscustomobject]@{repository=$Repository.ToLowerInvariant();branch=$branch;head=$ref.object.sha}
}
function Get-CanonicalProviderBlob([string]$Repository,[string]$RootTree,[string]$Path) {
    Assert-CanonicalProviderPath $Path
    $tree=$RootTree;$segments=$Path.Split('/')
    for($i=0;$i -lt $segments.Count;$i++){
        $segment=$segments[$i]
        # Path vocabulary excludes quotes/backslashes, so the fixed JSON
        # projection cannot turn a registered path into an arbitrary jq query.
        $projection='{sha,truncated,entries:[.tree[]|select(.path=="'+$segment+'")|{path,mode,type,sha,size}]}'
        $page=Invoke-CanonicalProviderApi "repos/$Repository/git/trees/$tree" $projection 4096
        if($page.sha -isnot [string] -or $page.sha -cne $tree -or $page.truncated -isnot [bool] -or $page.truncated -or
            $page.entries -isnot [array] -or $page.entries.Count -ne 1){throw 'Canonical provider tree incomplete or ambiguous.'}
        $entry=$page.entries[0]
        if($entry.path -isnot [string] -or $entry.path -cne $segment -or $entry.sha -isnot [string] -or
            $entry.sha -cnotmatch '\A[a-f0-9]{40}\z' -or $entry.mode -isnot [string] -or $entry.type -isnot [string]){throw 'Canonical provider tree entry invalid.'}
        if($i -lt $segments.Count-1){
            if($entry.mode -cne '040000' -or $entry.type -cne 'tree'){throw 'Provider parent is not an ordinary tree.'}
            $tree=$entry.sha
        }else{
            if($entry.mode -cnotin '100644','100755' -or $entry.type -cne 'blob' -or
                ($entry.size -isnot [int] -and $entry.size -isnot [long]) -or $entry.size -lt 1 -or $entry.size -gt 262144){throw 'Provider is not a bounded ordinary blob.'}
        }
    }
    $blob=Invoke-CanonicalProviderApi "repos/$Repository/git/blobs/$($entry.sha)" '{sha,size,encoding,content}' 400000
    if($blob.sha -isnot [string] -or $blob.sha -cne $entry.sha -or
        ($blob.size -isnot [int] -and $blob.size -isnot [long]) -or $blob.size -ne $entry.size -or
        $blob.encoding -isnot [string] -or $blob.encoding -cne 'base64' -or $blob.content -isnot [string]){throw 'Canonical provider blob metadata mismatch.'}
    $bytes=[Convert]::FromBase64String($blob.content)
    $header=[Text.Encoding]::ASCII.GetBytes("blob $($bytes.Length)"+[char]0)
    $hash=[Convert]::ToHexString([Security.Cryptography.SHA1]::HashData([byte[]]($header+$bytes))).ToLowerInvariant()
    if($bytes.Length -ne $entry.size -or $hash -cne $entry.sha){throw 'Canonical provider Git blob bytes mismatch.'}
    [pscustomobject]@{path=$Path;blob=$hash;mode=$entry.mode;sha256=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant();bytes=$bytes}
}
function Assert-CanonicalProviderBundle($Bundle,[string[]]$ExcludedRoots) {
    # Execute only a separately enrolled, protected bundle. This check is
    # intended immediately before/after execution by a future opted-in gate.
    $root=Get-PlainAbsolutePath $Bundle.directory
    foreach($excluded in $ExcludedRoots){
        if((Test-PathContainedIn $root $excluded) -or (Test-PathContainedIn $excluded $root)){throw 'Provider bundle overlaps mutable root.'}
    }
    $live=Get-CanonicalProviderDefault $Bundle.repository
    if($live.head -cne $Bundle.defaultHead -or $live.branch -cne $Bundle.defaultBranch){throw 'Canonical provider bundle is stale.'}
    # Reject unexpected entries and reparse points before inspecting each
    # declared file. No recursive traversal through a candidate-controlled link.
    $expected=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach($file in $Bundle.files){Assert-CanonicalProviderPath $file.path;if(!$expected.Add($file.path)){throw 'Duplicate bundle path.'}}
    $pending=[Collections.Generic.Stack[string]]::new();$pending.Push($root);$entries=0
    while($pending.Count){
        $dir=$pending.Pop()
        foreach($item in Get-ChildItem -LiteralPath $dir -Force -ErrorAction Stop){
            if(++$entries -gt 80){throw 'Unexpected provider bundle entries.'}
            $null=Get-PlainAbsolutePath $item.FullName
            $relative=[IO.Path]::GetRelativePath($root,$item.FullName).Replace('\','/')
            if($item.PSIsContainer){
                if(!@($expected|Where-Object {$_.StartsWith($relative+'/',[StringComparison]::Ordinal)}).Count){throw 'Unexpected provider bundle directory.'}
                $pending.Push($item.FullName)
            }elseif(!$expected.Contains($relative)){throw 'Unexpected provider bundle file.'}
        }
    }
    foreach($file in $Bundle.files){
        Assert-CanonicalProviderPath $file.path
        $path=Get-PlainAbsolutePath (Join-Path $root $file.path)
        if(!(Test-PathContainedIn $path $root) -or !(Test-Path -LiteralPath $path -PathType Leaf) -or
            (Get-Item -LiteralPath $path).Length -ne $file.size -or
            (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $file.sha256){throw 'Canonical provider bundle bytes changed.'}
    }
    $entry=Get-PlainAbsolutePath (Join-Path $root $Bundle.entrypoint)
    if($entry -cne $Bundle.script){throw 'Canonical provider entrypoint changed.'}
    $entry
}
function New-CanonicalProviderBundle([string]$Repository,[string]$Entrypoint,[string[]]$Helpers,[string]$Tree,[string]$Head,[string]$TrustedRoot,[string[]]$ExcludedRoots) {
    # Repository, paths and TrustedRoot are explicitly trusted registration
    # inputs, not discovered inside the candidate or an issue.
    $paths=@($Entrypoint)+@($Helpers)
    if($Entrypoint -cnotmatch '\.ps1\z' -or $paths.Count -gt 8 -or $Head -cnotmatch '\A[a-f0-9]{40}\z'){throw 'Invalid canonical provider registration.'}
    $names=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach($p in $paths){Assert-CanonicalProviderPath $p;if(!$names.Add($p)){throw 'Duplicate registered provider path.'}}
    $root=Get-PlainAbsolutePath $TrustedRoot
    $candidate=Get-PlainAbsolutePath $Tree
    $excluded=@($candidate)+@($ExcludedRoots)
    foreach($x in $excluded){if((Test-PathContainedIn $root $x) -or (Test-PathContainedIn $x $root)){throw 'Trusted provider root overlaps mutable root.'}}
    if(!(Test-Path -LiteralPath $root -PathType Container) -or (Invoke-GuardedCheckoutGit $candidate @('rev-parse','HEAD')) -cne $Head){throw 'Candidate identity unavailable.'}
    $default=Get-CanonicalProviderDefault $Repository
    $commit=Invoke-CanonicalProviderApi "repos/$Repository/git/commits/$($default.head)" '{sha,tree:{sha:.tree.sha}}' 1024
    if($commit.sha -isnot [string] -or $commit.sha -cne $default.head -or $commit.tree.sha -isnot [string] -or $commit.tree.sha -cnotmatch '\A[a-f0-9]{40}\z'){throw 'Canonical provider commit invalid.'}
    $sources=@();$size=0
    foreach($p in $paths){
        $source=Get-CanonicalProviderBlob $Repository $commit.tree.sha $p
        $size+=$source.bytes.Length
        if($size -gt 1048576){throw 'Canonical provider bundle too large.'}
        $sources+=@($source)
    }
    if((Invoke-GuardedCheckoutGit $candidate @('rev-parse','HEAD')) -cne $Head){throw 'Candidate identity changed.'}
    # No reuse of cached paths or stale prior successful downloads.
    $directory=Join-Path $root ('provider-'+[guid]::NewGuid().ToString('N'))
    $null=New-Item -Path $directory -ItemType Directory -ErrorAction Stop
    $files=@(foreach($source in $sources){
        $destination=Join-Path $directory $source.path
        $parent=Split-Path -Parent $destination
        $null=[IO.Directory]::CreateDirectory($parent)
        $null=Get-PlainAbsolutePath $parent
        $stream=[IO.File]::Open($destination,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        try{$stream.Write($source.bytes,0,$source.bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
        [IO.File]::SetAttributes($destination,[IO.FileAttributes]::ReadOnly)
        [pscustomobject]@{path=$source.path;blob=$source.blob;sha256=$source.sha256;size=$source.bytes.Length}
    })
    $bundle=[pscustomobject]@{repository=$default.repository;defaultHead=$default.head;defaultBranch=$default.branch;candidateHead=$Head;directory=$directory;entrypoint=$Entrypoint;script=(Join-Path $directory $Entrypoint);sha256=$files[0].sha256;files=$files}
    $null=Assert-CanonicalProviderBundle $bundle $excluded
    $bundle
}

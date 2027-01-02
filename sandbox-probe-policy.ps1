# Shared, narrowly scoped trust check for the deterministic no-model launcher.
function Get-TrustedSandboxProbeExecutable([string]$Path,[string[]]$ExcludedRoots) {
    if(![IO.Path]::IsPathFullyQualified($Path)){throw 'Unqualified sandbox CLI path.'}
    $full=[IO.Path]::GetFullPath($Path)
    foreach($excluded in $ExcludedRoots){
        if(!$excluded){continue}
        if(![IO.Path]::IsPathFullyQualified($excluded)){throw 'Unqualified mutable sandbox root.'}
        $prefix=[IO.Path]::GetFullPath($excluded).TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar)
        $comparison=if($IsWindows){[StringComparison]::OrdinalIgnoreCase}else{[StringComparison]::Ordinal}
        if($full.Equals($prefix,$comparison) -or $full.StartsWith($prefix+[IO.Path]::DirectorySeparatorChar,$comparison)){throw 'Sandbox CLI inside mutable candidate or state root.'}
    }
    $item=Get-Item -LiteralPath $full -Force -ErrorAction Stop
    if($item.PSIsContainer){throw 'Sandbox CLI is not a file.'}
    while($item){
        if(($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $item.LinkType){throw 'Linked or redirected sandbox CLI path.'}
        $parent=Split-Path -Parent $item.FullName
        $item=if($parent -and $parent -ne $item.FullName){Get-Item -LiteralPath $parent -Force -ErrorAction Stop}
    }
    return $full
}

# Real Git regression in disposable local repositories; no model or network calls.
$ErrorActionPreference='Stop'
$PSNativeCommandUseErrorActionPreference=$false
. (Join-Path $PSScriptRoot '../native.ps1')
. (Join-Path $PSScriptRoot '../workspace.ps1')
$env:GIT_AUTHOR_NAME=$env:GIT_COMMITTER_NAME='Test'
$env:GIT_AUTHOR_EMAIL=$env:GIT_COMMITTER_EMAIL='test@example.invalid'
$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
$root=(New-Item -ItemType Directory -Path (Join-Path $temp ('issuepilot-cleanup-test-'+[guid]::NewGuid().ToString('N')))).FullName
$script:LogFile=Join-Path $root 'run.log'
function Invoke-Checked([string] $File,[string[]] $Arguments) {
    $result=@(& $File @Arguments 2>&1)
    $code=$LASTEXITCODE
    $result|Add-Content -LiteralPath $script:LogFile
    if ($code) { throw "$File exited with code $code. See test log." }
    return ($result -join [Environment]::NewLine)
}
try {
    $module=Join-Path $root 'module'
    $local=Join-Path $root 'source'
    $remote=Join-Path $root 'remote'
    $branch='readypilot/issue-4'
    $n=4
    $stage='publishing'
    $null=Invoke-Checked git @('init','-q','-b','main',$module)
    'dependency'|Set-Content (Join-Path $module 'file.txt')
    $null=Invoke-Checked git @('-C',$module,'add','file.txt')
    $null=Invoke-Checked git @('-C',$module,'commit','-qm','module')
    $null=Invoke-Checked git @('init','-q','-b','main',$local)
    $null=Invoke-Checked git @('-C',$local,'-c','protocol.file.allow=always','submodule','add',$module,'modules/dependency')
    $null=Invoke-Checked git @('-C',$local,'commit','-qm','with-submodule')
    $baseSha=Invoke-Checked git @('-C',$local,'rev-parse','HEAD')
    $commonDir=Invoke-Checked git @('-C',$local,'rev-parse','--path-format=absolute','--git-common-dir')
    $null=Invoke-Checked git @('clone','-q','--bare',$local,$remote)
    $null=Invoke-Checked git @('-C',$local,'remote','add','origin',$remote)
    $managedPath=Join-Path $root 'issue-4'
    $worktree=$managedPath
    $null=Invoke-Checked git @('-C',$local,'worktree','add','-b',$branch,$worktree,$baseSha)
    $null=Invoke-Checked git @('-C',$worktree,'-c','protocol.file.allow=always','submodule','update','--init')
    $null=Invoke-Checked git @('-C',$worktree,'push','origin',"HEAD:refs/heads/$branch")
    $published=Invoke-Checked git @('-C',$worktree,'rev-parse','HEAD')
    $moduleFile=Join-Path $worktree 'modules/dependency/file.txt'
    if (!(Test-Path -LiteralPath $moduleFile)) { throw 'Submodule not initialized' }
    # Git refuses an initialized submodule checkout today. If a newer Git
    # safely removes it when clean, recreate it for the dirty-data regression.
    if (Remove-IssueWorktree) {
        $null=Invoke-Checked git @('-C',$local,'worktree','add',$worktree,$branch)
        $null=Invoke-Checked git @('-C',$worktree,'-c','protocol.file.allow=always','submodule','update','--init')
    }
    $note=Join-Path $worktree 'pending.txt'
    'pending parent work'|Set-Content $note
    'pending module work'|Set-Content $moduleFile
    if (Remove-IssueWorktree) { throw 'Removed a dirty worktree with a submodule' }
    if ((Get-Content $note) -ne 'pending parent work' -or (Get-Content $moduleFile) -ne 'pending module work') { throw 'Retained work lost' }
    if ((Invoke-Checked git @('-C',$worktree,'rev-parse','HEAD')) -ne $published) { throw 'Cleanup committed or reset after publication' }
    # A dirty dependency must remain preserved, but cannot be released to a model.
    function Prepare-WorktreeSubmodules($Tree,$Config,$ExpectedHead,[switch]$VerifyOnly) {
        Update-PinnedSubmodules $Tree @($Config.fixtureUrls) $ExpectedHead -LocalFixture -VerifyOnly:$VerifyOnly
    }
    $held=$false
    try { Open-IssueWorktree $branch $managedPath $null ([pscustomobject]@{fixtureUrls=@($module)}) } catch {
        if (!(Test-SubmoduleInfrastructureError $_)) {throw}
        $held=$true
    }
    if (!$held) {throw 'Dirty dependency was released to an agent'}
    if ((Get-Content $note) -ne 'pending parent work' -or (Get-Content $moduleFile) -ne 'pending module work') { throw 'Retry lost retained edits' }
    if (!(Select-String -Path $script:LogFile -SimpleMatch 'Local cleanup: Worktree retained' -Quiet)) { throw 'Cleanup warning not recorded' }
    $stage='commit'
    if (Remove-IssueWorktree -SavePending) { throw 'Commit failure removed the worktree' }
    if ((Get-Content $note) -ne 'pending parent work') { throw 'Commit failure lost pending edits' }
    # Ordinary clean worktrees still use normal removal.
    $local=$module
    $clean=Join-Path $root 'clean-review'
    $null=Invoke-Checked git @('-C',$module,'worktree','add','--detach',$clean,'HEAD')
    if (!(Remove-WorktreeSafely $local $clean) -or (Test-Path -LiteralPath $clean)) { throw 'Clean normal worktree did not remove' }
    'PASS: actual initialized submodule, retained parent/submodule edits, guarded same-branch retention, commit-failure retention and clean removal'
} finally {
    $resolved=[IO.Path]::GetFullPath($root)
    if ($resolved.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and ([IO.Path]::GetFileName($resolved) -match '^issuepilot-cleanup-test-[a-f0-9]{32}$')) {
        # Disposable test fixture only, including retained worktrees and their Git repositories.
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}

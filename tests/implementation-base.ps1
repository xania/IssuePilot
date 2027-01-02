
# Real dispatcher, actual Git remotes and a deterministic fake implementation
# provider. No credentials or network services are used.
$ErrorActionPreference='Stop'
$env:FIXTURE=Join-Path ([IO.Path]::GetTempPath()) ('issuepilot-base-test-'+[guid]::NewGuid().ToString('N'))
$dir=$env:FIXTURE
$env:REAL_GIT=(Get-Command git -CommandType Application|Select-Object -First 1).Source
$env:PATH="$PSScriptRoot/fixtures"+[IO.Path]::PathSeparator+$env:PATH
$env:GIT_AUTHOR_NAME=$env:GIT_COMMITTER_NAME='Test'
$env:GIT_AUTHOR_EMAIL=$env:GIT_COMMITTER_EMAIL='test@example.invalid'
$null=New-Item -ItemType Directory $dir
$dispatcherFixture=(New-Item -ItemType Directory "$dir/dispatcher").FullName
Copy-Item "$PSScriptRoot/../*.ps1","$PSScriptRoot/../coding-standards.json" $dispatcherFixture
$common="$dispatcherFixture/common.ps1"
$s=Get-Content $common -Raw
$s.Replace('([Environment]::GetFolderPath(''LocalApplicationData''))','(Join-Path $env:FIXTURE appdata)')|Set-Content $common
Get-Content -LiteralPath "$PSScriptRoot/fixtures/quota-source.ps1" | Add-Content -LiteralPath $common
$cfg=Get-Content "$PSScriptRoot/../implement.example.json" -Raw|ConvertFrom-Json
$cfg.provider='Codex';$cfg.owners=@('fixture');$cfg.cloneRoot="$dir/clones";$cfg.stateDirectory="$dir/state"
$cfg.codex.executable="$PSScriptRoot/fixtures/agent-mock.ps1"
$cfg.cloudFallback=$false;$cfg.hybridReview=$false;$cfg.errorTriage=$false;$cfg.autoMerge=$false
$cfg|ConvertTo-Json -Depth 9|Set-Content "$dir/config.json"
function G([string[]]$Arguments){$o=& $env:REAL_GIT @Arguments;if($LASTEXITCODE){throw 'Fixture Git command failed'};return $o}
function Run([int]$Id){
    'implement'|Set-Content "$dir/$Id"
    $job=if($Id -in 28,29,31){
        Start-Job -ArgumentList $dir,$Id,$env:REAL_GIT -ScriptBlock {
            param($Directory,$Number,$Git)
            $deadline=[datetime]::UtcNow.AddSeconds(90)
            while(!(Test-Path "$Directory/advance$Number")){
                if([datetime]::UtcNow -gt $deadline){throw 'Fixture implementation did not start'}
                Start-Sleep -Milliseconds 100
            }
            if($Number -eq 31) {
                & $Git -C "$Directory/source" push -q origin 'HEAD:refs/heads/readypilot/issue-31'
                if($LASTEXITCODE){throw 'Fixture branch race failed'}
            } else {
                "new base-$Number"|Set-Content "$Directory/source/base-$Number.txt"
                & $Git -C "$Directory/source" add "base-$Number.txt";if($LASTEXITCODE){throw 'Fixture add failed'}
                & $Git -C "$Directory/source" commit -qm "base-$Number";if($LASTEXITCODE){throw 'Fixture commit failed'}
                & $Git -C "$Directory/source" push -q origin main;if($LASTEXITCODE){throw 'Fixture push failed'}
            }
            'advanced'|Set-Content "$Directory/advanced$Number"
        }
    }
    try {
        & "$dispatcherFixture/implement.ps1" -ConfigPath "$dir/config.json" -Repo fixture/project -Mode Implement -IssueNumber $Id
        if($job){$job|Wait-Job -Timeout 5|Out-Null;if($job.State -ne 'Completed'){throw 'Fixture ref updater failed'};Receive-Job $job -ErrorAction Stop}
    } finally {if($job){$job|Remove-Job -Force}}
}
function Assert-True($Condition,$Message){if(!$Condition){throw $Message}}
try {
    G @('init','-q','-b','main',"$dir/source")
    G @('-C',"$dir/source",'commit','-qm','initial','--allow-empty')
    $initial=G @('-C',"$dir/source",'rev-parse','HEAD')
    G @('clone','-q','--bare',"$dir/source","$dir/remote")
    G @('-C',"$dir/source",'remote','add','origin',"$dir/remote")
    G @('-C',"$dir/source",'switch','-qc','readypilot/issue-28')
    'prior topic'|Set-Content "$dir/source/prior28.txt"
    G @('-C',"$dir/source",'add','prior28.txt')
    G @('-C',"$dir/source",'commit','-qm','prior issue work')
    $prior=G @('-C',"$dir/source",'rev-parse','HEAD')
    G @('-C',"$dir/source",'push','-q','origin','readypilot/issue-28')
    G @('-C',"$dir/source",'switch','-q','main')
    'base before implementation'|Set-Content "$dir/source/start28.txt"
    G @('-C',"$dir/source",'add','start28.txt')
    G @('-C',"$dir/source",'commit','-qm','base started')
    G @('-C',"$dir/source",'push','-q','origin','main')
    Push-Location $dir
    try {
        Run 28
        Assert-True ((Get-Content "$dir/28") -ceq 'agent-review') 'Clean integration did not publish'
        $head=G @('-C',"$dir/remote",'rev-parse','refs/heads/readypilot/issue-28')
        $main=G @('-C',"$dir/remote",'rev-parse','refs/heads/main')
        Assert-True ((Get-Content "$dir/verified28") -ceq "verified $head") 'Verification occurred before the exact final merge'
        Assert-True ((G @('-C',"$dir/remote",'show','readypilot/issue-28:prior28.txt')) -ceq 'prior topic') 'Prior branch changes lost'
        Assert-True ((G @('-C',"$dir/remote",'show','readypilot/issue-28:base-28.txt')) -ceq 'new base-28') 'New base changes lost'
        $null=G @('-C',"$dir/remote",'merge-base','--is-ancestor',$prior,$head)
        $null=G @('-C',"$dir/remote",'merge-base','--is-ancestor',$main,$head)
        Assert-True ((@(Get-Content "$dir/codex28")).Count -eq 1) 'Unexpected conflict agent or repeated implementation'
        Run 29
        Assert-True ((Get-Content "$dir/29") -ceq 'technical-hold') 'Failed final verification did not hold'
        Assert-True (!(G @('-C',"$dir/remote",'branch','--list','readypilot/issue-29'))) 'Unverified candidate was published'
        Assert-True (Test-Path "$dir/state/worktrees/fixture_project/issue-29/task-29.txt") 'Failed verification lost candidate'
        # Retained dirty edits must survive a newer base without a model call.
        $checkout="$dir/clones/fixture/project"
        $tree="$dir/state/worktrees/fixture_project/issue-30"
        G @('-C',$checkout,'worktree','add','--detach',$tree,$initial)
        'pending original work'|Set-Content "$tree/dirty.txt"
        Run 30
        Assert-True ((Get-Content "$dir/30") -ceq 'technical-hold') 'Dirty retained candidate was not held'
        Assert-True ((Get-Content "$tree/dirty.txt") -ceq 'pending original work') 'Dirty retained work lost'
        Assert-True ((G @('-C',$tree,'rev-parse','HEAD')) -ceq $initial) 'Dirty retained HEAD moved'
        Run 31
        Assert-True ((Get-Content "$dir/31") -ceq 'technical-hold') 'Remote branch race did not hold'
        Assert-True (!(Test-Path "$dir/pr31")) 'PR opened after unexpected remote head change'
        Assert-True (Test-Path "$dir/state/worktrees/fixture_project/issue-31/task-31.txt") 'Branch-race candidate lost'
        # Actual conflict before coding: same configured agent resolves only
        # the conflict paths, then ordinary implementation sees the resolution.
        'common'|Set-Content "$dir/source/conflict32.txt"
        G @('-C',"$dir/source",'add','conflict32.txt')
        G @('-C',"$dir/source",'commit','-qm','conflict common')
        G @('-C',"$dir/source",'push','-q','origin','main')
        G @('-C',"$dir/source",'switch','-qc','readypilot/issue-32')
        'topic'|Set-Content "$dir/source/conflict32.txt"
        G @('-C',"$dir/source",'add','conflict32.txt')
        G @('-C',"$dir/source",'commit','-qm','issue conflict')
        $topic32=G @('-C',"$dir/source",'rev-parse','HEAD')
        G @('-C',"$dir/source",'push','-q','origin','readypilot/issue-32')
        G @('-C',"$dir/source",'switch','-q','main')
        'base'|Set-Content "$dir/source/conflict32.txt"
        G @('-C',"$dir/source",'add','conflict32.txt')
        G @('-C',"$dir/source",'commit','-qm','base conflict')
        $base32=G @('-C',"$dir/source",'rev-parse','HEAD')
        G @('-C',"$dir/source",'push','-q','origin','main')
        @{number=32;url='https://github.com/fixture/project/pull/32';headRefOid=$topic32;headRefName='readypilot/issue-32';baseRefName='main';body='Closes #32';state='OPEN';isDraft=$true;isCrossRepository=$false}|ConvertTo-Json -Compress|Set-Content "$dir/pr32"
        Run 32
        Assert-True ((Get-Content "$dir/32") -ceq 'agent-review') 'Genuine conflict did not complete'
        Assert-True ((@(Get-Content "$dir/codex32") -join ',') -ceq 'conflict,implementation') 'Different or repeated agent flow'
        $head32=G @('-C',"$dir/remote",'rev-parse','refs/heads/readypilot/issue-32')
        $null=G @('-C',"$dir/remote",'merge-base','--is-ancestor',$topic32,$head32)
        $null=G @('-C',"$dir/remote",'merge-base','--is-ancestor',$base32,$head32)
        Assert-True ((G @('-C',"$dir/remote",'show','readypilot/issue-32:conflict32.txt')) -ceq 'combined fixture') 'Conflict resolution lost'

        # The final remote-ref request is a real dispatcher boundary. Change
        # only the symbolic branch identity, leaving the exact commit in place.
        $mergedFixture=Join-Path $dispatcherFixture 'merge-conflict.ps1'
        $original=Get-Content -LiteralPath $mergedFixture -Raw
        if (!$original.Contains('function Get-ImplementationRefs(')){throw 'Missing reference fixture seam'}
        $wrapper=@'
function Get-ImplementationRefs([string]$Checkout,[string]$Repository,[int]$Number,[string]$Base,[string]$Branch) {
    $result=Get-FixtureImplementationRefs $Checkout $Repository $Number $Base $Branch
    if ($Number -eq 34) {
        $countFile=Join-Path $env:FIXTURE 'ref34-count'
        $count=if(Test-Path $countFile){[int](Get-Content $countFile)+1}else{1}
        $count|Set-Content $countFile
        if($count -eq 3) {
            $candidate=Join-Path $env:FIXTURE 'state/worktrees/fixture_project/issue-34'
            & $env:REAL_GIT -C $candidate -c core.hooksPath=/dev/null switch -qc replacement34
            if($LASTEXITCODE){throw 'Could not inject same-SHA branch replacement'}
            'changed'|Set-Content (Join-Path $env:FIXTURE 'ref34-mutated')
        }
    }
    return $result
}
'@
        $original.Replace('function Get-ImplementationRefs(','function Get-FixtureImplementationRefs(')+[Environment]::NewLine+$wrapper|Set-Content -LiteralPath $mergedFixture
        Run 34
        Assert-True (Test-Path "$dir/ref34-mutated") 'Final reference refresh did not inject the branch replacement'
        Assert-True ((Get-Content "$dir/34") -ceq 'technical-hold') 'Final reference refresh adopted the replacement checkout'
        Assert-True (!(Test-Path "$dir/codex34")) 'Agent launched on replacement checkout'
        Assert-True (Test-Path "$dir/state/worktrees/fixture_project/issue-34/.git") 'Replacement candidate was not retained'
    } finally {Pop-Location}
    'PASS: before/after integration, real ancestry, exact final verification, no conflict model for clean merge, failed verification, dirty retained work and branch race'
} finally {
    $full=[IO.Path]::GetFullPath($dir)
    $temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)+[IO.Path]::DirectorySeparatorChar
    if($full.StartsWith($temp,[StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($full) -match '^issuepilot-base-test-[a-f0-9]{32}$'){Remove-Item -LiteralPath $full -Recurse -Force}
}

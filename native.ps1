# GitHub CLI emits UTF-8 JSON, independently of the Windows console codepage.
# PowerShell uses Console.OutputEncoding to decode native stdout/stderr;
# $OutputEncoding only controls text sent into native pipelines.
function Invoke-NativeCaptured {
    param([string] $File, [string[]] $Arguments)
    if ($File -ceq 'git') {
        $Arguments=@('--no-replace-objects','-c','core.hooksPath=/dev/null','-c','core.fsmonitor=false')+$Arguments
    }
    $previousConsoleEncoding = [Console]::OutputEncoding
    $utf8 = [System.Text.UTF8Encoding]::new($false, $true)
    $OutputEncoding = $utf8
    try {
        [Console]::OutputEncoding = $utf8
        $result = @(& $File @Arguments 2>> $script:LogFile)
        $exitCode = $LASTEXITCODE
        return @{ output = ($result -join [Environment]::NewLine); lines = $result; exitCode = $exitCode }
    } finally {
        [Console]::OutputEncoding = $previousConsoleEncoding
    }
}

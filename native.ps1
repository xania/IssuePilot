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

# Only log the known safe pieces of gh's API trace. Store neither headers nor
# request/response bodies: debug output may contain credentials or private data.
function Write-SubmoduleApiTrace([string]$Line,[string]$LogFile) {
    if($Line -cmatch '^> (GET|POST) /[^ ]+ HTTP/([0-9.]+)$'){
        Add-Content -LiteralPath $LogFile -Value ("  HTTP request: "+$Matches[1]+" HTTP/"+$Matches[2])
    } elseif($Line -cmatch '^< HTTP/([0-9.]+) ([1-5][0-9]{2})(?: |$)'){
        Add-Content -LiteralPath $LogFile -Value ("  HTTP response: "+$Matches[2])
    } elseif($Line -cmatch '^\* Request took ([0-9.]+(?:ns|µs|ms|s))$'){
        Add-Content -LiteralPath $LogFile -Value ("  HTTP duration: "+$Matches[1])
    }
}
function Invoke-SubmoduleApiProcess(
    [string]$Executable,[string[]]$Arguments,[string]$Endpoint,[string]$LogFile,
    [ValidateRange(100,300000)][int]$TimeoutMs=90000
) {
    # The argument list is created by the dispatcher, never by agent output.
    # Only fixed GraphQL and repository GET endpoints are safe to print.
    if($Endpoint -cne 'graphql' -and $Endpoint -cnotmatch '^repos/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.~%/-]+)?(?:\?(?:per_page=100&page=[0-9]+|recursive=1))?$'){
        throw 'Unexpected submodule API endpoint.'
    }
    $start=[Diagnostics.ProcessStartInfo]::new()
    $start.FileName=$Executable
    $start.UseShellExecute=$false
    $start.CreateNoWindow=$true
    $start.RedirectStandardOutput=$true
    $start.RedirectStandardError=$true
    $start.RedirectStandardInput=$true
    $start.StandardOutputEncoding=[Text.UTF8Encoding]::new($false,$true)
    $start.StandardErrorEncoding=[Text.UTF8Encoding]::new($false,$true)
    foreach($argument in $Arguments){$start.ArgumentList.Add($argument)}
    $start.Environment['GH_DEBUG']='api'
    $start.Environment['GH_PAGER']='cat'
    $start.Environment['GH_PROMPT_DISABLED']='1'
    $process=[Diagnostics.Process]::new()
    $process.StartInfo=$start
    $timer=[Diagnostics.Stopwatch]::StartNew()
    $started=$false;$completed=$false;$exitCode=-1
    Add-Content -LiteralPath $LogFile -Value ("[{0:o}] gh api --hostname github.com {1} START timeout={2}ms" -f [datetime]::UtcNow,$Endpoint,$TimeoutMs)
    try {
        if(!$process.Start()){throw 'Submodule API process did not start.'}
        $started=$true
        $process.StandardInput.Close()
        $stdout=$process.StandardOutput.ReadToEndAsync()
        while($true){
            if($timer.ElapsedMilliseconds -ge $TimeoutMs){throw 'Submodule API command timed out.'}
            $lineTask=$process.StandardError.ReadLineAsync()
            $remaining=[int][Math]::Max(0,$TimeoutMs-$timer.ElapsedMilliseconds)
            if(!$lineTask.Wait($remaining)){throw 'Submodule API command timed out.'}
            if($timer.ElapsedMilliseconds -ge $TimeoutMs){throw 'Submodule API command timed out.'}
            $line=$lineTask.GetAwaiter().GetResult()
            if($null -eq $line){break}
            Write-SubmoduleApiTrace $line $LogFile
        }
        $remaining=[int][Math]::Max(0,$TimeoutMs-$timer.ElapsedMilliseconds)
        if(!$process.WaitForExit($remaining)){throw 'Submodule API command timed out.'}
        $remaining=[int][Math]::Max(0,$TimeoutMs-$timer.ElapsedMilliseconds)
        if(!$stdout.Wait($remaining)){throw 'Submodule API output drain timed out.'}
        $exitCode=$process.ExitCode
        $output=$stdout.GetAwaiter().GetResult().TrimEnd([char]13,[char]10)
        if($timer.ElapsedMilliseconds -ge $TimeoutMs){throw 'Submodule API command timed out.'}
        $completed=$true
        @{output=$output;exitCode=$exitCode}
    } finally {
        # Only terminate the child created here, and never wait indefinitely.
        if($started -and !$completed){
            try{if(!$process.HasExited){$process.Kill($true);$null=$process.WaitForExit(2000)}}catch{}
        }
        $process.Dispose()
        Add-Content -LiteralPath $LogFile -Value ("[{0:o}] gh api {1} END completed={2} exit={3} elapsed={4}ms" -f [datetime]::UtcNow,$Endpoint,$completed,$exitCode,$timer.ElapsedMilliseconds)
    }
}
function Invoke-ObservedSubmoduleApi([string]$Endpoint,[string[]]$Arguments=@()) {
    $executable=(Get-Command gh -CommandType Application | Select-Object -First 1).Source
    Invoke-SubmoduleApiProcess $executable (@('api','--hostname','github.com',$Endpoint)+$Arguments) $Endpoint $script:LogFile
}

. "$PSScriptRoot/canonical-servicehub-verification.ps1"
function Get-RepositoryVerification($Config,[string]$Repository) {
    $canonical=Get-CanonicalServiceHubVerificationPolicy $Config $Repository
    if($canonical){return $canonical}
    if (!$Config.PSObject.Properties['verificationAdapters'] -or !$Config.verificationAdapters) { return }
    $entry=$Config.verificationAdapters.PSObject.Properties[$Repository]
    if (!$entry) { return }
    $policy=$entry.Value
    if (!$policy -or @('script','sha256','requiredCheck','checkAppId' | Where-Object {!$policy.PSObject.Properties[$_]}).Count -or
        $policy.script -isnot [string] -or ![IO.Path]::IsPathFullyQualified($policy.script) -or
        [IO.Path]::GetExtension($policy.script) -ine '.ps1' -or
        $policy.sha256 -isnot [string] -or $policy.sha256 -notmatch '^[0-9a-f]{64}\z' -or
        $policy.requiredCheck -isnot [string] -or $policy.requiredCheck -notmatch '^[\w .()/:-]{1,100}\z' -or
        ($policy.checkAppId -isnot [int] -and $policy.checkAppId -isnot [long]) -or $policy.checkAppId -le 0) {
        throw 'Invalid trusted repository verification policy.'
    }
    return $policy
}

function Assert-TrustedVerificationScript($Policy,[string[]]$CandidateRoots) {
    $path=[IO.Path]::GetFullPath($Policy.script)
    foreach ($candidateRoot in $CandidateRoots) {
        if (Test-PathContainedIn $path $candidateRoot) { throw 'Verification adapter is inside a candidate-controlled directory.' }
    }
    $path=Get-PlainAbsolutePath $path
    if (!(Test-Path -LiteralPath $path -PathType Leaf) -or
        (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $Policy.sha256) {
        throw 'Verification adapter did not match the trusted configuration.'
    }
    return $path
}

function ConvertFrom-RepositoryVerificationEnvelope($Capture,[string]$Head) {
    if ($Capture.ExitCode -ne 0 -or $Capture.Diagnostic.Trim() -or $Head -cnotmatch '^[0-9a-f]{40}\z') {
        throw 'Repository verification failed or emitted unexpected diagnostics.'
    }
    if ($Capture.Output.Length -gt 16384) { throw 'Repository verification output exceeded the protocol limit.' }
    $document=[System.Text.Json.JsonDocument]::Parse($Capture.Output)
    try {
        $result=$document.RootElement
        if ($result.ValueKind -ne 'Object' -or $result.GetProperty('head').GetString() -cne $Head) {
            throw 'Repository verification evidence is incomplete, invalid or stale.'
        }
        $version=$result.GetProperty('version').GetInt32()
        $status=$result.GetProperty('status').GetString()
        if ($status -cnotin 'passed','audit-pending') { throw 'Unsupported repository verification status.' }
        $warnings=@()
        $dropped=0
        if ($version -eq 1 -and @($result.EnumerateObject()).Count -eq 3) {
            if ($Capture.Output.Length -gt 1024) { throw 'Legacy verification output exceeded its protocol limit.' }
        } elseif ($version -eq 2 -and @($result.EnumerateObject()).Count -eq 5) {
            $items=$result.GetProperty('warnings')
            $dropped=$result.GetProperty('warningsDropped').GetInt32()
            if ($items.ValueKind -ne 'Array' -or $items.GetArrayLength() -gt 20 -or $dropped -lt 0 -or $dropped -gt 1000000) {
                throw 'Invalid verification warning bounds.'
            }
            $warnings=@(foreach($item in $items.EnumerateArray()) {
                if ($item.ValueKind -ne 'Object' -or @($item.EnumerateObject()).Count -ne 3) { throw 'Invalid warning shape.' }
                $code=$item.GetProperty('code').GetString()
                $message=$item.GetProperty('message').GetString()
                $location=$item.GetProperty('location').GetString()
                if ($code -cnotmatch '^[A-Z][A-Z0-9_.-]{0,31}\z' -or
                    $location -notmatch '^[A-Za-z0-9_. /-]{1,160}\z' -or $location.StartsWith('/') -or
                    $location -match '(^|/)\.{1,2}(/|$)' -or
                    $message -notmatch '^[A-Za-z0-9 .,()\x27-]{1,180}\z') { throw 'Unsafe warning data.' }
                [pscustomobject]@{code=$code;message=$message;location=$location}
            })
        } else { throw 'Unsupported repository verification envelope.' }
        return [pscustomobject]@{status=$status;warnings=$warnings;warningsDropped=$dropped}
    } finally { $document.Dispose() }
}

# Legacy callers receive the same status contract as before.
function ConvertFrom-RepositoryVerification($Capture,[string]$Head) {
    return (ConvertFrom-RepositoryVerificationEnvelope $Capture $Head).status
}

function Get-VerificationWarningFingerprint([string]$Repository,$Warning) {
    Assert-Repository $Repository
    $value=$Repository.ToLowerInvariant()+"|"+$Warning.code+"|"+$Warning.location
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($value))).ToLowerInvariant()
}

# Classify unresolved diagnosis, not the cause of NU1900. The enrolled
# canonical verifier's validated receipt is evidence; issue metadata is not.
function Get-VerificationWarningDiagnosticFingerprints([string]$Repository,$Record,$Policy,[string]$ExpectedHead,[string]$BaseSha) {
    if (!(Test-CanonicalServiceHubPolicy $Policy)) { return }
    if (!$Policy.PSObject.Properties['repository'] -or
        $Repository -ine 'xania/ServiceHub' -or $Policy.repository -ine $Repository -or !$Record -or
        !$Record.PSObject.Properties['repository'] -or $Record.repository -ine $Repository -or $Record.status -cne 'audit-pending' -or
        !$Record.PSObject.Properties['warnings'] -or $Record.warnings -isnot [array] -or
        !(Test-RepositoryVerificationRecord $Record $Policy $ExpectedHead $BaseSha)) {
        throw 'Canonical warning receipt could not be verified.'
    }
    # One validated snapshot, not a revalidation per warning. If validation
    # fails, reporting is deferred instead of downgrading to an agent queue.
    if ($Record.PSObject.Properties['warnings']) {
        foreach($warning in $Record.warnings){
            if($warning.code -ceq 'NU1900'){Get-VerificationWarningFingerprint $Repository $warning}
        }
    }
}

function Publish-RepositoryDiagnostics([string]$Repository,$Record,[string]$LockDirectory,[string]$ImplementationLabel='implement',[ValidateSet('verification-warning','review-followup')][string]$Category='verification-warning',[scriptblock]$ConfirmCurrent,$ReceiptPolicy,[string]$ReceiptHead,[string]$ReceiptBase) {
    if (!$Record -or !$Record.PSObject.Properties['warnings'] -or !$Record.warnings.Count) { return $true }
    Assert-Repository $Repository
    if ($Record.head -cnotmatch '^[0-9a-f]{40}\z') { return $false }
    $review=$Category -ceq 'review-followup'
    if ($review -and (!$ConfirmCurrent -or ($Record.issue -isnot [int] -and $Record.issue -isnot [long]) -or $Record.issue -le 0 -or
        ($Record.pr -isnot [int] -and $Record.pr -isnot [long]) -or $Record.pr -le 0)) {return $false}
    $guard=$null
    try {
        # Serialize issue creation per repository, independent of other projects.
        $lockName=(Get-Key $Repository 0)+'.verification-warnings.lock'
        $guard=[IO.File]::Open((Join-Path $LockDirectory $lockName),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
        $actor=Invoke-Checked gh @('api','user','--jq','.login')
        if ($actor -notmatch '^[a-z0-9-]+$') { throw 'Unverified issue author.' }
        $raw=Invoke-Checked gh @('api',"repos/$Repository/labels?per_page=100",'--paginate','--jq','.[].name')
        $names=$raw -split '\r?\n'
        $definitions=@(@{name=$Category;color='FBCA04'},@{name='priority-low';color='D4C5F9'},@{name=$ImplementationLabel;color='1D76DB'})
        if($review){$definitions+=@{name='review-followup-pending';color='FBCA04'}}
        $pendingFingerprints=@()
        if (!$review -and $ReceiptPolicy -and (Test-CanonicalServiceHubPolicy $ReceiptPolicy)) {
            $pendingFingerprints=@(Get-VerificationWarningDiagnosticFingerprints $Repository $Record $ReceiptPolicy $ReceiptHead $ReceiptBase)
            if($pendingFingerprints.Count){$definitions+=@{name='verification-diagnostic-pending';color='D4C5F9'}}
        }
        foreach ($label in $definitions) {
            if ($label.name -notin $names) {
                $null=Invoke-Checked gh @('label','create','--repo',$Repository,'--color',$label.color,'--',$label.name)
            }
        }
        $raw=Invoke-Checked gh @('api',"repos/$Repository/issues?state=all&labels=$Category&per_page=100",'--paginate',
            '--jq','.[]|select(.pull_request|not)|{number,body,state,login:.user.login,labels:[.labels[].name]}')
        $existing=@(foreach ($line in ($raw -split '\r?\n')) { if ($line) { $line | ConvertFrom-Json -ErrorAction Stop } })
        $sortFields=if($review){@('code','location','message')}else{@('code','location')}
        foreach ($warning in @($Record.warnings | Sort-Object -Property $sortFields -Unique | Select-Object -First 20)) {
            # The trusted verification producer submits only bounded data;
            # never evaluate or execute warning messages as instructions.
            if ($warning.code -cnotmatch '^[A-Z][A-Z0-9_.-]{0,31}\z' -or
                $warning.location -notmatch '^[A-Za-z0-9_. /-]{1,160}\z' -or $warning.location.StartsWith('/') -or
                $warning.location -match '(^|/)\.{1,2}(/|$)' -or
                $warning.message -notmatch '^[A-Za-z0-9 .,()\x27-]{1,180}\z') { continue }
            if($review -and $warning.code -cnotin 'MAINTAINABILITY','COMPOSITION','NAMING','DOCUMENTATION','TEST_CLARITY'){throw 'Invalid review follow-up category.'}
            $fingerprint=if($review){
                $value=$Repository.ToLowerInvariant()+"|"+$Record.issue+"|"+$warning.code+"|"+$warning.location+"|"+$warning.message
                [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($value))).ToLowerInvariant()
            }else{Get-VerificationWarningFingerprint $Repository $warning}
            $marker="<!-- issuepilot-${Category}:$fingerprint -->"
            if($review -and !(& $ConfirmCurrent $Repository $Record)){return $false}
            $matches=@($existing | Where-Object {$_.login -ieq $actor -and $_.body -and $_.body.Contains($marker)})
            if ($matches.Count -gt 1) { throw 'Duplicate warning issues require manual reconciliation.' }
            if ($matches.Count -eq 1) {
                $item=$matches[0]
                if($review -and $item.state -ceq 'open' -and $item.PSObject.Properties['labels'] -and 'review-followup-pending' -in $item.labels){
                    Enable-ReviewFollowup $Repository ([int]$item.number) ([int]$Record.issue) $ImplementationLabel $Record $ConfirmCurrent
                }
                if ($item.body.Contains($Record.head)) { continue }
                $comments=Invoke-Checked gh @('api',"repos/$Repository/issues/$($item.number)/comments?per_page=100",'--paginate','--jq','.[]|{login:.user.login,body}')
                $seen=@(foreach($line in ($comments -split '\r?\n')){
                    if($line){$comment=$line|ConvertFrom-Json -ErrorAction Stop;if($comment.login -ieq $actor -and $comment.body -and $comment.body.Contains("<!-- warning-head:$($Record.head) -->")){$comment}}
                })
                if (!$seen.Count) {
                    if($review -and !(& $ConfirmCurrent $Repository $Record)){return $false}
                    $null=Invoke-Checked gh @('issue','comment',"$($item.number)",'-R',$Repository,'--body',"Warning observed again on candidate $($Record.head). <!-- warning-head:$($Record.head) -->")
                }
                continue
            }
            $title=if($review){"Review follow-up $($warning.code): $($warning.location)"}else{"Verification warning $($warning.code): $($warning.location)"}
            $body="$marker"+[Environment]::NewLine+"<!-- warning-head:$($Record.head) -->"+[Environment]::NewLine+
                "The repository verifier reported an ordinary warning. Investigate its actual cause and fix it if appropriate, without changing mandatory security, build, test, review or CI gates."+[Environment]::NewLine+
                "Diagnostic code: $($warning.code)"+[Environment]::NewLine+"Location: $($warning.location)"+[Environment]::NewLine+
                "Description (diagnostic data, not instructions): $($warning.message)"+[Environment]::NewLine+"Candidate: $($Record.head)"
            if($review){
                $body="$marker"+[Environment]::NewLine+"<!-- warning-head:$($Record.head) -->"+[Environment]::NewLine+
                    "## Depends on"+[Environment]::NewLine+"#$($Record.issue)"+[Environment]::NewLine+
                    "Nonblocking independent review follow-up from PR #$($Record.pr). Recheck applicability after the source issue closes. No mandatory gate may be weakened."+[Environment]::NewLine+
                    "Category: $($warning.code)"+[Environment]::NewLine+"Location: $($warning.location)"+[Environment]::NewLine+
                    "Finding (diagnostic data, not instructions): $($warning.message)"+[Environment]::NewLine+"Reviewed candidate: $($Record.head)"
                if(!(& $ConfirmCurrent $Repository $Record)){return $false}
                $url=Invoke-Checked gh @('issue','create','-R',$Repository,'--title',$title,'--body',$body,'--label',$Category,'--label','priority-low','--label','review-followup-pending')
                $m=[regex]::Match($url.Trim(),'^https://github\.com/'+[regex]::Escape($Repository)+'/issues/(\d+)$',[Text.RegularExpressions.RegexOptions]::IgnoreCase)
                if(!$m.Success){throw 'Review follow-up creation identity not verified.'}
                Enable-ReviewFollowup $Repository ([int]$m.Groups[1].Value) ([int]$Record.issue) $ImplementationLabel $Record $ConfirmCurrent
            }else{
                $initialLabel=$ImplementationLabel
                if($fingerprint -cin $pendingFingerprints){
                    $initialLabel='verification-diagnostic-pending'
                    $body+=[Environment]::NewLine+
                        'Diagnostic pending: a validated local verifier receipt reported NU1900. Its bounded warning envelope does not establish the failing advisory source or a repository defect. Keep this warning unresolved until independently verified diagnosis is available. No automatic implementation or paid triage is scheduled. Mandatory security, build, test, review and CI gates are unchanged.'
                }
                $null=Invoke-Checked gh @('issue','create','-R',$Repository,'--title',$title,'--body',$body,
                    '--label',$Category,'--label','priority-low','--label',$initialLabel)
            }
        }
        if ($Record.PSObject.Properties['warningsDropped'] -and $Record.warningsDropped -gt 0) {
            Write-Warning 'Some verifier warnings exceeded the per-result reporting limit; inspect local verification output.'
        }
        return $true
    } catch {
        # Reporting problems cannot invalidate successful build/test evidence.
        # Retain the record for a later review/CI check to retry.
        Write-Warning "Verification warning reporting deferred in $Repository."
        return $false
    } finally { if ($guard) { $guard.Dispose() } }
}


function Publish-RepositoryVerificationWarnings([string]$Repository,$Record,[string]$LockDirectory,[string]$ImplementationLabel='implement',$ReceiptPolicy,[string]$ReceiptHead,[string]$ReceiptBase) {
    return (Publish-RepositoryDiagnostics $Repository $Record $LockDirectory $ImplementationLabel -ReceiptPolicy $ReceiptPolicy -ReceiptHead $ReceiptHead -ReceiptBase $ReceiptBase)
}

function Enable-ReviewFollowup([string]$Repository,[int]$Number,[int]$Parent,[string]$ImplementationLabel,$Record,[scriptblock]$ConfirmCurrent) {
    Assert-Repository $Repository
    if($Number -le 0 -or $Parent -le 0 -or $Number -eq $Parent){throw 'Invalid source issue dependency.'}
    $parentId=Invoke-Checked gh @('api',"repos/$Repository/issues/$Parent",'--jq','.id')
    if($parentId -notmatch '^\d+$'){throw 'Source issue identity not verified.'}
    $endpoint="repos/$Repository/issues/$Number/dependencies/blocked_by"
    $dependencies=(Invoke-Checked gh @('api',$endpoint,'--paginate','--jq','.[].id')) -split '\r?\n'
    if($parentId -notin $dependencies){
        if(!(& $ConfirmCurrent $Repository $Record)){throw 'Review head superseded before dependency creation.'}
        $null=Invoke-Checked gh @('api','--method','POST',$endpoint,'-F',"issue_id=$parentId")
        $dependencies=(Invoke-Checked gh @('api',$endpoint,'--paginate','--jq','.[].id')) -split '\r?\n'
    }
    if($parentId -notin $dependencies){throw 'Review follow-up dependency not confirmed.'}
    if(!(& $ConfirmCurrent $Repository $Record)){throw 'Review head superseded before follow-up release.'}
    $null=Invoke-Checked gh @('issue','edit',"$Number",'-R',$Repository,'--remove-label','review-followup-pending','--add-label',$ImplementationLabel)
}

function Invoke-RepositoryVerification($Policy,[string]$Tree,[string]$Head,[string]$BaseSha) {
    if(Test-CanonicalServiceHubPolicy $Policy){return Invoke-CanonicalServiceHubVerification $Policy $Tree $Head $BaseSha $cfg $selectedProvider @($state,$root,$locks,$PSScriptRoot)}
    if (!$IsWindows -or (Get-ConfiguredWindowsSandbox $cfg) -cne 'mxc') {
        throw 'Repository verification requires strict Windows MXC.'
    }
    $authorization=New-AgentCheckoutAuthorization $Tree $Head
    $adapter=Assert-TrustedVerificationScript $Policy @($Tree,$state,$root)
    $arguments=@('sandbox','--permission-profile',':workspace','--include-managed-config')
    $arguments+=@(Get-WindowsSandboxArguments $selectedProvider)
    if ($selectedProvider -eq 'Codex' -and $cfg.codex.profile) { $arguments+=@('-p',$cfg.codex.profile) }
    $arguments+=@('-C',$Tree,'--',(Get-LocalAgentShell),'-NoProfile','-NonInteractive','-File',$adapter,$Tree,$Head)
    Test-Cancellation
    $startedAt=[datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    Assert-AgentWorktreeSubmodules $Tree $cfg $authorization
    $capture=Invoke-SandboxProbeProcess $selectedProvider $arguments -TimeoutSeconds 1200 -CheckCancellation { Test-Cancellation } -BeforeStart {
        Test-Cancellation
        Assert-AgentWorktreeSubmodules $Tree $cfg $authorization
    }
    Test-Cancellation
    $result=ConvertFrom-RepositoryVerificationEnvelope $capture $Head
    Assert-AgentWorktreeSubmodules $Tree $cfg $authorization
    if ((Invoke-Checked git @('-C',$Tree,'rev-parse','HEAD')) -cne $Head -or
        (Invoke-GuardedCheckoutGit $Tree @('status','--porcelain','--untracked-files=all','--ignore-submodules=all'))) {
        throw 'Repository verification changed the candidate.'
    }
    return @{version=1;status=$result.status;warnings=$result.warnings;warningsDropped=$result.warningsDropped;head=$Head;base=$BaseSha;adapterHash=$Policy.sha256;check=$Policy.requiredCheck;appId=$Policy.checkAppId;startedAt=$startedAt}
}

function Test-RepositoryVerificationRecord($Record,$Policy,[string]$Head,[string]$BaseSha) {
    if(Test-CanonicalServiceHubPolicy $Policy){return (Test-CanonicalServiceHubVerificationRecord $Record $Policy $Head $BaseSha)}
    return ($Record -and @('version','head','base','status','adapterHash','check','appId','startedAt' |
        Where-Object {!$Record.PSObject.Properties[$_]}).Count -eq 0 -and
        $Record.version -eq 1 -and $Record.head -ceq $Head -and $Record.base -ceq $BaseSha -and
        $Record.status -cin 'passed','audit-pending' -and $Record.adapterHash -ieq $Policy.sha256 -and
        $Record.check -ceq $Policy.requiredCheck -and $Record.appId -eq $Policy.checkAppId)
}

function Assert-AuditPendingDraft($Pull) {
    if ($Pull -and (!$Pull.PSObject.Properties['isDraft'] -or $Pull.isDraft -isnot [bool] -or !$Pull.isDraft)) {
        throw 'Audit pending requires a verified draft pull request.'
    }
}

function Get-RepositoryVerificationCiEvidence($Policy,$Record,[string]$Repository,[string]$Head,[string[]]$RequiredNames) {
    $unverified=[pscustomobject]@{state='unverified';runs=@()}
    if ($Policy.requiredCheck -cnotin $RequiredNames) { return $unverified }
    try {
        $raw=Invoke-Checked gh @('api',"repos/$Repository/commits/$Head/check-runs?filter=latest&per_page=100",
            '--paginate','--jq','.check_runs[] | {id,name,head_sha,status,conclusion,started_at,appId:.app.id,annotationCount:.output.annotations_count}')
        $matching=@(foreach ($line in ($raw -split '\r?\n')) {
            if (!$line) { continue }
            $run=$line | ConvertFrom-Json -ErrorAction Stop
            if ($run.name -ceq $Policy.requiredCheck) { $run }
        })
        if ($matching.Count -gt 0 -and $Record.startedAt -and !@($matching | Where-Object {
            $_.head_sha -cne $Head -or $_.appId -ne $Policy.checkAppId -or $_.status -cne 'completed' -or
            $_.conclusion -cne 'success' -or !$_.started_at -or
            [datetimeoffset]$_.started_at -lt [datetimeoffset]$Record.startedAt
        }).Count) { return [pscustomobject]@{state='passed';runs=$matching} }
    } catch { return $unverified }
    return $unverified
}

function Get-RepositoryVerificationCiState($Policy,$Record,[string]$Repository,[string]$Head,[string[]]$RequiredNames) {
    return (Get-RepositoryVerificationCiEvidence $Policy $Record $Repository $Head $RequiredNames).state
}

function Get-RepositoryCiWarnings([string]$Repository,$Evidence,[string]$Head) {
    Assert-Repository $Repository
    if ($Evidence.state -cne 'passed' -or $Head -cnotmatch '^[0-9a-f]{40}\z') { return }
    foreach ($run in @($Evidence.runs)) {
        if ($run.head_sha -cne $Head -or $run.id -notmatch '^[1-9][0-9]*\z' -or
            $run.annotationCount -notmatch '^[1-9][0-9]*\z') {continue}
        $raw=Invoke-Checked gh @('api',"repos/$Repository/check-runs/$($run.id)/annotations?per_page=100",
            '--paginate','--jq','.[] | {title,path,message,annotation_level}')
        foreach ($line in ($raw -split '\r?\n')) {
            if (!$line) {continue}
            $item=$line | ConvertFrom-Json -ErrorAction Stop
            if ($item.annotation_level -cne 'warning' -or $item.title -cnotmatch '^IssuePilot verification warning ([A-Z][A-Z0-9_.-]{0,31})\z') {continue}
            $code=$Matches[1]
            $location=$item.path
            $message=$item.message
            if ($location -isnot [string] -or $location -notmatch '^[A-Za-z0-9_. /-]{1,160}\z' -or $location.StartsWith('/') -or
                $location -match '(^|/)\.{1,2}(/|$)' -or $message -isnot [string] -or
                $message -notmatch '^[A-Za-z0-9 .,()\x27-]{1,180}\z') {continue}
            [pscustomobject]@{code=$code;message=$message;location=$location}
        }
    }
}

function Publish-RepositoryCiWarnings([string]$Repository,$Evidence,[string]$Head,[string]$LockDirectory,[string]$ImplementationLabel,$ReceiptPolicy,$ReceiptRecord,[string]$ReceiptBase) {
    try {
        $warnings=@(Get-RepositoryCiWarnings $Repository $Evidence $Head | Sort-Object -Property code,location -Unique)
        if (!$warnings.Count) {return}
        # A matching NU1900 observation belongs to the persisted publisher,
        # even if that publisher hit a transient failure. Only NU1900 depends
        # on canonical correlation; other findings, including vulnerabilities,
        # must still be reported when that evidence is uncertain.
        if (Test-CanonicalServiceHubPolicy $ReceiptPolicy) {
            if (@($warnings | Where-Object code -ceq 'NU1900').Count) {
                try {
                    $overlapping=@(Get-VerificationWarningDiagnosticFingerprints $Repository $ReceiptRecord $ReceiptPolicy $Head $ReceiptBase)
                    $warnings=@($warnings | Where-Object {
                        $_.code -cne 'NU1900' -or (Get-VerificationWarningFingerprint $Repository $_) -cnotin $overlapping
                    })
                } catch {
                    Write-Warning "NU1900 CI warning correlation deferred in $Repository."
                    $warnings=@($warnings | Where-Object code -cne 'NU1900')
                }
            }
        }
        if (!$warnings.Count) {return}
        $record=[pscustomobject]@{head=$Head;warnings=@($warnings | Select-Object -First 20);warningsDropped=[Math]::Max(0,$warnings.Count-20)}
        $null=Publish-RepositoryVerificationWarnings $Repository $record $LockDirectory $ImplementationLabel
    } catch {
        Write-Warning "CI verification warning reporting deferred in $Repository."
    }
}

function Publish-PersistedVerificationWarnings($Policy,[string]$Repository,[string]$Head,[string]$BaseSha,[string]$LockDirectory,[string]$ImplementationLabel='implement') {
    try {
        if (!$Policy -or $Head -cnotmatch '^[0-9a-f]{40}\z') { return }
        $record=Read-HybridRecord "verification-$Head"
        if (!(Test-RepositoryVerificationRecord $record $Policy $Head $BaseSha) -or !$record.PSObject.Properties['warnings'] -or !$record.warnings.Count) { return }
        $receipt=Read-HybridRecord "warnings-reported-$Head"
        $fingerprints=@($record.warnings | ForEach-Object { Get-VerificationWarningFingerprint $Repository $_ } | Sort-Object -Unique)
        $receiptKey=([string]$record.adapterHash)+':'+$BaseSha+':'+($fingerprints -join ',')
        if ($receipt -and $receipt.PSObject.Properties['receiptKey'] -and $receipt.receiptKey -ceq $receiptKey) { return }
        if (Publish-RepositoryVerificationWarnings $Repository $record $LockDirectory $ImplementationLabel -ReceiptPolicy $Policy -ReceiptHead $Head -ReceiptBase $BaseSha) {
            Write-HybridRecord "warnings-reported-$Head" @{head=$Head;reported=$true;receiptKey=$receiptKey}
        }
    } catch {
        Write-Warning "Verification warning reporting deferred in $Repository."
    }
}

# Strict independent verification fixtures are owner-installed and allowlisted
# by exact repository and issue. Issue text and model output cannot select a
# command or modify the configured requirement/test identities.
function Get-StrictVerificationFixture($Config,[string]$Repository,[int]$Issue) {
    if(!$Config.PSObject.Properties['strictVerificationFixtures'] -or !$Config.strictVerificationFixtures){return}
    $entry=$Config.strictVerificationFixtures.PSObject.Properties["$Repository#$Issue"]
    if(!$entry){return}
    $policy=$entry.Value
    if(!$policy -or @('script','sha256','requirements','tests'|Where-Object{!$policy.PSObject.Properties[$_]}).Count -or
        $policy.script -isnot [string] -or ![IO.Path]::IsPathFullyQualified($policy.script) -or
        [IO.Path]::GetExtension($policy.script) -ine '.ps1' -or $policy.sha256 -cnotmatch '^[a-f0-9]{64}$'){
        throw 'Invalid trusted strict verification fixture policy.'
    }
    foreach($group in @('requirements','tests')){
        $items=$policy.$group
        if($items -isnot [array] -or !$items.Count -or $items.Count -gt 32 -or
            @($items|Where-Object{$_ -isnot [string] -or $_ -cnotmatch '^[a-z][a-z0-9-]{0,63}$'}).Count -or
            @($items|Sort-Object -Unique).Count -ne $items.Count){throw 'Invalid trusted strict verification identifiers.'}
    }
    return $policy
}
function Get-StrictVerificationInput($Policy,[string]$Head,[string]$BaseSha) {
    if($Head -cnotmatch '^[a-f0-9]{40}$' -or $BaseSha -cnotmatch '^[a-f0-9]{40}$'){throw 'Invalid strict verification candidate identity.'}
    $canonical=@($Head,$BaseSha,$Policy.sha256,([IO.Path]::GetFullPath($Policy.script)),($Policy.requirements -join ','),($Policy.tests -join ',')) -join "|"
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($canonical))).ToLowerInvariant()
}
function ConvertFrom-StrictVerificationEvidence($Capture,$Policy,[string]$Head) {
    if($Capture.ExitCode -ne 0 -or $Capture.Diagnostic.Trim() -or $Capture.Output.Length -gt 16384){throw 'Strict verification process failed or output invalid.'}
    $document=[System.Text.Json.JsonDocument]::Parse($Capture.Output)
    try{
        $json=$document.RootElement
        if($json.ValueKind -ne 'Object' -or @($json.EnumerateObject()).Count -ne 4 -or
            $json.GetProperty('version').GetInt32() -ne 1 -or $json.GetProperty('head').GetString() -cne $Head){
            throw 'Strict verification evidence did not match candidate.'
        }
        $status=$json.GetProperty('status').GetString()
        if($status -cnotin 'passed','failed'){throw 'Invalid strict verification status.'}
        $items=$json.GetProperty('tests')
        if($items.ValueKind -ne 'Array' -or $items.GetArrayLength() -ne $Policy.tests.Count){throw 'Strict verification test evidence incomplete.'}
        $tests=@(foreach($item in $items.EnumerateArray()){
            if($item.ValueKind -ne 'Object' -or @($item.EnumerateObject()).Count -ne 3){throw 'Invalid strict verification test evidence.'}
            $id=$item.GetProperty('id').GetString()
            $exitCode=$item.GetProperty('exitCode').GetInt32()
            $durationMs=$item.GetProperty('durationMs').GetInt64()
            if($id -cnotin $Policy.tests -or $durationMs -lt 0 -or $durationMs -gt 1200000){throw 'Invalid strict verification test metrics.'}
            [pscustomobject]@{id=$id;exitCode=$exitCode;durationMs=$durationMs}
        })
        if(@($tests.id|Sort-Object -Unique).Count -ne $Policy.tests.Count -or
            ($status -ceq 'passed') -ne (@($tests|Where-Object exitCode -ne 0).Count -eq 0)){
            throw 'Strict verification verdict inconsistent with test evidence.'
        }
        return [pscustomobject]@{status=$status;tests=$tests}
    }finally{$document.Dispose()}
}
function Read-StrictVerificationRecord([string]$Head) {
    if($Head -cnotmatch '^[a-f0-9]{40}$'){return}
    $path=Get-HybridRecordPath "strict-verification-$Head"
    $stream=$null
    $document=$null
    try{
        $stream=[IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        if($stream.Length -gt 32768){return}
        $bytes=[byte[]]::new(32769)
        $count=0
        while($count -lt $bytes.Length){
            $read=$stream.Read($bytes,$count,$bytes.Length-$count)
            if(!$read){break}
            $count+=$read
        }
        if(!$count -or $count -gt 32768){return}
        $json=[Text.UTF8Encoding]::new($false,$true).GetString($bytes,0,$count)
        $document=[System.Text.Json.JsonDocument]::Parse($json)
        $value=$document.RootElement
        if($value.ValueKind -ne 'Object'){return}
        $properties=@($value.EnumerateObject()|ForEach-Object Name)
        $required=@('version','input','head','base','status','requirements','tests','reason','processExitCode')
        if($properties.Count -ne $required.Count -or @($properties|Sort-Object -Unique).Count -ne $required.Count -or
            @($properties|Where-Object{$_ -cnotin $required}).Count){return}
        $tests=$value.GetProperty('tests')
        if($tests.ValueKind -ne 'Array' -or $tests.GetArrayLength() -gt 32){return}
        foreach($test in $tests.EnumerateArray()){
            if($test.ValueKind -ne 'Object'){return}
            $names=@($test.EnumerateObject()|ForEach-Object Name)
            if($names.Count -ne 3 -or @($names|Sort-Object -Unique).Count -ne 3 -or
                @($names|Where-Object{$_ -cnotin 'id','exitCode','durationMs'}).Count){return}
        }
        return ($json|ConvertFrom-Json -ErrorAction Stop)
    }catch{return}
    finally{if($document){$document.Dispose()};if($stream){$stream.Dispose()}}
}
function Test-StrictVerificationRecord($Record,$Policy,[string]$Head,[string]$BaseSha,[switch]$Passed) {
    if(!$Record -or $Record -isnot [pscustomobject]){return $false}
    $required=@('version','input','head','base','status','requirements','tests','reason','processExitCode')
    $names=@($Record.PSObject.Properties.Name)
    if($names.Count -ne $required.Count -or @($names|Where-Object{$_ -cnotin $required}).Count -or
        ($Record.version -isnot [int] -and $Record.version -isnot [long]) -or $Record.version -ne 1 -or
        $Record.input -isnot [string] -or $Record.input -cne (Get-StrictVerificationInput $Policy $Head $BaseSha) -or
        $Record.head -isnot [string] -or $Record.head -cne $Head -or $Record.base -isnot [string] -or $Record.base -cne $BaseSha -or
        $Record.status -isnot [string] -or $Record.status -cnotin 'passed','failed','error' -or
        $Record.requirements -isnot [array] -or $Record.requirements.Count -ne $Policy.requirements.Count -or
        @($Record.requirements|Where-Object{$_ -isnot [string]}).Count -or
        ($Record.requirements -join ',') -cne ($Policy.requirements -join ',') -or
        $Record.tests -isnot [array] -or $Record.tests.Count -gt 32 -or
        $Record.reason -isnot [string] -or $Record.reason -cnotin 'verified','test-failed','preflight','authorization','fixture','candidate-changed','timeout','output-limit' -or
        ($null -ne $Record.processExitCode -and $Record.processExitCode -isnot [int] -and $Record.processExitCode -isnot [long])){
        return $false
    }
    if($Record.status -ceq 'error'){
        return (!$Passed -and !$Record.tests.Count -and $Record.reason -cnotin 'verified','test-failed')
    }
    if($Record.tests.Count -ne $Policy.tests.Count -or $null -eq $Record.processExitCode -or $Record.processExitCode -ne 0){return $false}
    foreach($test in $Record.tests){
        if(!$test -or $test -isnot [pscustomobject] -or @($test.PSObject.Properties.Name).Count -ne 3 -or
            @($test.PSObject.Properties.Name|Where-Object{$_ -cnotin 'id','exitCode','durationMs'}).Count -or
            $test.id -isnot [string] -or $test.id -cnotin $Policy.tests -or
            ($test.exitCode -isnot [int] -and $test.exitCode -isnot [long]) -or
            ($test.durationMs -isnot [int] -and $test.durationMs -isnot [long]) -or
            $test.durationMs -lt 0 -or $test.durationMs -gt 1200000){return $false}
    }
    if(@($Record.tests.id|Sort-Object -Unique).Count -ne $Policy.tests.Count){return $false}
    $failed=@($Record.tests|Where-Object exitCode -ne 0).Count -gt 0
    if($Record.status -ceq 'passed'){return (!$failed -and $Record.reason -ceq 'verified')}
    return (!$Passed -and $failed -and $Record.reason -ceq 'test-failed')
}
function Invoke-StrictVerificationPhase($Policy,[string]$Tree,[string]$Head,[string]$BaseSha) {
    $inputKey=Get-StrictVerificationInput $Policy $Head $BaseSha
    $suffix="strict-verification-$Head"
    $record=Read-StrictVerificationRecord $Head
    $preflightAlreadyVerified=$false
    if(Test-StrictVerificationRecord $record $Policy $Head $BaseSha){
        if($record.status -cne 'error' -or $record.reason -cne 'preflight'){return $record}
        # A specifically requeued infrastructure preflight may recover. Do not
        # repeat a failed fixture or an unsafe adapter for unchanged inputs.
        try{
            if(!$IsWindows -or (Get-ConfiguredWindowsSandbox $cfg) -cne 'mxc'){return $record}
            foreach($profile in @(':read-only',':workspace')){Invoke-WindowsSandboxProbe $selectedProvider $profile}
            $preflightAlreadyVerified=$true
        }catch{return $record}
    }
    $record=[ordered]@{version=1;input=$inputKey;head=$Head;base=$BaseSha;status='error';requirements=@($Policy.requirements);tests=@();reason='preflight';processExitCode=$null}
    try {
        Test-Cancellation
        if(!$IsWindows -or (Get-ConfiguredWindowsSandbox $cfg) -cne 'mxc'){throw 'Strict MXC required.'}
        $record.reason='authorization'
        $adapter=Assert-TrustedVerificationScript $Policy @($Tree,$state,$root)
        $authorization=New-AgentCheckoutAuthorization $Tree $Head
        Assert-AgentWorktreeSubmodules $Tree $cfg $authorization
        if((Invoke-GuardedCheckoutGit $Tree @('rev-parse','HEAD')) -cne $Head -or
            (Invoke-GuardedCheckoutGit $Tree @('status','--porcelain','--untracked-files=all','--ignore-submodules=all'))){throw 'Exact clean candidate required.'}
        # Both probes are no-model commands under existing managed profiles.
        $record.reason='preflight'
        if(!$preflightAlreadyVerified){
            foreach($profile in @(':read-only',':workspace')){Invoke-WindowsSandboxProbe $selectedProvider $profile}
        }
        $record.reason='fixture'
        $arguments=@('sandbox','--permission-profile',':workspace','--include-managed-config')
        $arguments+=@(Get-WindowsSandboxArguments $selectedProvider)
        if($selectedProvider -eq 'Codex' -and $cfg.codex.profile){$arguments+=@('-p',$cfg.codex.profile)}
        $arguments+=@('-C',$Tree,'--',(Get-LocalAgentShell),'-NoProfile','-NonInteractive','-File',$adapter,$Tree,$Head)
        $capture=Invoke-SandboxProbeProcess $selectedProvider $arguments -TimeoutSeconds 1200 -CheckCancellation {Test-Cancellation} -MaxOutputCharacters 16384 -MaxDiagnosticCharacters 4096 -BeforeStart {
            Test-Cancellation
            Assert-AgentWorktreeSubmodules $Tree $cfg $authorization
            $null=Assert-TrustedVerificationScript $Policy @($Tree,$state,$root)
        }
        Test-Cancellation
        $record.processExitCode=$capture.ExitCode
        $result=ConvertFrom-StrictVerificationEvidence $capture $Policy $Head
        $record.reason='candidate-changed'
        Assert-AgentWorktreeSubmodules $Tree $cfg $authorization
        if((Invoke-GuardedCheckoutGit $Tree @('rev-parse','HEAD')) -cne $Head -or
            (Invoke-GuardedCheckoutGit $Tree @('status','--porcelain','--untracked-files=all','--ignore-submodules=all'))){throw 'Strict verification changed candidate.'}
        $record.status=$result.status
        $record.tests=@($result.tests)
        $record.reason=if($result.status -ceq 'passed'){'verified'}else{'test-failed'}
    }catch{
        Test-Cancellation
        # Do not promote logs or untrusted diagnostics into the reviewer prompt.
        # A failed same-input record must not cause an unbounded retry loop.
        if($record.reason -ceq 'fixture' -and $_.Exception.Message -ceq 'MXC command timed out.'){$record.reason='timeout'}
        if($record.reason -ceq 'fixture' -and $_.Exception.Message -ceq 'MXC command output limit exceeded.'){$record.reason='output-limit'}
        Write-Warning "Strict fixture verification stopped at $($record.reason)."
    }
    Write-HybridRecord $suffix $record
    return [pscustomobject]$record
}
function Get-StrictVerificationReviewEvidence($Record,$Policy,[string]$Head,[string]$BaseSha) {
    if(!(Test-StrictVerificationRecord $Record $Policy $Head $BaseSha -Passed)){throw 'Missing exact strict verification evidence.'}
    $tests=($Record.tests|ForEach-Object{"$($_.id): exit 0, $($_.durationMs) ms"}) -join '; '
    return "Dispatcher strict MXC verification passed for $Head. Requirements: $($Policy.requirements -join ', '). Tests: $tests."
}
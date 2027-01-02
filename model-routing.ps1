# Dispatcher-owned opt-in model routing. The policy is read only from the owner's
# configuration; issue text, model output and repository files cannot select a profile.
function Get-ModelRoutingPolicy($Config,[string]$RequestedProvider) {
    if (!$Config.PSObject.Properties['modelRouting']) { return }
    $p=$Config.modelRouting
    if (!$p -or $p.mode -cnotin 'local-only','hybrid','cloud' -or
        !$p.profiles -or !$p.roles -or @($p.PSObject.Properties.Name|Where-Object{$_ -cnotin 'mode','profiles','roles'}).Count) { throw 'Invalid modelRouting policy.' }
    $provider=if($p.mode -ceq 'cloud'){'Codex'}else{'Ollama'}
    if($RequestedProvider -and $RequestedProvider -cne $provider){throw 'Provider contradicts modelRouting mode.'}
    $allowedRoles=@('implementation','repair','conflict','integration-verification','preliminary-review','review','triage')
    if(@($p.profiles.PSObject.Properties).Count -gt 12){throw 'Too many routing profiles.'}
    foreach($entry in $p.profiles.PSObject.Properties){
        $profile=$entry.Value
        if($entry.Name -cnotmatch '^[a-z][a-z0-9-]{0,31}$' -or !$profile -or
            @($profile.PSObject.Properties.Name|Where-Object{$_ -cnotin 'provider','model','reasoningEffort'}).Count -or
            $profile.provider -cnotin 'Ollama','Codex' -or $profile.model -isnot [string] -or
            $profile.model -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_.:/-]{0,127}$'){
            throw 'Invalid dispatcher model profile.'
        }
        if($profile.provider -ceq 'Ollama'){
            if($profile.model -match '(?i)(:cloud$|-cloud$)' -or $profile.PSObject.Properties['reasoningEffort']){
                throw 'Invalid local profile.'
            }
        }elseif(!$profile.PSObject.Properties['reasoningEffort'] -or $profile.reasoningEffort -cnotin 'low','medium','high'){
            throw 'Invalid cloud reasoning profile.'
        }
    }
    foreach($entry in $p.roles.PSObject.Properties){
        if($entry.Name -cnotin $allowedRoles -or !$entry.Value -or
            @($entry.Value.PSObject.Properties.Name|Where-Object{$_ -cnotin 'standard','elevated'}).Count -or
            !$entry.Value.PSObject.Properties['standard']){throw 'Invalid routing role.'}
        foreach($tier in $entry.Value.PSObject.Properties){
            if($null -eq $tier.Value){continue}
            if($tier.Value -isnot [string] -or $tier.Value -cnotmatch '^[a-z][a-z0-9-]{0,31}$' -or
                $tier.Value -cnotin @($p.profiles.PSObject.Properties.Name)){throw 'Unknown routing profile.'}
            $profile=$p.profiles.PSObject.Properties[$tier.Value].Value
            $expected=if($entry.Name -cin 'review','triage'){'Codex'}else{$provider}
            if($profile.provider -cne $expected -or ($p.mode -ceq 'local-only' -and $profile.provider -ceq 'Codex')){
                throw 'Routing profile contradicts operating mode or existing phase provider.'
            }
        }
    }
    $policy=[pscustomobject]@{Mode=$p.mode;Provider=$provider;Profiles=$p.profiles;Roles=$p.roles}
    if((Get-ModelRoute $policy implementation).State -cne 'selected'){throw 'Implementation route is required.'}
    return $policy
}
function Get-ModelRoute($Policy,[string]$Role,[ValidateSet('ordinary','complex')][string]$Complexity='ordinary',
    [ValidateSet('normal','elevated')][string]$Risk='normal',
    [ValidateSet('none','review-finding','conflict','integrated-candidate')][string]$Evidence='none'){
    if($Role -cin 'ci-gate','closed','deterministic'){return [pscustomobject]@{State='model-free';Role=$Role}}
    if(!$Policy){throw 'Explicit routing policy required.'}
    if($Role -cnotin 'implementation','repair','conflict','integration-verification','preliminary-review','review','triage','fallback'){throw 'Unknown model role.'}
    # Failure alone never selects a higher model in opt-in routing.
    if($Role -ceq 'fallback' -or ($Policy.Mode -ceq 'local-only' -and $Role -cin 'review','triage','preliminary-review')){
        return [pscustomobject]@{State='blocked';Role=$Role}
    }
    $rule=$Policy.Roles.PSObject.Properties[$Role]
    if(!$rule){return [pscustomobject]@{State='blocked';Role=$Role}}
    $tier=if(($Complexity -ceq 'complex' -or $Risk -ceq 'elevated' -or $Evidence -cne 'none')){'elevated'}else{'standard'}
    if(!$rule.Value.PSObject.Properties[$tier]){return [pscustomobject]@{State='blocked';Role=$Role;Tier=$tier}}
    $id=$rule.Value.PSObject.Properties[$tier].Value
    if(!$id){return [pscustomobject]@{State='blocked';Role=$Role;Tier=$tier}}
    $profile=$Policy.Profiles.PSObject.Properties[$id].Value
    $effort=if($profile.PSObject.Properties['reasoningEffort']){$profile.reasoningEffort}
    [pscustomobject]@{State='selected';Role=$Role;Tier=$tier;Profile=$id;Provider=$profile.provider;Model=$profile.model;Settings=[pscustomobject]@{model=$profile.model;reasoningEffort=$effort}}
}
function Get-ModelJobRole([string]$Kind){
    switch -CaseSensitive ($Kind){
        {$_ -cin 'implement','recover'} {'implementation';break}
        {$_ -cin 'repair','repair-recover'} {'repair';break}
        'merge-conflict' {'conflict';break}
        {$_ -cin 'review','cloud-review'} {'review';break}
        'triage' {'triage';break}
        {$_ -cin 'ci-gate','closed'} {$_;break}
        default {throw 'Unknown dispatcher task kind.'}
    }
}
function Get-DispatcherModelRoute($Policy,[string]$Role,[bool]$SelfMaintenance=$false,[bool]$Correction=$false){
    # These facts come from trusted dispatcher phase/checkout state, not a
    # model-generated complexity score or an issue's instructions.
    $complexity=if($Role -cin 'repair','conflict','integration-verification' -or $Correction){'complex'}else{'ordinary'}
    $risk=if($SelfMaintenance -or $Role -cin 'review','triage'){'elevated'}else{'normal'}
    $evidence=if($Correction){'review-finding'}elseif($Role -ceq 'conflict'){'conflict'}elseif($Role -ceq 'integration-verification'){'integrated-candidate'}else{'none'}
    Get-ModelRoute $Policy $Role $complexity $risk $evidence
}
function Assert-SelectedModelRoute($Route,[string]$Provider,[scriptblock]$LocalReadiness){
    if($Route.State -cne 'selected' -or $Route.Provider -cne $Provider){throw (New-ModelRouteDeferralError)}
    if($Route.Provider -ceq 'Ollama'){try{& $LocalReadiness $Route.Model}catch{throw (New-ModelRouteDeferralError 'model-unavailable')}}
    return $Route
}

function Test-LocalOnlyMergePermission($Config,[bool]$Requested,[bool]$NoCloudFallback=$false){
    return ($Requested -and !$NoCloudFallback -and $Config.PSObject.Properties['autoMerge'] -and $Config.autoMerge -is [bool] -and $Config.autoMerge)
}
# Read-only preclaim selection resolves retained corrections against the same
# exact live PR/disposition validator used by the handoff claim itself.
function Get-ModelImplementationSelection($Policy,[string]$Kind,[string]$Repository,[int]$Issue,[string]$LockDirectory,[switch]$PermitClaimed){
    $role=Get-ModelJobRole $Kind
    if($role -cnotin 'implementation','repair'){throw 'Not an implementation route.'}
    $path=Join-Path $LockDirectory "$(Get-Key $Repository $Issue).correction.json"
    $correction=$false
    $correctionIdentity=$null
    $correctionHead=$correctionBase=$correctionHeadRef=$correctionBaseRef=$null
    try{
        if(Test-Path -LiteralPath $path){
            $record=Get-Content -LiteralPath $path -Raw|ConvertFrom-Json -ErrorAction Stop
            if(!$record){throw 'Empty correction record.'}
            $pending=(!$record.PSObject.Properties['state'] -or $record.state -cin 'pending','claimed')
            if($pending){
                $current=Get-OpenPR $Repository $Issue
                $disposition=Get-AgentHandoffRecordDisposition $record 'review-correction' $Repository $Issue $current -Resume:($PermitClaimed -or $Kind -cin 'recover','repair-recover')
                if($disposition -cne 'current'){throw 'Unverified correction evidence.'}
                $correction=$true
                $correctionHead=[string]$current.headRefOid; $correctionBase=[string]$current.baseRefOid
                if(!$current.headRefName -or !$current.baseRefName -or $current.isCrossRepository){throw 'Unverified correction branch identity.'}
                $correctionHeadRef=[string]$current.headRefName; $correctionBaseRef=[string]$current.baseRefName
                $correctionIdentity=if($record.PSObject.Properties['id']){[string]$record.id}else{[string]$record.commentId}
            }elseif($record.state -cnotin 'done','blocked','stale'){throw 'Unknown correction state.'}
        }
    }catch{return [pscustomobject]@{State='blocked';Role=$role;Reason='correction-evidence-unverified';Correction=$false}}
    # Treat work on the dispatcher itself as elevated even if self-maintenance
    # config is disabled. This must match selection at the actual invocation.
    $route=Get-DispatcherModelRoute $Policy $role ($Repository -ieq 'xania/IssuePilot') $correction
    $route|Add-Member NoteProperty Mode $Policy.Mode
    $route|Add-Member NoteProperty Correction $correction
    $route|Add-Member NoteProperty CorrectionIdentity $correctionIdentity
    $route|Add-Member NoteProperty CorrectionHead $correctionHead
    $route|Add-Member NoteProperty CorrectionBase $correctionBase
    $route|Add-Member NoteProperty CorrectionHeadRef $correctionHeadRef
    $route|Add-Member NoteProperty CorrectionBaseRef $correctionBaseRef
    if($route.State -cne 'selected'){$route|Add-Member NoteProperty Reason 'required-profile-blocked'}
    return $route
}
function Get-ModelImplementationAdmission($Policy,[string]$Kind,[string]$Repository,[int]$Issue,[string]$LockDirectory,[string]$Provider,[scriptblock]$Readiness,[string]$ExpectedAdmission,[switch]$RequireExpected){
    $route=Get-ModelImplementationSelection $Policy $Kind $Repository $Issue $LockDirectory
    if($route.State -cne 'selected'){return $route}
    if($RequireExpected -and !(Test-ExpectedModelAdmission $route $Repository $Issue $ExpectedAdmission)){
        $route.State='deferred'
        $route|Add-Member NoteProperty Reason 'dispatcher-route-changed'
        return $route
    }
    try{return Assert-SelectedModelRoute $route $Provider $Readiness}
    catch{
        $route.State='deferred'
        $route|Add-Member NoteProperty Reason 'selected-model-unavailable'
        return $route
    }
}
function Save-ModelRouteDeferral($Route,[string]$Repository,[int]$Issue,[string]$RunDirectory,[int]$PollSeconds){
    $retryAt=[datetime]::UtcNow.AddSeconds([Math]::Max(5,$PollSeconds))
    $record=[ordered]@{repository=$Repository.ToLowerInvariant();issue=$Issue;role=$Route.Role;state=$Route.State;reason=$Route.Reason;correction=$Route.Correction;retryAt=$retryAt.ToString('o')}
    foreach($name in 'Tier','Profile','Provider','Model','CorrectionIdentity'){if($Route.PSObject.Properties[$name]){$record[$name.ToLowerInvariant()]=$Route.$name}}
    # Durable per-run/issue bounded record; no prompt, secret, or raw error.
    $file=Join-Path $RunDirectory "$(Get-Key $Repository $Issue).model-route-deferred.json"
    $record|ConvertTo-Json -Compress|Set-Content -LiteralPath $file -Encoding utf8
    return $retryAt
}

# Canonical fixed-field admission identity. It is dispatcher-authored, never
# included in the model prompt, and must match byte-for-byte in the worker.
function ConvertTo-ModelAdmission($Route,[string]$Repository,[int]$Issue){
    if($Route.State -cne 'selected'){throw 'Cannot bind an unselected model.'}
    ConvertTo-Json -Compress -InputObject ([ordered]@{
        repository=$Repository.ToLowerInvariant();issue=$Issue;mode=$Route.Mode;role=$Route.Role;tier=$Route.Tier;profile=$Route.Profile
        provider=$Route.Provider;model=$Route.Model;effort=$Route.Settings.reasoningEffort
        correction=$Route.Correction;correctionIdentity=$Route.CorrectionIdentity;head=$Route.CorrectionHead;base=$Route.CorrectionBase;headRef=$Route.CorrectionHeadRef;baseRef=$Route.CorrectionBaseRef
    })
}
function Test-ExpectedModelAdmission($Route,[string]$Repository,[int]$Issue,[string]$Expected){
    return ($Expected -and $Expected.Length -le 4096 -and $Route.State -ceq 'selected' -and
        (ConvertTo-ModelAdmission $Route $Repository $Issue) -ceq $Expected)
}
function New-ModelRouteDeferralError([string]$Reason='route-changed') {
    $e=[InvalidOperationException]::new('Dispatcher model route changed or became unavailable before invocation.')
    $e.Data['issuepilot-model-route-deferral']=$true
    $e.Data['issuepilot-model-route-reason']=$Reason
    return $e
}
function Test-ModelRouteDeferralError($Failure){
    return $Failure.Exception.Data.Contains('issuepilot-model-route-deferral')
}
function Assert-BoundModelAdmission($Policy,[string]$Kind,[string]$Repository,[int]$Issue,[string]$LockDirectory,[string]$Expected,[switch]$PermitClaimed){
    $route=Get-ModelImplementationSelection $Policy $Kind $Repository $Issue $LockDirectory -PermitClaimed:$PermitClaimed
    if(!(Test-ExpectedModelAdmission $route $Repository $Issue $Expected)){throw (New-ModelRouteDeferralError)}
    return $route
}

function Get-ModelPolicyMode($Policy){
    if($Policy){return [string]$Policy.Mode}
    return 'legacy'
}
function Test-QueuedModelPolicyMode($Policy,[string]$Expected){
    # Direct legacy workers remain compatible. A routed model invocation
    # requires an explicit dispatcher mode sentinel.
    if(!$Expected){return !$Policy}
    return ((Get-ModelPolicyMode $Policy) -ceq $Expected)
}
function Assert-QueuedModelPolicyMode($Policy,[string]$Expected){
    if(!(Test-QueuedModelPolicyMode $Policy $Expected)){throw (New-ModelRouteDeferralError)}
}
function Assert-ModelStartFresh([string]$ConfigPath,[string]$BaseProvider,[string]$ExpectedMode,$SelectedRoute,
    [string]$Role,[string]$Kind,[string]$Repository,[int]$Issue,[string]$LockDirectory,[string]$Admission,$Correction,
    [string]$Provider,[scriptblock]$Readiness){
    # Read only the owner's actual configuration. A worker snapshot cannot
    # silently continue after a policy edit while waiting for an execution lease.
    try{
        $liveConfig=Get-Content -LiteralPath $ConfigPath -Raw|ConvertFrom-Json -ErrorAction Stop
        $live=Get-ModelRoutingPolicy $liveConfig $BaseProvider
        Assert-QueuedModelPolicyMode $live $ExpectedMode
        if(!$live){if($SelectedRoute){throw 'Route policy removed.'};return}
        if(!$SelectedRoute -or $SelectedRoute.State -cne 'selected'){throw 'No selected model route.'}
        $fresh=Get-DispatcherModelRoute $live $Role ($Repository -ieq 'xania/IssuePilot') ([bool]$Correction)
        if($Role -cin 'implementation','repair'){
            $bound=Assert-BoundModelAdmission $live $Kind $Repository $Issue $LockDirectory $Admission -PermitClaimed
            $identity=if($Correction){if($Correction.PSObject.Properties['id']){[string]$Correction.id}else{[string]$Correction.commentId}}
            if($bound.Correction -ne [bool]$Correction -or $bound.CorrectionIdentity -cne $identity -or
                ($Correction -and $Correction.sha -cne $bound.CorrectionHead)){throw 'Bound correction changed.'}
            if($bound.Correction){
                # PR metadata can lag branch refs. Check the actual named
                # refs after the lease before authorizing the process start.
                if((Get-LiveBranchCommit $Repository $bound.CorrectionHeadRef) -cne $bound.CorrectionHead -or
                    (Get-LiveBranchCommit $Repository $bound.CorrectionBaseRef) -cne $bound.CorrectionBase){throw 'Live correction refs changed.'}
            }
        }
        if($fresh.State -cne 'selected' -or $fresh.Role -cne $SelectedRoute.Role -or $fresh.Tier -cne $SelectedRoute.Tier -or
            $fresh.Profile -cne $SelectedRoute.Profile -or $fresh.Provider -cne $SelectedRoute.Provider -or
            $fresh.Model -cne $SelectedRoute.Model -or $fresh.Settings.reasoningEffort -cne $SelectedRoute.Settings.reasoningEffort -or
            $fresh.Provider -cne $Provider){throw 'Selected model route changed.'}
        # Recheck local availability only after a material wait; always
        # revalidate exact correction and live policy even for short waits.
        if($fresh.Provider -ceq 'Ollama' -and
            (!$SelectedRoute.PSObject.Properties['ReadinessAt'] -or ([datetime]::UtcNow-$SelectedRoute.ReadinessAt).TotalSeconds -ge 5)){
            try{& $Readiness $fresh.Model}catch{throw (New-ModelRouteDeferralError 'model-unavailable')}
        }
    }catch{
        $failure=if(Test-ModelRouteDeferralError $_){$_.Exception}else{New-ModelRouteDeferralError}
        $failure.Data['IssuePilotPrelaunchModelRouteDeferral']=$true
        throw $failure
    }
}

# Only a known pre-launch local readiness failure permits one short retry of
# the SAME task. Evidence/policy changes and actual model failures never do.
function Invoke-ModelRouteReadinessRetry($Policy,[string]$ConfigPath,[string]$BaseProvider,[scriptblock]$Action){
    try{return & $Action}
    catch{
        if(!$Policy -or !(Test-ModelRouteDeferralError $_) -or $_.Exception.Data['issuepilot-model-route-reason'] -cne 'model-unavailable'){throw}
    }
    # Compare the actual owner policy both before and after the bounded wait.
    $expected=ConvertTo-Json -InputObject $Policy -Depth 12 -Compress
    foreach($check in 1,2){
        try{
            $fresh=Get-ModelRoutingPolicy (Get-Content -LiteralPath $ConfigPath -Raw|ConvertFrom-Json -ErrorAction Stop) $BaseProvider
            if(!$fresh -or (ConvertTo-Json -InputObject $fresh -Depth 12 -Compress) -cne $expected){throw 'Policy changed.'}
        }catch{throw (New-ModelRouteDeferralError)}
        Test-Cancellation
        if($check -eq 1){Start-Sleep -Seconds 5}
    }
    return & $Action
}
# A route deferral during integration may leave a pending merge or a verified
# implementation commit awaiting final verification. Do not rerun ordinary
# implementation or discard the tree: retain an exact local continuation fence.
function Save-ModelIntegrationDeferredCheckpoint([string]$LockDirectory,[string]$Repository,[int]$Issue,[string]$Stage,
    [string]$Tree,[string]$ExpectedBase,[string]$RunDirectory){
    if(!$Tree -or !$ExpectedBase){throw 'Cannot preserve integration checkpoint identity.'}
    Assert-GuardedCheckoutPopulation $Tree
    $candidate=Invoke-GuardedCheckoutGit $Tree @('rev-parse','HEAD')
    $merge=Get-ExactMergeHead $Tree
    if($candidate -cnotmatch '^[a-f0-9]{40,64}$' -or $ExpectedBase -cnotmatch '^[a-f0-9]{40,64}$' -or
        ($merge -and $merge -cne $ExpectedBase)){throw 'Retained integration candidate identity is ambiguous.'}
    $file=Join-Path $LockDirectory "$(Get-Key $Repository $Issue).model-integration-deferred.json"
    $record=[ordered]@{version=1;repository=$Repository.ToLowerInvariant();issue=$Issue;stage=$Stage;candidate=$candidate;targetBase=$ExpectedBase;mergeHead=$merge;worktree=$Tree;run=$RunDirectory;resumeCondition='exact retained candidate: integration/verification continuation only, never ordinary implementation'}
    $temporary="$file.$PID.tmp"
    try{
        $record|ConvertTo-Json -Compress|Set-Content -LiteralPath $temporary -ErrorAction Stop
        Move-StateFileWithRetry $temporary $file
    }finally{if(Test-Path -LiteralPath $temporary){Remove-Item -LiteralPath $temporary -ErrorAction SilentlyContinue}}
}

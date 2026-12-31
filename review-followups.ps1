# Durable low-priority review follow-ups. Records contain bounded public-safe
# descriptions only, and are never interpreted as scripts or instructions.
function Write-ReviewFollowupRecord([string]$Path,$Record) {
    $temp="$Path.$PID.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $Record | ConvertTo-Json -Depth 5 -Compress | Set-Content -LiteralPath $temp -ErrorAction Stop
        Move-StateFileWithRetry $temp $Path
    } finally { if(Test-Path -LiteralPath $temp){Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue} }
}
function Get-ReviewFollowupRecordPath([string]$Repository,[int]$Issue,[string]$Head,[string]$LockDirectory) {
    Assert-Repository $Repository
    if($Issue -le 0 -or $Head -cnotmatch '^[a-f0-9]{40}\z'){throw 'Invalid review follow-up identity.'}
    Join-Path $LockDirectory "$(Get-Key $Repository $Issue).review-followups.$Head.json"
}
function Save-IndependentReviewFollowups([string]$Repository,[int]$Issue,[int]$Pull,[string]$Head,$Findings,[string]$LockDirectory) {
    if(!@($Findings).Count){return}
    if($Pull -le 0){throw 'Invalid review pull request.'}
    $path=Get-ReviewFollowupRecordPath $Repository $Issue $Head $LockDirectory
    $record=[pscustomobject]@{repository=$Repository;issue=$Issue;pr=$Pull;head=$Head;warnings=@($Findings);state='pending'}
    Write-ReviewFollowupRecord $path $record
    return $path
}
function Publish-ReviewFollowupRecord([string]$Path,[string]$Repository,[string]$LockDirectory,[string]$ImplementationLabel) {
    try {
        $record=Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if($record.repository -ine $Repository -or $record.state -cne 'pending'){return}
        if(($record.issue -isnot [int] -and $record.issue -isnot [long]) -or $record.issue -le 0 -or ($record.pr -isnot [int] -and $record.pr -isnot [long]) -or $record.pr -le 0 -or
            (Get-ReviewFollowupRecordPath $Repository $record.issue $record.head $LockDirectory) -cne $Path){throw 'Invalid persisted review identity.'}
        # Revalidate bounded diagnostic data before any external write.
        $parsed=ConvertFrom-IndependentReviewReport ("APPROVED"+[Environment]::NewLine+"FOLLOW_UPS_JSON: "+(ConvertTo-Json -InputObject @($record.warnings) -Depth 4 -Compress))
        $record.warnings=$parsed.warnings
        $current=Invoke-Checked gh @('pr','view',"$($record.pr)",'-R',$Repository,'--json','number,url,headRefOid,state,isCrossRepository') | ConvertFrom-Json
        if($current.number -ne $record.pr -or $current.url -ine "https://github.com/$Repository/pull/$($record.pr)" -or $current.isCrossRepository -isnot [bool] -or $current.isCrossRepository){throw 'Review PR identity changed.'}
        if($current.headRefOid -cne $record.head -or $current.state -cnotin 'OPEN','MERGED'){
            $record.state='superseded';Write-ReviewFollowupRecord $Path $record;return
        }
        if(Publish-RepositoryDiagnostics $Repository $record $LockDirectory $ImplementationLabel 'review-followup'){
            $record.state='published';Write-ReviewFollowupRecord $Path $record
        }
    } catch {Write-Warning "Review follow-up reporting deferred in $Repository; local evidence retained." -WarningAction Continue}
}
function Publish-PendingReviewFollowups([string]$Repository,[string]$LockDirectory,[string]$ImplementationLabel,[string[]]$Owners=@()) {
    if($Repository){Assert-Repository $Repository}
    $prefix=if($Repository){(Get-Key $Repository 0) -replace '!0\z','!'}else{''}
    # File names are controlled by the trusted dispatcher; no candidate paths.
    foreach($file in @(Get-ChildItem -LiteralPath $LockDirectory -File -Filter "$prefix*.review-followups.*.json" -ErrorAction SilentlyContinue)){
        if($file.Name -cnotmatch '^(?<owner>[a-z0-9-]+)!(?<repo>[\w.-]+)!\d+\.review-followups\.[a-f0-9]{40}\.json\z'){continue}
        $name="$($Matches.owner)/$($Matches.repo)"
        if($Repository){if($name -ine $Repository){continue};$name=$Repository}
        elseif($Matches.owner -notin $Owners){continue}
        Publish-ReviewFollowupRecord $file.FullName $name $LockDirectory $ImplementationLabel
    }
}
function Record-IndependentReviewFollowups($Review,[string]$Repository,[int]$Issue,[int]$Pull,[string]$Head,[string]$LockDirectory,[string]$ImplementationLabel) {
    if(!$Review.warnings.Count){return}
    try {
        $path=Save-IndependentReviewFollowups $Repository $Issue $Pull $Head $Review.warnings $LockDirectory
        Publish-ReviewFollowupRecord $path $Repository $LockDirectory $ImplementationLabel
    } catch {Write-Warning "Review follow-up reporting could not be recorded in $Repository; original review output retained." -WarningAction Continue}
}

# Validate the machine-only suffix before filtering; malformed evidence fails closed.
function Get-PublicPhaseReport([string[]]$Lines,[switch]$Review) {
    $privateSection=$false
    $seen=@()
    foreach($line in $Lines){
        # An exact inline-code name without a payload is an ordinary citation.
        # Keep malformed, embedded or payload-bearing markers fail-closed.
        $markerNames='(?:KNOWLEDGE_(?:FEEDBACK|OBSERVATIONS)_JSON|PHASE_FINDINGS_JSON|IMPLEMENTATION_HANDOVER_JSON|PHASE_SUMMARY_JSON)'
        $withoutReferences=$line -creplace ('\x60'+$markerNames+'\x60(?!\s*[:{\[])'),''
        if($withoutReferences -match $markerNames){
            $privateSection=$true
            if($line -cnotmatch '^(KNOWLEDGE_FEEDBACK_JSON|KNOWLEDGE_OBSERVATIONS_JSON|PHASE_FINDINGS_JSON|IMPLEMENTATION_HANDOVER_JSON|PHASE_SUMMARY_JSON): (.{1,4096})$' -or $Matches[1] -cin $seen){
                throw 'Ambiguous private report section'
            }
            $seen+= $Matches[1]
            $document=[System.Text.Json.JsonDocument]::Parse($Matches[2])
            $document.Dispose()
            continue
        }
        if($privateSection){
            if(!$line.Trim()){continue}
            if(!$Review -or $line -cnotmatch '^(CI_GROUPS_JSON|FOLLOW_UPS_JSON): (.{1,12000})$'){throw 'Unexpected content after private report section'}
            $document=[System.Text.Json.JsonDocument]::Parse($Matches[2])
            $document.Dispose()
        }
        $line
    }
}

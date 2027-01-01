# Parse only JSON with unique property names (PowerShell property lookup is
# case insensitive). Reject ambiguity before ConvertFrom-Json can collapse it.
function Assert-UniquePhaseJsonElement([System.Text.Json.JsonElement]$Element) {
    if($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Object){
        $names=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach($property in $Element.EnumerateObject()){
            if(!$names.Add($property.Name)){throw 'Duplicate private JSON property'}
            Assert-UniquePhaseJsonElement $property.Value
        }
    } elseif($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::Array){
        foreach($value in $Element.EnumerateArray()){Assert-UniquePhaseJsonElement $value}
    }
}
function Assert-UniquePhaseJson([string]$Json) {
    $document=[System.Text.Json.JsonDocument]::Parse($Json)
    try {Assert-UniquePhaseJsonElement $document.RootElement} finally {$document.Dispose()}
}
function ConvertFrom-UniquePhaseJson([string]$Json) {
    Assert-UniquePhaseJson $Json
    ConvertFrom-Json -InputObject $Json -NoEnumerate -ErrorAction Stop
}
# Validate the machine-only suffix before filtering; malformed evidence fails closed.
function Get-PublicPhaseReport([string[]]$Lines,[switch]$Review) {
    $privateSection=$false
    $seen=@()
    $markerNames='(?:KNOWLEDGE_(?:FEEDBACK|OBSERVATIONS)_JSON|PHASE_FINDINGS_JSON|IMPLEMENTATION_HANDOVER_JSON|PHASE_SUMMARY_JSON)'
    foreach($line in $Lines){
        if($line -match $markerNames){
            $privateSection=$true
            if($line -cnotmatch '^(KNOWLEDGE_FEEDBACK_JSON|KNOWLEDGE_OBSERVATIONS_JSON|PHASE_FINDINGS_JSON|IMPLEMENTATION_HANDOVER_JSON|PHASE_SUMMARY_JSON): (.{1,4096})$' -or $Matches[1] -cin $seen){
                throw 'Ambiguous private report section'
            }
            $seen+= $Matches[1]
            Assert-UniquePhaseJson $Matches[2]
            continue
        }
        if($privateSection){
            if(!$line.Trim()){continue}
            if(!$Review -or $line -cnotmatch '^(CI_GROUPS_JSON|FOLLOW_UPS_JSON): (.{1,12000})$'){throw 'Unexpected content after private report section'}
            Assert-UniquePhaseJson $Matches[2]
        }
        $line
    }
}

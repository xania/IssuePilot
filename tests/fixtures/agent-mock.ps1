$file = $args[[array]::IndexOf($args,'-o')+1]
$prompt = $input -join ' '
if ($prompt -notmatch 'issue #(\d+)') {exit 2}
$id = $Matches[1]
if ($id -eq '8') {
    'pending work' | Set-Content 'unpublished.txt'
    'BLOCKED' | Set-Content $file
    exit 0
}
if ($args -contains 'read-only') {
    if ((Get-Content "$env:FIXTURE/$id") -ne 'agent-review') {exit 3}
    if ($id -eq 4) { 'CHANGES_REQUESTED' | Set-Content $file } else { 'APPROVED' | Set-Content $file }
} elseif ($id -eq 2) {
    'REVIEW','Please clarify.' | Set-Content $file
} else {
    if ($id -ne 1) { "task $id" | Set-Content "file$id" }
    'COMPLETE' | Set-Content $file
}
exit 0

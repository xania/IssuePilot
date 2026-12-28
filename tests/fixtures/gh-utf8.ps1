# Emit exact UTF-8 bytes as gh.exe does, regardless of inherited console encoding.
$ErrorActionPreference='Stop'
function Write-Utf8([string]$Text) {
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes($Text + "`n")
    [Console]::OpenStandardOutput().Write($bytes,0,$bytes.Length)
}
$file=Join-Path $env:ISSUEPILOT_UTF8_TEST_DIR 'comment.json'
if ($args[1] -eq 'user') { Write-Utf8 'fixture'; exit 0 }
if ($args[1] -eq '--method') {
    $body=(Get-Content -LiteralPath $args[5] -Encoding utf8 -Raw | ConvertFrom-Json).body
    if($args[2] -eq 'POST') {
        @{id=1;login='fixture';body=$body}|ConvertTo-Json -Compress|Set-Content -LiteralPath $file -Encoding utf8
        Write-Utf8 '1'; exit 0
    }
    if($args[2] -eq 'PATCH') {
        $comment=Get-Content -LiteralPath $file -Encoding utf8 -Raw|ConvertFrom-Json
        $comment.body=$body
        $comment|ConvertTo-Json -Compress|Set-Content -LiteralPath $file -Encoding utf8
        switch($env:ISSUEPILOT_UTF8_TAMPER) {
            'patch-body' {$comment.body+=' changed'}
            'patch-actor' {$comment.login='other'}
            'patch-id' {$comment.id=2}
        }
        Write-Utf8 ($comment|ConvertTo-Json -Compress); exit 0
    }
}
$comment=Get-Content -LiteralPath $file -Encoding utf8 -Raw|ConvertFrom-Json
if($args[1] -match '/issues/comments/1$') {
    switch($env:ISSUEPILOT_UTF8_TAMPER) {
        'get-body' {$comment.body+=' changed'}
        'get-actor' {$comment.login='other'}
        'get-id' {$comment.id=2}
    }
}
Write-Utf8 ($comment|ConvertTo-Json -Compress)
exit 0

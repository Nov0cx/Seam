# PreToolUse(write_file|edit_file): block edits inside vendor/ or build/.
$ErrorActionPreference = 'Stop'

$raw = [Console]::In.ReadToEnd()
if ([string]::IsNullOrWhiteSpace($raw)) {
    Write-Output '{"decision":"allow"}'
    exit 0
}

try {
    $payload = $raw | ConvertFrom-Json
} catch {
    Write-Output '{"decision":"allow"}'
    exit 0
}

$path = $payload.toolCall.args.Path
if ([string]::IsNullOrWhiteSpace($path)) {
    Write-Output '{"decision":"allow"}'
    exit 0
}

$root = Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent
try {
    $full = [System.IO.Path]::GetFullPath($path)
} catch {
    Write-Output '{"decision":"allow"}'
    exit 0
}

if (-not $full.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Output '{"decision":"allow"}'
    exit 0
}

$rel = $full.Substring($root.Length).TrimStart('\', '/').Replace('\', '/')

if ($rel -match '^(vendor|build)/') {
    $resp = @{
        decision = 'deny'
        reason   = "Edit blocked: '$rel' is inside vendor/ (pinned third-party code) or build/ (generated output)."
    } | ConvertTo-Json -Compress
    Write-Output $resp
    exit 0
}

Write-Output '{"decision":"allow"}'
exit 0

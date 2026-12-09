# PostToolUse(write_file|edit_file): validate seam-sketch/ when a .sm or .smi file inside it is edited.
$ErrorActionPreference = 'Stop'

$raw = [Console]::In.ReadToEnd()
if ([string]::IsNullOrWhiteSpace($raw)) {
    Write-Output '{}'
    exit 0
}

try {
    $payload = $raw | ConvertFrom-Json
} catch {
    Write-Output '{}'
    exit 0
}

if ($payload.error) {
    Write-Output '{}'
    exit 0
}

$path = $payload.toolCall.args.Path
if ([string]::IsNullOrWhiteSpace($path) -or $path -notmatch '\.smi?$') {
    Write-Output '{}'
    exit 0
}

$root = Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent
try {
    $full = [System.IO.Path]::GetFullPath($path)
} catch {
    Write-Output '{}'
    exit 0
}

if (-not $full.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Output '{}'
    exit 0
}

$rel = $full.Substring($root.Length).TrimStart('\', '/').Replace('\', '/')
if ($rel -notmatch '^seam-sketch/') {
    Write-Output '{}'
    exit 0
}

$seamExe = Join-Path $root 'build\seam.exe'
if (-not (Test-Path $seamExe)) {
    Write-Output '{}'
    exit 0
}

Push-Location $root
try {
    $out = & $seamExe check seam-sketch 2>&1 | Out-String
    $code = $LASTEXITCODE
} finally {
    Pop-Location
}

if ($code -ne 0) {
    $msg = "File saved, but ``seam check seam-sketch`` failed:`n$($out.Trim())"
    $resp = @{ overwriteResult = $msg } | ConvertTo-Json -Compress
    Write-Output $resp
    exit 0
}

Write-Output '{}'
exit 0

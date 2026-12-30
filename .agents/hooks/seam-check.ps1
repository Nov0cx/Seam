# PostToolUse(write_file|edit_file, Claude Code: Write|Edit|MultiEdit): parse edited .sm/.smi files with `seam check`.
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

# Claude Code sends hook_event_name and tool_input; the other agent sends toolCall.
$isClaude = $null -ne $payload.hook_event_name
$path = if ($isClaude) { $payload.tool_input.file_path } else { $payload.toolCall.args.Path }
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
if ($rel -match '^(vendor|build|tests/error)/') {
    Write-Output '{}'
    exit 0
}

$seamExe = Join-Path $root 'build\stage1\seam.exe'
if (-not (Test-Path $seamExe)) {
    $seamExe = Join-Path $root 'build\stage0\seam.exe'
    if (-not (Test-Path $seamExe)) {
        Write-Output '{}'
        exit 0
    }
}

Push-Location $root
try {
    $out = & $seamExe check $rel 2>&1 | Out-String
    $code = $LASTEXITCODE
} finally {
    Pop-Location
}

if ($code -ne 0) {
    $msg = "File saved, but ``seam check $rel`` failed:`n$($out.Trim())"
    if ($isClaude) {
        $resp = @{ decision = 'block'; reason = $msg } | ConvertTo-Json -Compress
    } else {
        $resp = @{ overwriteResult = $msg } | ConvertTo-Json -Compress
    }
    Write-Output $resp
    exit 0
}

Write-Output '{}'
exit 0

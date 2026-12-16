# PostToolUse(write_file|edit_file, Claude Code: Write|Edit|MultiEdit): format edited .odin files with `thor fmt`
# and run `odin check` on the containing package.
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
if ([string]::IsNullOrWhiteSpace($path) -or $path -notmatch '\.odin$') {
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
if ($rel -match '^(vendor|build)/') {
    Write-Output '{}'
    exit 0
}

if (Get-Command thor -ErrorAction SilentlyContinue) {
    Push-Location $root
    try {
        & thor fmt -w $full *> $null
    } finally {
        Pop-Location
    }
}

# `odin check` ignores _test.odin files, so skip checking when only a test file changed.
if ($rel -match '_test\.odin$') {
    Write-Output '{}'
    exit 0
}

if (-not (Get-Command odin -ErrorAction SilentlyContinue)) {
    Write-Output '{}'
    exit 0
}

$dir = (Split-Path -Path $rel -Parent).Replace('\', '/')
if ([string]::IsNullOrEmpty($dir)) {
    $odinArgs = @('check', $rel, '-file', "-collection:seam=$root")
    $label = $rel
} elseif ($dir -eq 'compiler' -or $dir -match '^tools/[^/]+$') {
    $odinArgs = @('check', $dir, "-collection:seam=$root")
    $label = $dir
} else {
    $odinArgs = @('check', $dir, '-no-entry-point', "-collection:seam=$root")
    $label = $dir
}

Push-Location $root
try {
    $out = & odin @odinArgs 2>&1 | Out-String
    $code = $LASTEXITCODE
} finally {
    Pop-Location
}

if ($code -ne 0) {
    $msg = "File saved and formatted, but ``odin check $label`` failed:`n$($out.Trim())"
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

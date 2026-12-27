# PreToolUse(write_file|edit_file, Claude Code: Write|Edit|MultiEdit|NotebookEdit): block edits inside vendor/ or build/.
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

# Claude Code sends hook_event_name and tool_input; the other agent sends toolCall.
$isClaude = $null -ne $payload.hook_event_name
$allow = if ($isClaude) { '{}' } else { '{"decision":"allow"}' }
$path = if ($isClaude) {
    if ($payload.tool_input.file_path) { $payload.tool_input.file_path } else { $payload.tool_input.notebook_path }
} else {
    $payload.toolCall.args.Path
}
if ([string]::IsNullOrWhiteSpace($path)) {
    Write-Output $allow
    exit 0
}

$root = Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent
try {
    $full = [System.IO.Path]::GetFullPath($path)
} catch {
    Write-Output $allow
    exit 0
}

if (-not $full.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Output $allow
    exit 0
}

$rel = $full.Substring($root.Length).TrimStart('\', '/').Replace('\', '/')

if ($rel -match '^(vendor|build)/') {
    $reason = "Edit blocked: '$rel' is inside vendor/ (pinned third-party code) or build/ (generated output)."
    if ($isClaude) {
        $resp = @{
            hookSpecificOutput = @{
                hookEventName            = 'PreToolUse'
                permissionDecision       = 'deny'
                permissionDecisionReason = $reason
            }
        } | ConvertTo-Json -Compress -Depth 3
    } else {
        $resp = @{ decision = 'deny'; reason = $reason } | ConvertTo-Json -Compress
    }
    Write-Output $resp
    exit 0
}

Write-Output $allow
exit 0

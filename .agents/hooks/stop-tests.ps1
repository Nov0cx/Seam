# Stop: build and run the compiler unit tests when compiler/ has uncommitted .sm or .smi changes.
# Skips if already continuing from a Stop hook, if stopped abnormally, or if the change set hash matches.
$ErrorActionPreference = 'Stop'

$raw = [Console]::In.ReadToEnd()
if ([string]::IsNullOrWhiteSpace($raw)) {
    Write-Output '{"decision":"stop"}'
    exit 0
}

try {
    $payload = $raw | ConvertFrom-Json
} catch {
    Write-Output '{"decision":"stop"}'
    exit 0
}

# Claude Code sends hook_event_name and stop_hook_active, and continues on decision 'block'.
$isClaude = $null -ne $payload.hook_event_name
$done = if ($isClaude) { '{}' } else { '{"decision":"stop"}' }
if ($isClaude) {
    if ($payload.stop_hook_active -eq $true) {
        Write-Output '{}'
        exit 0
    }
} elseif ($payload.continuationActive -eq $true -or $payload.terminationReason -ne 'NO_TOOL_CALL') {
    Write-Output $done
    exit 0
}

$root = Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent
$seamExe = Join-Path $root 'build\stage0\seam.exe'
if (-not (Test-Path $seamExe) -or -not (Get-Command git -ErrorAction SilentlyContinue)) {
    Write-Output $done
    exit 0
}

Push-Location $root
try {
    $diffFiles = @(& git diff --name-only HEAD -- 'compiler/*.sm' 'compiler/**/*.sm' 'compiler/*.smi' 'compiler/**/*.smi' 2>$null)
    $untracked = @(& git ls-files --others --exclude-standard -- 'compiler/*.sm' 'compiler/**/*.sm' 'compiler/*.smi' 'compiler/**/*.smi' 2>$null)
    $files = @($diffFiles + $untracked | Where-Object { $_ } | Sort-Object -Unique)

    if ($files.Count -eq 0) {
        Write-Output $done
        exit 0
    }

    # Hash the diff and the untracked contents to avoid re-running identical state.
    $hashInput = (& git diff HEAD -- $files 2>$null | Out-String)
    foreach ($u in $untracked) {
        $uPath = Join-Path $root $u
        if (Test-Path $uPath) {
            $hashInput += "`n--- $u ---`n" + (Get-Content -Raw -Path $uPath -ErrorAction SilentlyContinue)
        }
    }

    $sha = [System.Security.Cryptography.SHA256]::Create()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($hashInput)
    $hash = ([System.BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()

    $buildDir = Join-Path $root 'build'
    if (-not (Test-Path $buildDir)) {
        New-Item -ItemType Directory -Path $buildDir | Out-Null
    }
    $stamp = Join-Path $buildDir '.stop-tests'
    if ((Test-Path $stamp) -and ((Get-Content -Raw -Path $stamp).Trim() -eq $hash)) {
        Write-Output $done
        exit 0
    }

    $out = & $seamExe build compiler/Build.sm -no-warnings - test out=build/stop-tests 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        $lines = ($out -split "`r?`n") | Where-Object { $_ -match 'FAIL|error:|leaked|panic' } | Select-Object -First 30
        if (-not $lines) {
            $lines = ($out -split "`r?`n") | Select-Object -Last 20
        }
        $reason = "Compiler unit tests failed:`n" + ($lines -join "`n") + "`nFix the failing tests before finishing."
        $resp = @{
            decision = if ($isClaude) { 'block' } else { 'continue' }
            reason   = $reason
        } | ConvertTo-Json -Compress
        Write-Output $resp
        exit 0
    }

    Set-Content -Path $stamp -Value $hash -NoNewline
} finally {
    Pop-Location
}

Write-Output $done
exit 0

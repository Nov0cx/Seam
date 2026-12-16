# Stop: run `odin test` on compiler packages with uncommitted .odin changes.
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

if (-not (Get-Command odin -ErrorAction SilentlyContinue) -or -not (Get-Command git -ErrorAction SilentlyContinue)) {
    Write-Output $done
    exit 0
}

$root = Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent

Push-Location $root
try {
    $diffFiles = @(& git diff --name-only HEAD -- 'compiler-bootstrap/*.odin' 'compiler-bootstrap/**/*.odin' 2>$null)
    $untracked = @(& git ls-files --others --exclude-standard -- 'compiler-bootstrap/*.odin' 'compiler-bootstrap/**/*.odin' 2>$null)
    $files = @($diffFiles + $untracked | Where-Object { $_ -and $_ -match '\.odin$' } | Sort-Object -Unique)

    if ($files.Count -eq 0) {
        Write-Output $done
        exit 0
    }

    $pkgs = New-Object System.Collections.Generic.HashSet[string]
    foreach ($f in $files) {
        if ($f -match '^compiler-bootstrap/([^/]+)/') {
            $pkg = "compiler-bootstrap/$($Matches[1])"
            $pkgPath = Join-Path $root $pkg
            if ((Test-Path $pkgPath) -and (Get-ChildItem -Path $pkgPath -Filter '*.odin' | Select-String -Quiet '@\(test\)')) {
                [void]$pkgs.Add($pkg)
            }
        } elseif ($f -match '^compiler-bootstrap/[^/]+\.odin$') {
            [void]$pkgs.Add('compiler-bootstrap')
        }
    }

    if ($pkgs.Count -eq 0) {
        Write-Output $done
        exit 0
    }

    $sortedPkgs = @($pkgs | Sort-Object)

    # Hash package list + diff + untracked contents to avoid re-running identical state.
    $hashInput = ($sortedPkgs -join "`n") + "`n" + (& git diff HEAD -- $files 2>$null | Out-String)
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
    Set-Content -Path $stamp -Value $hash -NoNewline

    $failed = @()
    $log = ''
    foreach ($pkg in $sortedPkgs) {
        $out = & odin test $pkg "-collection:seam=$root" -debug 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            $failed += $pkg
            $lines = ($out -split "`r?`n") | Where-Object { $_ -match 'FAIL|Error|error:|leak:|bad free:|panic|\[ERROR\]' } | Select-Object -First 30
            if (-not $lines) {
                $lines = ($out -split "`r?`n") | Select-Object -Last 20
            }
            $log += "`n== $pkg ==`n" + ($lines -join "`n")
        }
    }

    if ($failed.Count -gt 0) {
        $reason = "Unit tests failed for changed compiler packages ($($failed -join ', ')):$log`nFix the failing tests before finishing."
        $resp = @{
            decision = if ($isClaude) { 'block' } else { 'continue' }
            reason   = $reason
        } | ConvertTo-Json -Compress
        Write-Output $resp
        exit 0
    }
} finally {
    Pop-Location
}

Write-Output $done
exit 0

# Runs compile-speed benchmarks over multiple iterations and prints average wall and per-phase times.
# -Jobs N (Seam compiler only) passes -jobs N and -no-cache, and adds the self-build workloads with the cache.
# -Only runs only the workloads whose name starts with one of the given prefixes (for example "run-").
param(
    [string]$Compiler = ".\build\bench\seam.exe",
    [int]$Runs = 5,
    [int]$Warmup = 1,
    [int]$Jobs = 0,
    [string]$EditFile = "compiler/modules/Check/stmt.sm",
    [string[]]$Only = @()
)

$ErrorActionPreference = "Continue"
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

function Invoke-Bench {
    param(
        [string]$Name,
        [int]$Lines,
        [string[]]$Arguments,
        [string[]]$MetaArgs = @(),
        [string[]]$Flags = $script:SeamFlags,
        [int]$Iter = $Runs,
        [scriptblock]$BeforeRun = $null
    )

    if ($Only.Count -gt 0 -and -not ($Only | Where-Object { $Name.StartsWith($_) })) { return }
    $Arguments = $Arguments + $Flags
    if ($MetaArgs.Count -gt 0) { $Arguments = $Arguments + @("-") + $MetaArgs }

    Write-Host "Running $Name ($Warmup warmup + $Iter runs)..."
    # Warmup
    for ($w = 0; $w -lt $Warmup; $w++) {
        $null = & $Compiler @Arguments 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Error "Benchmark '$Name' failed during warmup (exit $LASTEXITCODE)"
            exit 1
        }
    }

    $keys = @("wall", "total", "load", "lex", "parse", "check", "lower", "#run", "backend", "llvm emit", "llvm opt", "llvm obj", "runtime", "link")
    $sums = @{}
    foreach ($k in $keys) { $sums[$k] = 0.0 }
    $wallMin = [double]::PositiveInfinity
    $wallMax = 0.0
    $fileCount = 0

    for ($r = 0; $r -lt $Iter; $r++) {
        if ($BeforeRun) { & $BeforeRun }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $out = & $Compiler @Arguments 2>&1
        $sw.Stop()
        if ($LASTEXITCODE -ne 0) {
            Write-Host ($out -join "`n")
            Write-Error "Benchmark '$Name' failed on run $($r+1) (exit $LASTEXITCODE)"
            exit 1
        }
        $wallMs = $sw.Elapsed.TotalMilliseconds
        $sums["wall"] += $wallMs
        if ($wallMs -lt $wallMin) { $wallMin = $wallMs }
        if ($wallMs -gt $wallMax) { $wallMax = $wallMs }

        foreach ($line in $out) {
            $s = "$line"
            if ($s -match '^timings \((\d+) files?\):') {
                $fileCount = [int]$Matches[1]
            } elseif ($s -match '^\s*(load|lex|parse|check|lower|#run|backend|codegen|llvm emit|llvm opt|llvm obj|llvm|runtime|link|other|total)\s+([0-9.]+)\s+ms') {
                $phase = $Matches[1]
                $ms = [double]$Matches[2]
                $sums[$phase] += $ms
            }
        }
    }

    $avg = @{}
    foreach ($k in $keys) { $avg[$k] = $sums[$k] / $Iter }
    Write-Host ("  -> avg wall={0:F1} ms (min={1:F1}, max={2:F1}), lex={3:F1}, parse={4:F1}, check={5:F1}, lower={6:F1}, backend={7:F1}" -f $avg["wall"], $wallMin, $wallMax, $avg["lex"], $avg["parse"], $avg["check"], $avg["lower"], $avg["backend"])

    $locPerSec = if ($Lines -gt 0 -and $avg["wall"] -gt 0) { [math]::Round($Lines / ($avg["wall"] / 1000.0)) } else { 0 }
    $feMs = $avg["lex"] + $avg["parse"] + $avg["check"] + $avg["lower"]
    $feLocPerSec = if ($Lines -gt 0 -and $feMs -gt 0) { [math]::Round($Lines / ($feMs / 1000.0)) } else { 0 }

    [PSCustomObject]@{
        Name        = $Name
        Files       = $fileCount
        Lines       = $Lines
        WallMs      = [math]::Round($avg["wall"], 1)
        WallMinMs   = [math]::Round($wallMin, 1)
        WallMaxMs   = [math]::Round($wallMax, 1)
        TotalMs     = [math]::Round($avg["total"], 1)
        LoadMs      = [math]::Round($avg["load"], 1)
        LexMs       = [math]::Round($avg["lex"], 1)
        ParseMs     = [math]::Round($avg["parse"], 1)
        CheckMs     = [math]::Round($avg["check"], 1)
        LowerMs     = [math]::Round($avg["lower"], 1)
        RunMs       = [math]::Round($avg["#run"], 1)
        BackendMs   = [math]::Round($avg["backend"], 1)
        EmitMs      = [math]::Round($avg["llvm emit"], 1)
        OptMs       = [math]::Round($avg["llvm opt"], 1)
        ObjMs       = [math]::Round($avg["llvm obj"], 1)
        LinkMs      = [math]::Round($avg["link"], 1)
        LocPerSec   = $locPerSec
        FeLocPerSec = $feLocPerSec
    }
}

Write-Host "Compiler: $Compiler (warmup=$Warmup, runs=$Runs)"
$cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name
$odinVer = (& odin version 2>&1) -join " "
$clangVer = ((& clang --version 2>&1) | Select-Object -First 1)
Write-Host "CPU: $cpu"
Write-Host "Odin: $odinVer"
Write-Host "Clang: $clangVer"
Write-Host ""

$stdlibLines = (Get-ChildItem -Path .\modules -Recurse -Include *.sm,*.smi | ForEach-Object { (Get-Content $_).Count } | Measure-Object -Sum).Sum
$buildExampleLines = (Get-ChildItem -Path .\examples\10_build -Recurse -Include *.sm,*.smi | ForEach-Object { (Get-Content $_).Count } | Measure-Object -Sum).Sum
$multi50Lines = (Get-ChildItem -Path .\build\bench\multi50 -Recurse -Include *.sm | ForEach-Object { (Get-Content $_).Count } | Measure-Object -Sum).Sum
$multi100Lines = (Get-ChildItem -Path .\build\bench\multi100 -Recurse -Include *.sm | ForEach-Object { (Get-Content $_).Count } | Measure-Object -Sum).Sum
$benchLines = (Get-Content .\build\bench\bench.sm).Count
$runLines = (Get-Content .\tools\bench\run_heavy.sm).Count
$runManyLines = (Get-Content .\build\bench\run_many.sm).Count
$selfLines = (Get-ChildItem -Path .\compiler, .\modules -Recurse -Include *.sm,*.smi | ForEach-Object { (Get-Content $_).Count } | Measure-Object -Sum).Sum
$selfArgs = @("build", "compiler/Build.sm", "-no-warnings", "-timings")
$selfMeta = @("out=build/bench/self")
$script:SeamFlags = if ($Jobs -gt 0) { @("-jobs", "$Jobs", "-no-cache") } else { @() }

$results = @()
$results += Invoke-Bench -Name "stdlib-lib (-O0)"        -Lines $stdlibLines   -Arguments @("build", "tools/bench/stdlib_lib.sm", "-build-mode", "lib", "-o", "build/bench/seam_stdlib.lib", "-no-warnings", "-timings")
$results += Invoke-Bench -Name "stdlib-lib (-O2)"        -Lines $stdlibLines   -Arguments @("build", "tools/bench/stdlib_lib.sm", "-build-mode", "lib", "-release", "-o", "build/bench/seam_stdlib_rel.lib", "-no-warnings", "-timings")
$results += Invoke-Bench -Name "build-example (-O0)"     -Lines $buildExampleLines -Arguments @("build", "examples/10_build/Build.sm", "-no-warnings", "-timings")
$results += Invoke-Bench -Name "build-example (-O2)"     -Lines $buildExampleLines -Arguments @("build", "examples/10_build/Build.sm", "-no-warnings", "-timings") -MetaArgs @("release")
$results += Invoke-Bench -Name "build-example (test)"    -Lines $buildExampleLines -Arguments @("build", "examples/10_build/Build.sm", "-no-warnings", "-timings") -MetaArgs @("test")
$results += Invoke-Bench -Name "multi50 (50 mods, -O0)"  -Lines $multi50Lines  -Arguments @("build", "build/bench/multi50/main.sm", "-o", "build/bench/multi50/main.exe", "-no-warnings", "-timings")
$results += Invoke-Bench -Name "multi100 (100 mods,-O0)" -Lines $multi100Lines -Arguments @("build", "build/bench/multi100/main.sm", "-o", "build/bench/multi100/main.exe", "-no-warnings", "-timings")
$results += Invoke-Bench -Name "single-93k (-O0)"        -Lines $benchLines    -Arguments @("build", "build/bench/bench.sm", "-o", "build/bench/bench.exe", "-no-warnings", "-timings")
$results += Invoke-Bench -Name "run-heavy (#run)"        -Lines $runLines      -Arguments @("build", "tools/bench/run_heavy.sm", "-o", "build/bench/run_heavy.exe", "-no-warnings", "-timings")
$results += Invoke-Bench -Name "run-many (#run)"         -Lines $runManyLines  -Arguments @("build", "build/bench/run_many.sm", "-o", "build/bench/run_many.exe", "-no-warnings", "-timings")
$results += Invoke-Bench -Name "self (cold)"             -Lines $selfLines     -Arguments $selfArgs -MetaArgs $selfMeta

if ($Jobs -gt 0 -and ($Only.Count -eq 0 -or ($Only | Where-Object { "self (cache".StartsWith($_) }))) {
    $cacheFlags = @("-jobs", "$Jobs")
    $null = & $Compiler clean-cache 2>&1
    $results += Invoke-Bench -Name "self (cache, no change)" -Lines $selfLines -Arguments $selfArgs -MetaArgs $selfMeta -Flags $cacheFlags

    # Each run puts one more empty line at the start of $EditFile. The line numbers of its
    # procedures change, so the object batch of the file is not in the cache.
    $editPath = (Resolve-Path $EditFile).Path
    $original = [System.IO.File]::ReadAllBytes($editPath)
    $script:editLines = 0
    $edit = {
        $script:editLines += 1
        $prefix = [System.Text.Encoding]::ASCII.GetBytes("`n" * $script:editLines)
        [System.IO.File]::WriteAllBytes($editPath, [byte[]]($prefix + $original))
    }
    try {
        $results += Invoke-Bench -Name "self (cache, 1 file)" -Lines $selfLines -Arguments $selfArgs -MetaArgs $selfMeta -Flags $cacheFlags -BeforeRun $edit
    } finally {
        [System.IO.File]::WriteAllBytes($editPath, $original)
    }
}

$results | Format-Table -AutoSize Name, Files, Lines, WallMs, TotalMs, LexMs, ParseMs, CheckMs, LowerMs, RunMs, BackendMs, LocPerSec, FeLocPerSec
Write-Host ""
Write-Host "Backend breakdown (ms):"
$results | Format-Table -AutoSize Name, BackendMs, EmitMs, OptMs, ObjMs, LinkMs, WallMinMs, WallMaxMs

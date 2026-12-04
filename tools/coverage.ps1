# coverage.ps1 - line and function coverage of the unit tests (cargo test), source based.
#
# Usage:
#   pwsh -NoProfile -File tools\coverage.ps1 [-Html] [-Keep]
#
# What it does:
#   1. Builds and runs the unit tests (cargo test --workspace) with -C instrument-coverage in its
#      own target folder, target\coverage, so the normal build in target\ is not touched.
#   2. Merges the raw profiles (llvm-profdata merge) and writes the reports to .work\coverage:
#        report.txt     llvm-cov report: regions, functions and lines per source file
#        summary.txt    a short summary: the line and function coverage per file, the core first
#        functions.txt  the functions of the core module with their counts (0 = never run)
#        html\          llvm-cov show as HTML, line by line (only with -Html)
#   3. Prints the line coverage per file of the core module (src\union.rs, src\journal.rs).
#
# The test files (tests.rs, *_tests.rs, such as src\journal\tests.rs) and the code of other crates
# are not counted. In functions.txt a closure is listed under the name of the function that holds
# it, marked "(closure)".
# It needs the LLVM tools of the pinned compiler (rust-toolchain.toml): the rustup component
# llvm-tools. Without them it stops with a message that says how to add them. It is not a step
# of tools\check.ps1 (it builds everything once more: about 30 s when the build is up to date,
# a few minutes the first time).
# -Keep keeps the raw profiles (.work\coverage\profraw); by default they are removed at the end.
#
# @relation(ISSUE-17, scope=file)
param([switch]$Html, [switch]$Keep)

. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-BuildEnv

# The files of the core module (the union logic and its journal), relative to the crate folder.
$CoreFiles = @('src\union.rs', 'src\journal.rs')
$CrateDir = Join-Path $RepoRoot 'crates\winunionfs'

# ------------------------------------------------------------------ the LLVM tools
$sysroot = (& rustc --print sysroot).Trim()
$hostLine = (& rustc -vV | Where-Object { $_ -like 'host:*' })
$hostTriple = ($hostLine -replace '^host:\s*', '').Trim()
$llvmBin = Join-Path $sysroot "lib\rustlib\$hostTriple\bin"
$profdata = Join-Path $llvmBin 'llvm-profdata.exe'
$llvmCov = Join-Path $llvmBin 'llvm-cov.exe'
if (-not (Test-Path -LiteralPath $profdata) -or -not (Test-Path -LiteralPath $llvmCov)) {
    Write-Host "coverage: the LLVM tools of the compiler are missing (no llvm-profdata.exe or llvm-cov.exe in $llvmBin)."
    Write-Host 'Add them to the pinned toolchain once, with the same rustup that builds this repository:'
    Write-Host '    rustup component add llvm-tools'
    Write-Host '(with a private toolchain, load tools\local-env.ps1 first, so RUSTUP_HOME points to it).'
    exit 2
}

# ------------------------------------------------------------------ folders
$OutDir = Join-Path $RepoRoot '.work\coverage'
$ProfDir = Join-Path $OutDir 'profraw'
$TargetDir = Join-Path $RepoRoot 'target\coverage'
if (Test-Path -LiteralPath $OutDir) { Remove-Item -LiteralPath $OutDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path $ProfDir | Out-Null

# ------------------------------------------------------------------ build and run the tests
# RUSTFLAGS replaces the rustflags of .cargo\config.toml, so the static C runtime is named again.
$saved = @{ RUSTFLAGS = $env:RUSTFLAGS; LLVM_PROFILE_FILE = $env:LLVM_PROFILE_FILE; CARGO_INCREMENTAL = $env:CARGO_INCREMENTAL }
$env:RUSTFLAGS = '-C target-feature=+crt-static -C instrument-coverage'
$env:LLVM_PROFILE_FILE = Join-Path $ProfDir 'unit-%p-%m.profraw'
$env:CARGO_INCREMENTAL = '0'
$testLog = Join-Path $OutDir 'cargo-test.txt'
Push-Location $RepoRoot
try {
    & cargo test --workspace --locked --target-dir $TargetDir 2>&1 | Tee-Object -FilePath $testLog | Out-Host
    $testRc = $LASTEXITCODE
    # The test programs that were run (no new build: the same flags and target folder).
    $json = & cargo test --workspace --locked --target-dir $TargetDir --no-run --message-format=json 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'cargo test --no-run failed' }
} finally {
    Pop-Location
    foreach ($k in $saved.Keys) { Set-Item -Path "env:$k" -Value $saved[$k] }
}
if ($testRc -ne 0) {
    Write-Host "coverage: cargo test failed (exit code $testRc); see $testLog. The numbers below count the tests that ran."
}
$objects = @($json | ForEach-Object {
        try { $m = $_ | ConvertFrom-Json } catch { return }
        if ($m.reason -eq 'compiler-artifact' -and $m.profile.test -and $m.executable) { $m.executable }
    } | Sort-Object -Unique)
if ($objects.Count -eq 0) { throw 'coverage: cargo test --no-run named no test program' }

# ------------------------------------------------------------------ merge and report
$profiles = @(Get-ChildItem -LiteralPath $ProfDir -Filter '*.profraw' | ForEach-Object FullName)
if ($profiles.Count -eq 0) { throw "coverage: the tests wrote no raw profile into $ProfDir" }
$merged = Join-Path $OutDir 'unit.profdata'
Invoke-Checked 'llvm-profdata merge' { & $profdata merge -sparse -o $merged @profiles }

# Not counted: the test files, the standard library, other crates (registry, git checkouts), and
# code generated into the build folder (the WinFsp bindings).
$ignore = '([\\/]tests\.rs$)|(_tests\.rs$)|([\\/]rustc[\\/])|([\\/]\.?cargo[\\/](registry|git)[\\/])|([\\/]target[\\/])'
# llvm-cov takes the first program as a plain argument and the others with -object.
$objArgs = @($objects[0])
foreach ($o in ($objects | Select-Object -Skip 1)) { $objArgs += @('-object', $o) }
$common = @("-instr-profile=$merged", "-ignore-filename-regex=$ignore") + $objArgs
$inv = [Globalization.CultureInfo]::InvariantCulture
function Format-Pct($Part) { [string]::Format($inv, '{0,5:0.0} % ({1}/{2})', [double]$Part.percent, $Part.covered, $Part.count) }

# A short readable name from a Rust symbol name (v0 mangling: the path parts are <length><name>).
# It is not a full demangler; it only lists the names in the path, for example
# winunionfs::union::Union::list_dir::copy_up_tree.
function Get-ShortName([string]$Mangled) {
    if (-not $Mangled.StartsWith('_R')) { return $Mangled }
    $parts = [System.Collections.Generic.List[string]]::new()
    # start at the crate root (C, an optional disambiguator s..._, then the crate name)
    $m = [regex]::Match($Mangled, 'C(?:s[0-9A-Za-z]*_)?(?=\d)')
    $i = if ($m.Success) { $m.Index + $m.Length } else { 2 }
    while ($i -lt $Mangled.Length) {
        if ([char]::IsDigit($Mangled[$i]) -and -not [char]::IsDigit($Mangled[$i - 1])) {
            $j = $i
            while ($j -lt $Mangled.Length -and [char]::IsDigit($Mangled[$j])) { $j++ }
            $n = [int]$Mangled.Substring($i, $j - $i)
            if ($j -lt $Mangled.Length -and $Mangled[$j] -eq '_') { $j++ }
            if ($n -gt 0 -and $j + $n -le $Mangled.Length -and $Mangled.Substring($j, 1) -match '[A-Za-z_]') {
                $parts.Add($Mangled.Substring($j, $n))
                $i = $j + $n
                continue
            }
        }
        $i++
    }
    if ($parts.Count -eq 0) { return $Mangled }
    return ($parts -join '::')
}

$reportTxt = Join-Path $OutDir 'report.txt'
Invoke-Checked 'llvm-cov report' { & $llvmCov report @common | Set-Content -LiteralPath $reportTxt -Encoding utf8 }
$exportJson = Join-Path $OutDir 'export.json'
Invoke-Checked 'llvm-cov export' { & $llvmCov export -summary-only @common | Set-Content -LiteralPath $exportJson -Encoding utf8 }
if ($Html) {
    $htmlDir = Join-Path $OutDir 'html'
    Invoke-Checked 'llvm-cov show' { & $llvmCov show -format=html "-output-dir=$htmlDir" -show-line-counts-or-regions @common | Out-Null }
}

# The functions of the core module with their execution counts (demangled names).
$funcTxt = Join-Path $OutDir 'functions.txt'
$fn = [System.Collections.Generic.List[string]]::new()
$fn.Add('Lines covered / lines of each function of the core module; the least covered first. A closure is listed under the name of the function that holds it, marked (closure).')
foreach ($f in $CoreFiles) {
    $path = Join-Path $CrateDir $f
    $lines = & $llvmCov report -show-functions "-instr-profile=$merged" @objArgs -- $path 2>&1
    if ($LASTEXITCODE -ne 0) { throw "llvm-cov report -show-functions failed for ${f}: $lines" }
    $fn.Add('')
    $fn.Add("== $f")
    $items = foreach ($l in $lines) {
        # Name Regions Miss Cover Lines Miss Cover Branches Miss Cover
        $c = -split "$l"
        if ($c.Count -eq 10 -and $c[0] -match '^_R') {
            $total = [int]$c[4]; $miss = [int]$c[5]
            # v0 mangling: a path that starts with NC (after an optional I for generics) is a closure
            $nm = (Get-ShortName $c[0]) + $(if ($c[0] -match '^_RI?NC') { ' (closure)' } else { '' })
            [pscustomobject]@{ Name = $nm; Covered = $total - $miss; Total = $total; Pct = if ($total) { ($total - $miss) / $total } else { 1 } }
        }
    }
    foreach ($it in ($items | Sort-Object Pct, Name)) { $fn.Add(('  {0,4}/{1,-4} {2}' -f $it.Covered, $it.Total, $it.Name)) }
}
$fn | Set-Content -LiteralPath $funcTxt -Encoding utf8

# ------------------------------------------------------------------ summary
$data = (Get-Content -LiteralPath $exportJson -Raw | ConvertFrom-Json).data[0]
$rows = foreach ($file in $data.files) {
    $name = $file.filename
    $short = if ($name.StartsWith($CrateDir, [StringComparison]::OrdinalIgnoreCase)) { $name.Substring($CrateDir.Length + 1) } else { $name }
    $s = $file.summary
    [pscustomobject]@{
        File      = $short
        Core      = ($CoreFiles -contains $short)
        Lines     = Format-Pct $s.lines
        Functions = Format-Pct $s.functions
        LinePct   = [double]$s.lines.percent
    }
}
$total = $data.totals
$tests = @(Select-String -LiteralPath $testLog -Pattern '^test result: \w+\. (\d+) passed; (\d+) failed' | ForEach-Object {
        [pscustomobject]@{ Passed = [int]$_.Matches[0].Groups[1].Value; Failed = [int]$_.Matches[0].Groups[2].Value }
    })
$passed = ($tests | Measure-Object Passed -Sum).Sum
$failed = ($tests | Measure-Object Failed -Sum).Sum
$sum = [System.Collections.Generic.List[string]]::new()
$sum.Add("WinUnionFs unit test coverage, $(Get-Date -Format 'yyyy-MM-dd HH:mm')")
$sum.Add("Compiler: $((& rustc --version).Trim()); LLVM tools: $((& $llvmCov --version | Select-String 'LLVM version').ToString().Trim())")
$sum.Add("Unit tests: $passed passed, $failed failed (cargo test exit code $testRc)")
$sum.Add('')
$sum.Add('Core module (line and function coverage):')
foreach ($r in ($rows | Where-Object Core)) { $sum.Add(('  {0,-26} lines {1}  functions {2}' -f $r.File, $r.Lines, $r.Functions)) }
$sum.Add('')
$sum.Add('Other files of the crate:')
foreach ($r in ($rows | Where-Object { -not $_.Core } | Sort-Object File)) { $sum.Add(('  {0,-26} lines {1}  functions {2}' -f $r.File, $r.Lines, $r.Functions)) }
$sum.Add('')
$sum.Add("Total (all counted files):  lines $(Format-Pct $total.lines)  functions $(Format-Pct $total.functions)")
$sum.Add('fs.rs (the WinFsp callbacks), app.rs (the mount) and memo.rs (the per-request memo of fs.rs) run only in a mount; the system tests cover them.')
$sum.Add("Details: report.txt, functions.txt$(if ($Html) { ', html\index.html' })")
$summaryTxt = Join-Path $OutDir 'summary.txt'
$sum | Set-Content -LiteralPath $summaryTxt -Encoding utf8
if (-not $Keep) { Remove-Item -LiteralPath $ProfDir -Recurse -Force }

$sum | Out-Host
Write-Host "coverage report: $OutDir"
exit $(if ($testRc -ne 0) { 1 } else { 0 })

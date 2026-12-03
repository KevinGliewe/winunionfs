# test.ps1 - runs the tests and writes one result file per suite.
#
# Usage:
#   pwsh -NoProfile -File tools\test.ps1                        all suites, union on drive T:
#   pwsh -NoProfile -File tools\test.ps1 -Suite unit            only 'cargo test'
#   pwsh -NoProfile -File tools\test.ps1 -Suite battery -FolderMount -Drive R
#
#   -Suite        unit, battery, extra, rust, crash or all (default all); several with commas
#   -Drive        drive letter for the mounted union (default T); it must be free
#   -FolderMount  run the battery against a folder mount (.work\runs\battery-folder\mnt) instead
#                 of the drive. The other suites always use the drive (extra adds a folder
#                 mount for X8).
#   -NoBuild      do not build, even when a source file is newer than the exe
#
# Suites:
#   unit     cargo test (no mount)
#   battery  the shared 48-check battery (IDs I0, M1-M10, W1-W10, D1-D5, L1-L6, C1-C11, P1-P4, I1)
#   extra    extra checks X1-X9
#   rust     Rust port checks R1-R6
#   crash    crash in the middle of a delete (CD1)
#
# For each mount suite the script builds if needed, makes a fresh fixture in .work\runs\<suite>,
# mounts, runs the checks, and unmounts (also after an error). Results go to .work\results:
# <suite>.json (id, title, status, detail per check) and <suite>.junit.xml. The expected
# failures are listed in tests\system\expected-failures.txt. The exit code is 1 when a check
# fails that is not on that list, or when a suite could not run.
param(
    [string[]]$Suite = @('all'),
    [string]$Drive = 'T',
    [switch]$FolderMount,
    [switch]$NoBuild
)

. (Join-Path $PSScriptRoot 'common.ps1')

# With 'pwsh -File', "-Suite battery,extra" arrives as one string: split it at the commas.
$Suite = @($Suite | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
foreach ($s in $Suite) {
    if ($s -notin 'unit', 'battery', 'extra', 'rust', 'crash', 'all') { throw "unknown suite '$s' (use unit, battery, extra, rust, crash or all)" }
}
if ($Suite -contains 'all') { $Suite = @('unit', 'battery', 'extra', 'rust', 'crash') }
$Drive = $Drive.TrimEnd(':', '\').ToUpperInvariant() + ':'
if ($Drive -notmatch '^[A-Z]:$') { throw "not a drive letter: $Drive" }

$env:PYTHONUTF8 = '1'
$Python = if ($env:WINUNIONFS_PYTHON) { $env:WINUNIONFS_PYTHON } else { 'python' }
if (-not (Get-Command $Python -ErrorAction SilentlyContinue)) { throw "Python was not found ('$Python'). Install Python 3.10 or newer, or set WINUNIONFS_PYTHON in tools\local-env.ps1." }
$pyOk = & $Python -c 'import sys; print(int(sys.version_info >= (3, 10)))'
if ($pyOk -ne '1') { throw "Python 3.10 or newer is needed ('$Python')." }

$Work = Join-Path $RepoRoot '.work'
$Runs = Join-Path $Work 'runs'
$Results = Join-Path $Work 'results'
$SysTests = Join-Path $RepoRoot 'tests\system'
New-Item -ItemType Directory -Force $Runs, $Results | Out-Null

# Runs a native command, sends its output to the console and to $Log, returns the exit code.
function Invoke-Logged([string]$Log, [scriptblock]$Block) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $Block 2>&1 | ForEach-Object { "$_" } | Tee-Object -FilePath $Log -Append | Write-Host
        return $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }
}

# python -I (isolated: no user site, no script folder on sys.path) -X utf8 (UTF-8 even with -I)
function Invoke-Python([string]$Log, [string[]]$PyArgs) {
    return Invoke-Logged $Log { & $Python -I -X utf8 @PyArgs }
}

function Test-BuildNeeded {
    if (-not (Test-Path -LiteralPath $ExePath)) { return $true }
    $exeTime = (Get-Item -LiteralPath $ExePath).LastWriteTimeUtc
    $inputs = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'crates') -Recurse -File -Include *.rs, Cargo.toml) +
        @('Cargo.toml', 'Cargo.lock', 'rust-toolchain.toml', '.cargo\config.toml' | ForEach-Object { Get-Item -LiteralPath (Join-Path $RepoRoot $_) -ErrorAction SilentlyContinue })
    return [bool]($inputs | Where-Object { $_ -and $_.LastWriteTimeUtc -gt $exeTime } | Select-Object -First 1)
}

# A fresh run folder with a fresh fixture: .work\runs\<name>\branches\{upper,lowerA,lowerB}
function New-Run([string]$Name) {
    $dir = Join-Path $Runs $Name
    if (Test-Path -LiteralPath $dir) {
        $state = Join-Path $dir 'state'
        if (Test-Path -LiteralPath $state) { & (Join-Path $PSScriptRoot 'unmount.ps1') -StateDir $state | Out-Host }
        Remove-Item -LiteralPath $dir -Recurse -Force
    }
    New-Item -ItemType Directory -Force $dir | Out-Null
    $rc = Invoke-Python (Join-Path $dir 'fixture.log') @((Join-Path $SysTests 'make_fixture.py'), $dir, '--force')
    if ($rc -ne 0) { throw "make_fixture.py failed (exit code $rc)" }
    return $dir
}

function Mount-Run([string]$Dir, [hashtable]$Where, [string[]]$Extra = @()) {
    $br = Join-Path $Dir 'branches'
    $p = @{
        StateDir = (Join-Path $Dir 'state'); Exe = $ExePath; Extra = $Extra
        Upper = (Join-Path $br 'upper'); Lower = @((Join-Path $br 'lowerA'), (Join-Path $br 'lowerB'))
    }
    foreach ($k in $Where.Keys) { $p[$k] = $Where[$k] }
    & (Join-Path $PSScriptRoot 'mount.ps1') @p | Out-Host
}

function Dismount-Run([string]$Dir) {
    & (Join-Path $PSScriptRoot 'unmount.ps1') -StateDir (Join-Path $Dir 'state') | Out-Host
}

# Converts raw output into .work\results\<name>.json and .junit.xml; returns 0 or 1.
function Write-Result([string]$Kind, [string]$Source, [string]$Name, [int]$ExitCode = 0) {
    $a = @((Join-Path $SysTests 'results.py'), $Kind, $Source, '--suite', $Name, '--out', $Results)
    if ($Kind -eq 'unit') { $a += @('--exit-code', "$ExitCode") }
    $rc = Invoke-Python (Join-Path $Results "$Name.convert.log") $a
    return [int]($rc -ne 0)
}

# A suite that could not run gets a result file with one ERROR entry.
function Write-ErrorResult([string]$Name, [string]$Message) {
    $raw = Join-Path $Results "$Name.error-raw.json"
    @{ checks = @(@{ id = "$Name-run"; title = "suite $Name ran to the end"; status = 'ERROR'; detail = $Message }) } |
        ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $raw -Encoding utf8
    $null = Write-Result 'checks' $raw $Name
}

function Invoke-Unit {
    Initialize-BuildEnv
    $out = Join-Path $Results 'unit-output.txt'
    Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue
    Push-Location $RepoRoot
    try { $rc = Invoke-Logged $out { cargo test --workspace --locked } } finally { Pop-Location }
    return Write-Result 'unit' $out 'unit' $rc
}

function Invoke-Battery {
    $name = if ($FolderMount) { 'battery-folder' } else { 'battery' }
    $dir = New-Run $name
    $state = Join-Path $dir 'state'
    if ($FolderMount) {
        $union = Join-Path $dir 'mnt'; $where = @{ Folder = $union }; $label = 'winunionfs (folder mount)'
    } else {
        $union = "$Drive\"; $where = @{ Drive = $Drive }; $label = "winunionfs (drive $Drive)"
    }
    Mount-Run $dir $where
    try {
        $remount = "pwsh -NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $SysTests 'remount.ps1')`" -StateDir `"$state`""
        $out = Join-Path $dir 'battery.json'
        $rc = Invoke-Python (Join-Path $dir 'battery.log') @((Join-Path $SysTests 'union_battery.py'), '--union', $union, '--lab', $dir,
            '--label', $label, '--out', $out, '--upper', (Join-Path $dir 'branches\upper'), '--remount-cmd', $remount)
        if (-not (Test-Path -LiteralPath $out)) { throw "the battery wrote no result (exit code $rc)" }
    } finally { Dismount-Run $dir }
    return Write-Result 'battery' $out $name
}

function Invoke-Extra {
    $dir = New-Run 'extra'
    $mnt = Join-Path $dir 'mnt'
    Mount-Run $dir @{ Drive = $Drive; Folder = $mnt }
    try {
        $raw = Join-Path $dir 'extra-raw.json'
        $null = Invoke-Python (Join-Path $dir 'extra.log') @((Join-Path $SysTests 'extra_checks.py'), "$Drive\", $dir, '--mnt', $mnt, '--json', $raw)
        if (-not (Test-Path -LiteralPath $raw)) { throw 'extra_checks.py wrote no result' }
    } finally { Dismount-Run $dir }
    return Write-Result 'checks' $raw 'extra'
}

function Invoke-Rust {
    $dir = New-Run 'rust'
    Mount-Run $dir @{ Drive = $Drive }
    try {
        $raw = Join-Path $dir 'rust-raw.json'
        $null = Invoke-Python (Join-Path $dir 'rust.log') @((Join-Path $SysTests 'rust_checks.py'), "$Drive\", $dir, '--ntfs-dir', (Join-Path $dir 'ntfs-ref'), '--json', $raw)
        if (-not (Test-Path -LiteralPath $raw)) { throw 'rust_checks.py wrote no result' }
    } finally { Dismount-Run $dir }
    return Write-Result 'checks' $raw 'rust'
}

function Invoke-Crash {
    $dir = New-Run 'crash'
    $log = Join-Path $dir 'crash.log'
    $script = Join-Path $SysTests 'crash_delete.py'
    $raw = Join-Path $dir 'crash-raw.json'
    # phase 1: the hooked process exits inside the delete
    Mount-Run $dir @{ Drive = $Drive } @('--test-crash-in-delete')
    try {
        $pidFile = Get-ChildItem -LiteralPath (Join-Path $dir 'state') -Filter 'pid-*.json' | Select-Object -First 1
        $fsPid = [int](Get-Content -LiteralPath $pidFile.FullName -Raw | ConvertFrom-Json).Pid
        Add-Content -LiteralPath $log 'phase 1 (hooked process):'
        $null = Invoke-Python $log @($script, "$Drive\", $dir, '1')
        $proc = Get-Process -Id $fsPid -ErrorAction SilentlyContinue
        if ($proc) { $null = $proc.WaitForExit(10000); $proc.Refresh() }
        $ended = -not $proc -or $proc.HasExited
        Add-Content -LiteralPath $log "file system process ended inside the delete: $ended"
    } finally { Dismount-Run $dir }
    for ($i = 0; $i -lt 100 -and (Test-Path -LiteralPath "$Drive\"); $i++) { Start-Sleep -Milliseconds 100 }
    # phase 2: a normal mount of the same branches
    Mount-Run $dir @{ Drive = $Drive }
    try {
        Add-Content -LiteralPath $log 'phase 2 (after remount):'
        $null = Invoke-Python $log @($script, "$Drive\", $dir, '2', '--json', $raw)
    } finally { Dismount-Run $dir }
    if (-not (Test-Path -LiteralPath $raw)) { throw 'crash_delete.py wrote no result' }
    if (-not $ended) {
        # without the crash the check proves nothing
        $doc = Get-Content -LiteralPath $raw -Raw | ConvertFrom-Json
        $doc.checks[0].status = 'ERROR'
        $doc.checks[0].detail = 'the test hook did not end the file system process; ' + $doc.checks[0].detail
        $doc | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $raw -Encoding utf8
    }
    return Write-Result 'checks' $raw 'crash'
}

# ------------------------------------------------------------------------------- main
$needsMount = @($Suite | Where-Object { $_ -ne 'unit' }).Count -gt 0
if ($needsMount) {
    if (-not $NoBuild -and (Test-BuildNeeded)) {
        & (Join-Path $PSScriptRoot 'build.ps1')
        if ($LASTEXITCODE -ne 0) { throw 'the build failed' }
    }
    if (-not (Test-Path -LiteralPath $ExePath)) { throw "$ExePath is missing; run tools\build.ps1" }
    $null = Find-WinFsp
}

$bad = 0
$names = @()
foreach ($s in $Suite) {
    $name = if ($s -eq 'battery' -and $FolderMount) { 'battery-folder' } else { $s }
    $names += $name
    Write-Host "`n=== suite $name ==="
    try {
        $rc = switch ($s) {
            'unit' { Invoke-Unit }
            'battery' { Invoke-Battery }
            'extra' { Invoke-Extra }
            'rust' { Invoke-Rust }
            'crash' { Invoke-Crash }
        }
        $bad += [int](@($rc)[-1])
    } catch {
        Write-Host "suite $name could not run: $_"
        Write-ErrorResult $name "$_"
        $bad++
    }
}

Write-Host "`n=== summary (files in $Results) ==="
$summary = [ordered]@{ created = (Get-Date).ToString('s'); suites = [ordered]@{} }
foreach ($n in $names) {
    $f = Join-Path $Results "$n.json"
    if (-not (Test-Path -LiteralPath $f)) { Write-Host ("{0,-15} no result file" -f $n); continue }
    $j = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
    $s = $j.summary
    $summary.suites[$n] = $s
    $line = '{0,-15} {1,3} pass {2,3} fail ({3} expected) {4,3} skip {5,4} total' -f $n, $s.PASS, ($s.FAIL + $s.ERROR + $s.TIMEOUT), $s.expected_failures, $s.SKIP, $s.total
    if ($j.unexpected_failures.Count) { $line += '   UNEXPECTED: ' + ($j.unexpected_failures -join ', ') }
    Write-Host $line
}
$summary | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Results 'summary.json') -Encoding utf8
if ($bad) { Write-Host "RESULT: FAILED ($bad suite(s) with unexpected failures or errors)"; exit 1 }
Write-Host 'RESULT: OK (no unexpected failures)'
exit 0

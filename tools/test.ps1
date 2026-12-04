# test.ps1 - runs the tests and writes one result file per suite.
#
# Usage:
#   pwsh -NoProfile -File tools\test.ps1                        all suites, union on drive T:, with the reader
#   pwsh -NoProfile -File tools\test.ps1 -NoReader              all suites without the reader (DS2, DS3 skipped)
#   pwsh -NoProfile -File tools\test.ps1 -Suite unit            only 'cargo test'
#   pwsh -NoProfile -File tools\test.ps1 -Suite battery -FolderMount -Drive R
#
#   -Suite        unit, battery, battery-folder, extra, rust, crash, crashwin, kill, watchfault, disturb,
#                 crosscheck or all
#                 (default all); several with commas
#   -Drive        drive letter for the mounted union (default T); it must be free
#   -FolderMount  "battery" means "battery-folder" (kept for older command lines)
#   -NoBuild      do not build, even when a source file is newer than the exe
#   -TimeoutMinutes  time limit for one check script (default 30). A script that runs longer is
#                 ended, the suite gets an ERROR result, and the union is unmounted.
#   -Kills        number of random kills of the suite "kill" (RK1, default 20). The M1 acceptance
#                 run uses 200 or more: tools\test.ps1 -Suite kill -Kills 250
#   -KillPoints   number of rounds of the suite "kill" that end at a named crash point (RK2,
#                 default 37, point seed 1: 16 crash points twice each with random changes,
#                 then 5 directed rounds with fixed changes, each on fresh branches; 0 = no RK2).
#                 RK2 fails when a round does not end at its crash point. With the 20 kills
#                 about 35 s in all.
#   -Seed         random seed of the suite "kill" (default: a new one each run; it is in the result)
#   -Issue23       violation (default) or expected: whether a pending delete that a copy-up or a
#                 rename lost at the kill (ISSUE-23) fails RK1 and RK2, or is only reported (not
#                 in a directed round of RK2: there every violation fails)
#   -CppExe       the exe of the earlier C++ program (WinUnionFsNative), for the suite "crosscheck";
#                 default: the environment variable WINUNIONFS_CPP_EXE (set it in tools\local-env.ps1)
#   -TestRoot     the test place: the folder for the run folders of the mount suites (branches,
#                 folder mount points, mount logs). Default: the environment variable
#                 WINUNIONFS_TEST_ROOT (set it in tools\local-env.ps1), else
#                 <temp folder>\winunionfs-tests. It may contain spaces. It must be outside the
#                 repository: the script refuses a place inside it, because programs that read the
#                 repository tree (an editor, an indexer, the docs server) open the new files there
#                 and make folder renames fail (ISSUE-29). The script removes and makes again the
#                 run folder of each suite there (<place>\battery, <place>\rust, ...), so it also
#                 refuses a drive or share root, a folder of the system or of the user (temp,
#                 profile, documents, ...), a folder above the repository, a path longer than 160
#                 characters, and a folder that is not empty and was not made by this script
#                 (marker file .winunionfs-test-place). It removes only run folders with the marker
#                 file .winunionfs-test-run. One test run at a time per place: a second run on the
#                 same place stops at once (lock file); give it its own place with -TestRoot. The
#                 results in .work\results are shared by all runs of the checkout.
#   -AllowTestRootInRepo
#                 test only: accept a test place inside the repository. Used to show that the
#                 suite "disturb" fails there (DS1 and DS3 have teeth); never for a normal run.
#   -NoReader     a run of all suites without the reader on the repository tree (see "all"
#                 below). DS2 and DS3 are then reported as skipped: such a run does not prove
#                 ISSUE-29. tools\check.ps1 never uses it.
#
# Suites:
#   unit            cargo test (no mount)
#   battery         the shared 48-check battery (IDs I0, M1-M10, W1-W10, D1-D5, L1-L6, C1-C11,
#                   P1-P4, I1) on the drive
#   battery-folder  the same battery on a folder mount (<test place>\battery-folder\mnt)
#   extra           extra checks X1-X10 (drive, plus a folder mount for X8)
#   rust            Rust port checks R1-R6
#   crash           crash in the middle of a delete (CD1)
#   crashwin        crash windows CW1-CW18: the process ends at a named crash point or is killed,
#                   then a new mount must show the old or the new view (crash_windows.py, own branches)
#   kill            random kills RK1 and crash-point rounds RK2: 4 threads make random changes, the
#                   process is killed at random moments (RK1) or ends at named crash points (RK2),
#                   each new mount is compared with a model (random_kill.py, own branches)
#   watchfault      watcher faults WF1-WF6: a watch request fails, a watch cannot start, a watcher
#                   thread panics, a branch folder is deleted and created again; the watcher must
#                   start again and direct branch changes must show (watch_faults.py, own branches)
#   disturb         DS1: a helper (disturb.py) reads the repository tree like an editor's file
#                   watcher, while 40 merged folders are renamed through a union whose branches are
#                   in the test place; no rename may be refused (disturb_checks.py, own branches;
#                   ISSUE-29). DS2 and DS3 need the reader of "all"; in any other run they are
#                   reported as skipped.
#   all             all of the above. Before the first suite the script starts a reader:
#                   disturb.py on the repository tree with the settings of DS1 (--mode both
#                   --hold-ms 20 --threads 4 --skip .git,.venv,target; it only reads). It runs in
#                   the kill-on-close job of this script and writes its statistics (walks, opens,
#                   change events, failed opens) and the new names it saw to <test place>\reader.
#                   After the last suite the script ends it by its PID, and disturb_checks.py
#                   "verdict" adds two checks to the suite disturb: DS2 (the reader started before
#                   the first mount suite, still ran after the last one, made at least one full
#                   walk, and every other check of the run passed; a reader that died or never
#                   started is a FAIL) and DS3 (nothing of a test union below the repository:
#                   checked on the reader's new names and on a walk of the tree after the run).
#                   Not with -NoReader.
#   crosscheck      format cross-check FX1-FX3 with the C++ program (format_crosscheck.py). Not in
#                   "all": the C++ program is not part of this repository (see -CppExe).
#
# For each mount suite the script builds if needed, makes a fresh fixture in <test place>\<suite>
# (the old run folder of that suite is removed first), mounts, runs the checks, and unmounts (also
# after an error). The test place is printed once. Results go to .work\results:
# <suite>.json (id, title, status, detail per check) and <suite>.junit.xml. The expected
# failures are listed in tests\system\expected-failures.txt. The exit code is 1 when a check
# fails that is not on that list, or when a suite could not run.
#
# The unit suite writes docs\test-reports\unit.nextest.junit.xml (see results.py nextest).
# After the mount suites, the script also writes StrictDoc test reports into docs\test-reports:
# battery, extra, rust, crash, crashwin, kill, watchfault and disturb .pytest.junit.xml (one per test module; the battery report
# joins the drive and the folder run of this call). StrictDoc links each result to the
# requirements through the @relation markers of the test functions. A report of a module that
# did not run in this call is left as it is.
#
# @relation(REQ-PRJ-02, ISSUE-24, ISSUE-29, scope=file)
param(
    [string[]]$Suite = @('all'),
    [string]$Drive = 'T',
    [switch]$FolderMount,
    [switch]$NoBuild,
    [ValidateRange(1, 1440)][int]$TimeoutMinutes = 30,
    [ValidateRange(1, 100000)][int]$Kills = 20,
    [ValidateRange(0, 100000)][int]$KillPoints = 37,
    [int]$Seed = -1,
    [ValidateSet('violation', 'expected')][string]$Issue23 = 'violation',
    [string]$CppExe = $env:WINUNIONFS_CPP_EXE,
    [string]$TestRoot = '',
    [switch]$AllowTestRootInRepo,
    [switch]$NoReader
)

. (Join-Path $PSScriptRoot 'common.ps1')

# With 'pwsh -File', "-Suite battery,extra" arrives as one string: split it at the commas.
$Suite = @($Suite | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
foreach ($s in $Suite) {
    if ($s -notin 'unit', 'battery', 'battery-folder', 'extra', 'rust', 'crash', 'crashwin', 'kill', 'watchfault', 'disturb', 'crosscheck', 'all') {
        throw "unknown suite '$s' (use unit, battery, battery-folder, extra, rust, crash, crashwin, kill, watchfault, disturb, crosscheck or all)"
    }
}
# The reader (checks DS2 and DS3, ISSUE-29) runs only in a run of all suites, and not with -NoReader.
$WithReader = ($Suite -contains 'all') -and -not $NoReader
$WhyNoReader = 'only a run of all suites (-Suite all) has the reader: this run does not prove ISSUE-29'
if ($NoReader) { $WhyNoReader = 'this run used -NoReader: without the reader it does not prove ISSUE-29' }
if ($Suite -contains 'all') { $Suite = @('unit', 'battery', 'battery-folder', 'extra', 'rust', 'crash', 'crashwin', 'kill', 'watchfault', 'disturb') }
if ($FolderMount) { $Suite = @($Suite | ForEach-Object { if ($_ -eq 'battery') { 'battery-folder' } else { $_ } } | Select-Object -Unique) }
$Drive = $Drive.TrimEnd(':', '\').ToUpperInvariant() + ':'
if ($Drive -notmatch '^[A-Z]:$') { throw "not a drive letter: $Drive" }

$env:PYTHONUTF8 = '1'
$Python = if ($env:WINUNIONFS_PYTHON) { $env:WINUNIONFS_PYTHON } else { 'python' }
if (-not (Get-Command $Python -ErrorAction SilentlyContinue)) { throw "Python was not found ('$Python'). Install Python 3.10 or newer, or set WINUNIONFS_PYTHON in tools\local-env.ps1." }
$pyOk = & $Python -c 'import sys; print(int(sys.version_info >= (3, 10)))'
if ($pyOk -ne '1') { throw "Python 3.10 or newer is needed ('$Python')." }

$Work = Join-Path $RepoRoot '.work'
$Results = Join-Path $Work 'results'
$SysTests = Join-Path $RepoRoot 'tests\system'
$CheckTimeout = $TimeoutMinutes * 60
New-Item -ItemType Directory -Force $Results | Out-Null

# The test place (see -TestRoot): outside the repository, so that programs that read the
# repository tree do not open the files of the test unions (ISSUE-29).
# The checks of the place (tools\common.ps1, Assert-TestPlace) run before anything else, also
# for the suite "unit": a wrong -TestRoot or WINUNIONFS_TEST_ROOT stops the run at once.
$Runs = Get-TestRoot $TestRoot
Assert-TestPlace $Runs -AllowInRepo:$AllowTestRootInRepo
if ($AllowTestRootInRepo -and (Test-InRepo $Runs)) {
    Write-Host "WARNING: the test place $Runs is inside the repository (-AllowTestRootInRepo, for a test of the tests only)." -ForegroundColor Yellow
}
$PlaceLock = $null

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
# With -TimeoutSeconds, a watchdog (a thread job) ends the process tree of the python run when it
# takes longer. It ends only child processes of this script that were not there before the run.
# Then the function throws, so that the suite gets an ERROR result and the caller unmounts.
function Invoke-Python([string]$Log, [string[]]$PyArgs, [int]$TimeoutSeconds = 0) {
    if ($TimeoutSeconds -le 0) { return Invoke-Logged $Log { & $Python -I -X utf8 @PyArgs } }
    $before = @(Get-Process | Where-Object { try { $_.Parent.Id -eq $PID } catch { $false } } | ForEach-Object Id)
    $watchdog = Start-ThreadJob -ArgumentList $PID, $TimeoutSeconds, $before -ScriptBlock {
        param($ParentId, $Seconds, $Before)
        Start-Sleep -Seconds $Seconds
        foreach ($c in Get-Process) {
            $isNewChild = try { $c.Parent.Id -eq $ParentId -and $c.Id -notin $Before } catch { $false }
            if ($isNewChild) {
                & taskkill.exe /T /F /PID $c.Id 2>&1 | Out-Null
                "ended pid $($c.Id) ($($c.ProcessName)) and its child processes"
            }
        }
    }
    try {
        $rc = Invoke-Logged $Log { & $Python -I -X utf8 @PyArgs }
    } finally {
        Stop-Job -Job $watchdog
        $ended = @(Receive-Job -Job $watchdog)
        Remove-Job -Job $watchdog -Force
    }
    if ($ended.Count -gt 0) {
        $msg = "timeout: '$(Split-Path -Leaf $PyArgs[0])' ran longer than $TimeoutSeconds s; " + ($ended -join '; ')
        Add-Content -LiteralPath $Log $msg
        throw $msg
    }
    return $rc
}

function Test-BuildNeeded {
    if (-not (Test-Path -LiteralPath $ExePath)) { return $true }
    $exeTime = (Get-Item -LiteralPath $ExePath).LastWriteTimeUtc
    $inputs = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'crates') -Recurse -File -Include *.rs, Cargo.toml) +
        @('Cargo.toml', 'Cargo.lock', 'rust-toolchain.toml', '.cargo\config.toml' | ForEach-Object { Get-Item -LiteralPath (Join-Path $RepoRoot $_) -ErrorAction SilentlyContinue })
    return [bool]($inputs | Where-Object { $_ -and $_.LastWriteTimeUtc -gt $exeTime } | Select-Object -First 1)
}

# A fresh run folder with a fresh fixture: <test place>\<name>\branches\{upper,lowerA,lowerB}
function New-Run([string]$Name) {
    # Test-RunDir stops when the folder exists without its marker (not ours: nothing is unmounted
    # or removed there).
    if (Test-RunDir $Runs $Name) {
        $state = Join-Path (Get-RunDir $Runs $Name) 'state'
        if (Test-Path -LiteralPath $state) {
            & (Join-Path $PSScriptRoot 'unmount.ps1') -StateDir $state | Out-Host
            # a union of the old run that is still running (or may be) keeps its record: the run
            # folder is not removed under it
            if ($LASTEXITCODE -ne 0) { throw "a union of the old run folder $Name is still running or cannot be told apart from another process (see above); the run folder is kept" }
        }
    }
    $dir = New-RunDir $Runs $Name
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
    # The StrictDoc report of the unit tests (cargo-nextest layout, written from libtest's lines).
    $reports = Join-Path $RepoRoot 'docs\test-reports'
    $nrc = Invoke-Python (Join-Path $Results 'unit-nextest.log') @((Join-Path $SysTests 'results.py'), 'nextest', $out, '--out', $reports, '--exit-code', "$rc")
    $bad = Write-Result 'unit' $out 'unit' $rc
    return [int]($bad -or $nrc -ne 0)
}

function Invoke-Battery([bool]$Folder) {
    $name = if ($Folder) { 'battery-folder' } else { 'battery' }
    $dir = New-Run $name
    $state = Join-Path $dir 'state'
    if ($Folder) {
        $union = Join-Path $dir 'mnt'; $where = @{ Folder = $union }; $label = 'winunionfs (folder mount)'
    } else {
        $union = "$Drive\"; $where = @{ Drive = $Drive }; $label = "winunionfs (drive $Drive)"
    }
    Mount-Run $dir $where
    try {
        $remount = "pwsh -NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $SysTests 'remount.ps1')`" -StateDir `"$state`""
        $out = Join-Path $dir 'battery.json'
        $rc = Invoke-Python (Join-Path $dir 'battery.log') @((Join-Path $SysTests 'union_battery.py'), '--union', $union, '--lab', $dir,
            '--label', $label, '--out', $out, '--upper', (Join-Path $dir 'branches\upper'), '--remount-cmd', $remount) $CheckTimeout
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
        $null = Invoke-Python (Join-Path $dir 'extra.log') @((Join-Path $SysTests 'extra_checks.py'), "$Drive\", $dir, '--mnt', $mnt, '--json', $raw) $CheckTimeout
        if (-not (Test-Path -LiteralPath $raw)) { throw 'extra_checks.py wrote no result' }
    } finally { Dismount-Run $dir }
    return Write-Result 'checks' $raw 'extra'
}

function Invoke-Rust {
    $dir = New-Run 'rust'
    Mount-Run $dir @{ Drive = $Drive }
    try {
        $raw = Join-Path $dir 'rust-raw.json'
        $null = Invoke-Python (Join-Path $dir 'rust.log') @((Join-Path $SysTests 'rust_checks.py'), "$Drive\", $dir, '--ntfs-dir', (Join-Path $dir 'ntfs-ref'), '--json', $raw) $CheckTimeout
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
    Mount-Run $dir @{ Drive = $Drive } @('--test-crash-at', 'delete.after-whiteout')
    try {
        $pidFile = Get-ChildItem -LiteralPath (Join-Path $dir 'state') -Filter 'pid-*.json' | Select-Object -First 1
        $fsPid = [int](Get-Content -LiteralPath $pidFile.FullName -Raw | ConvertFrom-Json).Pid
        Add-Content -LiteralPath $log 'phase 1 (hooked process):'
        $null = Invoke-Python $log @($script, "$Drive\", $dir, '1') $CheckTimeout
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
        $null = Invoke-Python $log @($script, "$Drive\", $dir, '2', '--json', $raw) $CheckTimeout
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

# A run folder without the shared fixture: the script makes its own branches there.
function New-EmptyRun([string]$Name) {
    return (New-RunDir $Runs $Name)
}

function Invoke-CrashWindows {
    $dir = New-EmptyRun 'crashwin'
    $raw = Join-Path $dir 'crashwin-raw.json'
    $null = Invoke-Python (Join-Path $dir 'crashwin.log') @((Join-Path $SysTests 'crash_windows.py'), '--exe', $ExePath, '--drive', $Drive,
        '--work', (Join-Path $dir 'w'), '--json', $raw) $CheckTimeout
    if (-not (Test-Path -LiteralPath $raw)) { throw 'crash_windows.py wrote no result' }
    return Write-Result 'checks' $raw 'crashwin'
}

function Invoke-Kill {
    $dir = New-EmptyRun 'kill'
    $raw = Join-Path $dir 'kill-raw.json'
    $a = @((Join-Path $SysTests 'random_kill.py'), '--exe', $ExePath, '--drive', $Drive, '--work', (Join-Path $dir 'w'),
        '--kills', "$Kills", '--point-rounds', "$KillPoints", '--point-seed', '1', '--issue23', $Issue23, '--json', $raw)
    if ($Seed -ge 0) { $a += @('--seed', "$Seed") }
    $null = Invoke-Python (Join-Path $dir 'kill.log') $a $CheckTimeout
    if (-not (Test-Path -LiteralPath $raw)) { throw 'random_kill.py wrote no result' }
    return Write-Result 'checks' $raw 'kill'
}

function Invoke-WatchFault {
    $dir = New-EmptyRun 'watchfault'
    $raw = Join-Path $dir 'watchfault-raw.json'
    $null = Invoke-Python (Join-Path $dir 'watchfault.log') @((Join-Path $SysTests 'watch_faults.py'), '--exe', $ExePath, '--drive', $Drive,
        '--work', (Join-Path $dir 'w'), '--json', $raw) $CheckTimeout
    if (-not (Test-Path -LiteralPath $raw)) { throw 'watch_faults.py wrote no result' }
    return Write-Result 'checks' $raw 'watchfault'
}

# DS1. Its result file is written later, together with DS2 and DS3 (Complete-Disturb).
function Invoke-Disturb {
    $dir = New-EmptyRun 'disturb'
    $raw = Join-Path $dir 'disturb-raw.json'
    $script:DisturbRaw = $raw
    $null = Invoke-Python (Join-Path $dir 'disturb.log') @((Join-Path $SysTests 'disturb_checks.py'), '--exe', $ExePath, '--drive', $Drive,
        '--work', (Join-Path $dir 'w'), '--repo', $RepoRoot, '--json', $raw) $CheckTimeout
    if (-not (Test-Path -LiteralPath $raw)) { throw 'disturb_checks.py wrote no result' }
    return 0
}

# ------------------------------------------------------------------------------- the reader
# In a run of all suites (not with -NoReader) a reader reads the repository tree from before the
# first suite to after the last one: disturb.py with the settings of DS1 (a stand-in for an
# editor's file watcher, an indexer, the docs server; ISSUE-29). It only opens, reads and closes.
# It is a child of this script, so it is in the kill-on-close job; with --parent-pid it also
# ends when this script ends without the job. Its statistics and the list of new names it saw
# go to the run folder "reader" of the test place. It is ended by its PID after the last suite.
# Then disturb_checks.py "verdict" writes DS1, DS2 and DS3 into the result of the suite disturb.
$DisturbRaw = ''
$Reader = [ordered]@{ reader = $false; why_off = $WhyNoReader; started = $false; start_error = ''; pid = 0; start_ticks = 0
    launcher_pid = 0; launcher_ticks = 0; seen_before_first_mount_suite = $false; first_mount_suite = ''
    alive_after_last_suite = $false; last_suite = ''; ended = ''; run_started = ''; suites = @(); stats = ''; events = ''
    started_at = 0.0; stopped_at = 0.0 }

# Seconds since 1970 (UTC), as Python's time.time() gives them.
function Get-EpochSeconds { return [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0 }

function Start-Reader([string]$Dir, [string]$FirstMountSuite) {
    $Reader.reader = $true
    $Reader.why_off = ''
    $Reader.first_mount_suite = $FirstMountSuite
    $Reader.stats = Join-Path $Dir 'stats.json'
    $Reader.events = Join-Path $Dir 'new-names.txt'
    $py = (Get-Command $Python).Source
    $readerArgs = @('-I', '-X', 'utf8', "`"$(Join-Path $SysTests 'disturb.py')`"", "`"$RepoRoot`"", '--mode', 'both', '--hold-ms', '20',
        '--threads', '4', '--skip', '.git,.venv,target', '--stats', "`"$($Reader.stats)`"", '--events', "`"$($Reader.events)`"",
        '--parent-pid', "$PID", '--watch-new-only')
    $Reader.started_at = Get-EpochSeconds
    try {
        # its output (the last statistics, or the error that ended it) goes to files in $Dir
        $p = Start-Process -FilePath $py -ArgumentList $readerArgs -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput (Join-Path $Dir 'reader.out') -RedirectStandardError (Join-Path $Dir 'reader.err')
    } catch {
        $Reader.start_error = "$($_.Exception.Message)"
        Write-Host "the reader could not start: $($Reader.start_error)"
        return
    }
    $Reader.launcher_pid = $p.Id
    try { $Reader.launcher_ticks = $p.StartTime.Ticks } catch { $Reader.launcher_ticks = 0 }
    # The reader rewrites its statistics every second; the first file names its PID.
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline -and -not $p.HasExited) {
        try {
            $doc = Get-Content -LiteralPath $Reader.stats -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($doc.pid) { $Reader.pid = [int]$doc.pid; break }
        } catch { }
        Start-Sleep -Milliseconds 200
    }
    $proc = if ($Reader.pid) { Get-Process -Id $Reader.pid -ErrorAction SilentlyContinue }
    if (-not $proc) {
        $Reader.start_error = "no statistics with a PID within 20 s (launcher PID $($p.Id), exited: $($p.HasExited))"
        Write-Host "the reader did not start: $($Reader.start_error)"
        return
    }
    $Reader.started = $true
    $Reader.start_ticks = $proc.StartTime.Ticks
    $Reader.seen_before_first_mount_suite = $true   # the suites have not started yet
    Write-Host "reader on the repository tree: PID $($Reader.pid) (disturb.py --mode both --hold-ms 20 --watch-new-only), files in $Dir"
}

function Stop-Reader([string]$LastSuite) {
    $Reader.last_suite = $LastSuite
    if (-not $Reader.started -or $Reader.stopped_at) { return }
    # DS2 compares this time with the reader's own statistics (written every second), so a
    # reader that stopped reading during the run fails DS2 also without the check below.
    $Reader.stopped_at = Get-EpochSeconds
    $proc = Get-Process -Id $Reader.pid -ErrorAction SilentlyContinue
    $ours = $proc -and $proc.StartTime.Ticks -eq $Reader.start_ticks
    $Reader.alive_after_last_suite = [bool]($ours -and -not $proc.HasExited)
    if ($Reader.alive_after_last_suite) {
        Stop-Process -Id $Reader.pid -Force -ErrorAction SilentlyContinue
        $null = $proc.WaitForExit(10000)
        $Reader.ended = "ended by its PID $($Reader.pid) after the last suite"
    } else {
        $Reader.ended = 'it did not run any more after the last suite'
        $err = Join-Path (Split-Path -Parent $Reader.stats) 'reader.err'
        $tail = @(Get-Content -LiteralPath $err -Tail 3 -ErrorAction SilentlyContinue) -join ' | '
        if ($tail) { $Reader.ended += "; its last error output: $tail" }
    }
    # the launcher, when the python on PATH started another process; only the process that this
    # script started (same PID and start time), never a reused PID
    if ($Reader.launcher_pid -and $Reader.launcher_pid -ne $Reader.pid -and $Reader.launcher_ticks) {
        $l = Get-Process -Id $Reader.launcher_pid -ErrorAction SilentlyContinue
        $same = $false
        try { $same = $l -and $l.StartTime.Ticks -eq $Reader.launcher_ticks } catch { $same = $false }
        if ($same) { Stop-Process -Id $Reader.launcher_pid -Force -ErrorAction SilentlyContinue }
    }
    Write-Host "reader: $($Reader.ended)"
}

# Writes the result of the suite disturb: DS1 (from its own run), DS2 and DS3. Returns 0 or 1.
function Complete-Disturb([string]$Dir) {
    $record = Join-Path $Dir 'reader-run.json'
    $Reader | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $record -Encoding utf8
    $raw = Join-Path $Dir 'disturb-raw.json'
    Remove-Item -LiteralPath $raw -ErrorAction SilentlyContinue
    $ds1 = if ($DisturbRaw) { $DisturbRaw } else { Join-Path $Dir 'no-ds1-result.json' }
    $null = Invoke-Python (Join-Path $Dir 'verdict.log') @((Join-Path $SysTests 'disturb_checks.py'), 'verdict', '--record', $record,
        '--repo', $RepoRoot, '--results', $Results, '--ds1', $ds1, '--json', $raw) $CheckTimeout
    if (-not (Test-Path -LiteralPath $raw)) { throw 'disturb_checks.py verdict wrote no result' }
    return Write-Result 'checks' $raw 'disturb'
}

function Invoke-Crosscheck {
    if (-not $CppExe -or -not (Test-Path -LiteralPath $CppExe)) { throw 'the C++ program was not found: give -CppExe or set WINUNIONFS_CPP_EXE' }
    $dir = New-EmptyRun 'crosscheck'
    $raw = Join-Path $dir 'crosscheck-raw.json'
    $null = Invoke-Python (Join-Path $dir 'crosscheck.log') @((Join-Path $SysTests 'format_crosscheck.py'), '--rust-exe', $ExePath,
        '--cpp-exe', $CppExe, '--drive', $Drive, '--work', (Join-Path $dir 'w'), '--json', $raw) $CheckTimeout
    if (-not (Test-Path -LiteralPath $raw)) { throw 'format_crosscheck.py wrote no result' }
    return Write-Result 'checks' $raw 'crosscheck'
}

# ------------------------------------------------------------------------------- main
$needsMount = @($Suite | Where-Object { $_ -ne 'unit' }).Count -gt 0
if ($needsMount) {
    # The lock first: a second run on the same place stops here at once, before it builds.
    $Runs = Initialize-TestPlace $Runs -AllowInRepo:$AllowTestRootInRepo
    $PlaceLock = Lock-TestPlace $Runs
    Write-Host "test place (branches, folder mount points, mount logs): $Runs"
    # The lock lives as long as this process. So that the processes this run starts (python,
    # winunionfs.exe) cannot go on using the place after a kill of this script, this process goes
    # into a job object that ends them with it. Only when this process was started for this
    # script (pwsh -File tools\test.ps1, as check.ps1 does it): an interactive shell that runs
    # the script with & would otherwise tie everything it starts later to the job.
    $own = @([Environment]::GetCommandLineArgs() | Where-Object { $_ -like '*test.ps1' } | Where-Object {
            try { (Resolve-Path -LiteralPath $_ -ErrorAction Stop).Path -ieq $PSCommandPath } catch { $false } })
    if ($own.Count) {
        $jobErr = Join-KillOnCloseJob
        if ($jobErr) { Write-Host "note: $jobErr; a kill of this script may leave its child processes running" }
    } else {
        Write-Host 'note: not started with "pwsh -File tools\test.ps1": a kill of this run may leave its child processes running'
    }
    if (-not $NoBuild -and (Test-BuildNeeded)) {
        & (Join-Path $PSScriptRoot 'build.ps1')
        if ($LASTEXITCODE -ne 0) { throw 'the build failed' }
    }
    if (-not (Test-Path -LiteralPath $ExePath)) { throw "$ExePath is missing; run tools\build.ps1" }
    $null = Find-WinFsp
    # Earlier versions kept the run folders in .work\runs inside the repository; remove that tree
    # when it holds only the old run folders (Remove-OldRunsTree). The path is fixed (the
    # repository folder found by common.ps1 plus .work\runs), never an override.
    $oldRuns = Join-Path $Work 'runs'
    if ($RepoRoot -and (Test-Path -LiteralPath (Join-Path $RepoRoot 'Cargo.toml')) -and (Test-Path -LiteralPath $oldRuns) -and
        -not "$Runs\".StartsWith("$oldRuns\", [StringComparison]::OrdinalIgnoreCase)) {
        try { $msg = Remove-OldRunsTree $oldRuns; if ($msg) { Write-Host $msg } }
        catch { Write-Host "note: the old run folder $oldRuns could not be removed ($($_.Exception.Message))" }
    }
}

$bad = 0
$names = @()
$Reader.run_started = (Get-Date).ToString('s')
$Reader.suites = @($Suite)
$ReaderDir = ''
if ($Suite -contains 'disturb') {
    $ReaderDir = New-RunDir $Runs 'reader'
    if ($WithReader) {
        Write-Host "`n=== reader ==="
        Start-Reader $ReaderDir (@($Suite | Where-Object { $_ -ne 'unit' })[0])
    }
}
$loopDone = $false
try {
foreach ($s in $Suite) {
    $name = $s
    $names += $name
    Write-Host "`n=== suite $name ==="
    try {
        $rc = switch ($s) {
            'unit' { Invoke-Unit }
            'battery' { Invoke-Battery $false }
            'battery-folder' { Invoke-Battery $true }
            'extra' { Invoke-Extra }
            'rust' { Invoke-Rust }
            'crash' { Invoke-Crash }
            'crashwin' { Invoke-CrashWindows }
            'kill' { Invoke-Kill }
            'watchfault' { Invoke-WatchFault }
            'disturb' { Invoke-Disturb }
            'crosscheck' { Invoke-Crosscheck }
        }
        $bad += [int](@($rc)[-1])
    } catch {
        Write-Host "suite $name could not run: $_"
        Write-ErrorResult $name "$_"
        $bad++
    }
}
$loopDone = $true
} finally {
    # Also when the run is stopped (Ctrl+C, or a stop of the pipeline that runs this script in a
    # session that goes on): the reader must not outlive the run, and the place must not stay
    # locked. (A kill of this process ends the reader through the job object and --parent-pid.)
    if ($ReaderDir -and $WithReader) { Stop-Reader $Suite[-1] }
    if (-not $loopDone -and $PlaceLock) { $PlaceLock.Dispose(); $PlaceLock = $null }
}
if ($ReaderDir) {
    Write-Host "`n=== suite disturb: DS1, DS2 (the reader), DS3 (nothing of a test union in the repository) ==="
    try {
        $bad += [int](@(Complete-Disturb $ReaderDir)[-1])
    } catch {
        Write-Host "the checks DS2 and DS3 could not run: $_"
        Write-ErrorResult 'disturb' "$_"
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

# StrictDoc test reports (pytest dialect) of the mount suites that ran in this call.
$systemNames = @($names | Where-Object { $_ -ne 'unit' })
if ($systemNames.Count -gt 0) {
    Write-Host "`n=== StrictDoc test reports (docs\test-reports) ==="
    $reports = Join-Path $RepoRoot 'docs\test-reports'
    $rc = Invoke-Python (Join-Path $Results 'pytest-reports.log') @((Join-Path $SysTests 'results.py'), 'pytest',
        '--results', $Results, '--suites', ($systemNames -join ','), '--out', $reports)
    if ($rc -ne 0) { Write-Host 'some StrictDoc test reports could not be written (see above)'; $bad++ }
}
if ($PlaceLock) { $PlaceLock.Dispose() }
if ($bad) { Write-Host "RESULT: FAILED ($bad suite(s) with unexpected failures or errors)"; exit 1 }
Write-Host 'RESULT: OK (no unexpected failures)'
exit 0

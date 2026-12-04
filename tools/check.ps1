# check.ps1 - one command to run before a commit.
#
# Usage:
#   pwsh -NoProfile -File tools\check.ps1             format, lint, licences, selftest, unit tests, docs, progress
#   pwsh -NoProfile -File tools\check.ps1 -System     the same plus release build and all system tests
#   pwsh -NoProfile -File tools\check.ps1 -System -Drive R
#   pwsh -NoProfile -File tools\check.ps1 -System -Kills 250   (the random-kill suite with more kills)
#   pwsh -NoProfile -File tools\check.ps1 -System -Issue23 expected   (ISSUE-23 cases of RK1/RK2 reported, not failed)
#   pwsh -NoProfile -File tools\check.ps1 -System -TestRoot D:\tests   (another test place)
#
# Steps without -System:
#   lint      tools\build.ps1 -Check: cargo fmt --check, then clippy on all targets (warnings are errors)
#   licenses  tools\licenses.ps1 -Check: THIRD-PARTY-LICENSES.txt is the same as a new one made from
#             Cargo.lock and the licence files of the crates (cargo metadata, no build)
#   selftest  tools\selftest.ps1: checks of the test scripts (the test place refuses folders it must
#             not remove, run folders are removed only with their marker, one run per place,
#             DS1 leaves no helper process, unmount.ps1 stops only its own unions, the rules of
#             DS2 and DS3 on prepared records and trees, the reader itself); no build;
#             two checks mount scratch unions (on -Drive and on a folder); about 55 s
#   unit      tools\test.ps1 -Suite unit (cargo test)
#   docs      tools\docs.ps1: StrictDoc export to .work\docs without warnings
#   progress  tools\progress.py --check --strict: basic rules, plus a linked test for each
#             "Verified" requirement and a linked source location for each "Implemented" or
#             "Verified" one
#
# With -System, the unit step is replaced by three steps, and the progress check is stricter:
#   build     tools\build.ps1 (release build); the step fails when the output has a warning
#   system    tools\test.ps1 -Suite all -NoBuild (unit tests, battery on the drive and on a folder
#             mount, extra, rust, crash, crashwin, kill, watchfault, disturb); it also writes the StrictDoc test reports
#             in docs\test-reports. The branches of the test unions go to the test place outside the
#             repository (-TestRoot, see tools\test.ps1). During the whole step a reader
#             (tests\system\disturb.py) reads the repository tree like an editor's file watcher;
#             DS2 fails when it died, started late, read another folder, stopped reading or did not
#             see the probe file of the end of the run, or another check failed; DS3 when something
#             of a test union is in the repository tree after the run (ISSUE-29). This script never
#             passes -NoReader. The drive letter (-Drive, default T) must be free. -Kills sets
#             the number of random kills of the random-kill suite (RK1, default 20); the suite also
#             runs 48 rounds that end at named crash points from a fixed seed (RK2: 32 with random
#             changes, 16 directed ones); together about 50 to 55 s. The teeth check of ISSUE-24
#             (fault builds that each take out one part of an M1 fix, run by hand) lists which of
#             them the suite finds with these defaults, and which unit test finds the parts that
#             change no view after a kill.
#             Before a release run -Kills 250. -Issue23 expected: a lost pending delete after a
#             copy-up or rename (ISSUE-23) does not fail the suite (default: it does), except in a
#             directed round of RK2.
#   install   tests\install\run.ps1: the package script, tools\licenses.ps1 -Check (also on changed
#             copies of the file), install.ps1 and uninstall.ps1 against a
#             web server on 127.0.0.1, in Windows PowerShell 5.1 and PowerShell 7, with the
#             release build of this call. It needs no administrator rights, starts no WinFsp
#             setup and does not change the PATH of the user (it uses a test key). About 2
#             minutes. Skipped when the build failed.
#   progress  also --require-passing-tests: each "Verified" requirement needs a passing test
#             result and no failed one, or (when its VERIFICATION names an automated check)
#             that check passed in this call
#
# The script runs every step it can, prints a table at the end and exits with 1 when a step
# failed. The system step is skipped when the build failed. The names of the passed steps that
# are automated checks (build, lint, licenses, docs, system, install) go to progress.py --checks-passed.
#
# @relation(REQ-PRJ-03, scope=file)
param(
    [switch]$System,
    [string]$Drive = 'T',
    [ValidateRange(1, 100000)][int]$Kills = 20,
    [ValidateSet('violation', 'expected')][string]$Issue23 = 'violation',
    [string]$TestRoot = ''
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$Tools = $PSScriptRoot
$env:PYTHONUTF8 = '1'
$results = [System.Collections.Generic.List[object]]::new()
$passed = [System.Collections.Generic.List[string]]::new()

# Runs a script in a child pwsh, shows its output, and records PASS or FAIL.
# -FailOnWarning: also FAIL when an output line starts with "warning" (cargo warnings).
function Invoke-Step([string]$Name, [string]$Script, [string[]]$Arguments = @(), [switch]$FailOnWarning) {
    Write-Host ''
    Write-Host "==================== $Name ====================" -ForegroundColor Cyan
    $start = Get-Date
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $warnings = 0
    try {
        & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Tools $Script) @Arguments 2>&1 | ForEach-Object {
            $line = "$_"
            if ($line -match '^\s*warning\b') { $warnings++ }
            Write-Host $line
        }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }
    $ok = ($code -eq 0) -and -not ($FailOnWarning -and $warnings -gt 0)
    $note = "exit code $code"
    if ($FailOnWarning) { $note += ", $warnings warning line(s)" }
    $results.Add([pscustomobject]@{ Step = $Name; Result = $(if ($ok) { 'PASS' } else { 'FAIL' }); Seconds = [int]((Get-Date) - $start).TotalSeconds; Note = $note })
    if ($ok) { $passed.Add($Name) }
    return $ok
}

function Skip-Step([string]$Name, [string]$Why) {
    $results.Add([pscustomobject]@{ Step = $Name; Result = 'SKIP'; Seconds = 0; Note = $Why })
}

$null = Invoke-Step 'lint' 'build.ps1' @('-Check')
$null = Invoke-Step 'licenses' 'licenses.ps1' @('-Check')
$null = Invoke-Step 'selftest' 'selftest.ps1' @('-Drive', $Drive)
if (-not $System) {
    $null = Invoke-Step 'unit' 'test.ps1' @('-Suite', 'unit')
} else {
    # test.ps1 -Suite all runs the unit tests too.
    if (Invoke-Step 'build' 'build.ps1' -FailOnWarning) {
        $testArgs = @('-Suite', 'all', '-Drive', $Drive, '-NoBuild', '-Kills', "$Kills", '-Issue23', $Issue23)
        if ($TestRoot) { $testArgs += @('-TestRoot', $TestRoot) }
        $null = Invoke-Step 'system' 'test.ps1' $testArgs
        $null = Invoke-Step 'install' '..\tests\install\run.ps1'
    } else {
        Skip-Step 'system' 'the release build failed'
        Skip-Step 'install' 'the release build failed'
    }
}
$null = Invoke-Step 'docs' 'docs.ps1'

# The progress check (StrictDoc's index of the documents, the markers and the test reports).
Write-Host ''
Write-Host '==================== progress ====================' -ForegroundColor Cyan
$python = Join-Path $Root '.venv\Scripts\python.exe'
$checks = @($passed | Where-Object { $_ -in 'build', 'lint', 'licenses', 'docs', 'system', 'install' }) -join ','
$progressArgs = @((Join-Path $Tools 'progress.py'), '--check', '--strict', '--checks-passed', $checks)
if ($System) { $progressArgs += '--require-passing-tests' }
$start = Get-Date
if (Test-Path -LiteralPath $python) {
    # the self-test of the progress model first (how it finds a Rust unit test)
    & $python (Join-Path $Tools 'strictdoc\test_progress_model.py')
    $code = $LASTEXITCODE
    if ($code -eq 0) {
        & $python @progressArgs
        $code = $LASTEXITCODE
    }
} else {
    Write-Host "StrictDoc is not installed in .venv (see tools\docs.ps1)."
    $code = 2
}
$results.Add([pscustomobject]@{
        Step = 'progress'; Result = $(if ($code -eq 0) { 'PASS' } else { 'FAIL' }); Seconds = [int]((Get-Date) - $start).TotalSeconds
        Note = "exit code $code" + $(if ($System) { ', with passing test results' } else { '' })
    })

Write-Host ''
Write-Host '==================== summary ====================' -ForegroundColor Cyan
$results | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
$failed = @($results | Where-Object { $_.Result -ne 'PASS' })
if ($failed.Count -gt 0) {
    Write-Host ("CHECK FAILED: " + (($failed | ForEach-Object { "$($_.Step) ($($_.Result))" }) -join ', ')) -ForegroundColor Red
    exit 1
}
Write-Host ('CHECK PASSED' + $(if ($System) { ' (with all system tests)' } else { ' (without the system tests; add -System for them)' })) -ForegroundColor Green
exit 0

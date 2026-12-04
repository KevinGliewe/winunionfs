# selftest.ps1 - checks of the test scripts themselves (no build; about 55 s).
#
# Usage:
#   pwsh -NoProfile -File tools\selftest.ps1 [-Drive T]
#
# What it checks (ISSUE-29, the review of it and the re-check of 2026-12-04):
#   P1  a test place of blanks only is refused (-TestRoot and WINUNIONFS_TEST_ROOT)
#   P2  places that test.ps1 must not use are refused: a drive root, the temp folder, the user
#       profile, a folder inside the repository, a folder above the repository, a too long path,
#       a folder that is not empty and has no place marker; and, each with a case that only its
#       own rule refuses: a file, the root of a share, an empty folder of the user, a place with
#       a marker above a (scratch) repository
#   P3  test.ps1 itself stops on such a place before it does anything, and the files of the user
#       in folders with a suite's name (rust, disturb) are still there
#   P4  in a place made by test.ps1, a run folder without its marker is not removed; one with the
#       marker is removed and made again; a run folder in a place without the place marker, and a
#       run folder that is a junction (to a folder with a run marker) are refused; the old
#       .work\runs layout is removed only when it holds nothing but run folders
#   P5  a second lock on the same place is refused (one test run at a time); test.ps1 stops at
#       once when another run holds the place
#   P6  Test-InRepo sees the repository through the \\?\ form and the admin share of this
#       computer; a path through a junction counts as below the target of the junction (the
#       junction of the test points to a scratch folder, never to the repository)
#   P7  disturb_checks.py: when it is killed, its disturber (disturb.py) ends too (job object);
#       a --work folder that is not its own is not removed
#   P8  a hard kill of test.ps1 ends the processes it started (a fake python stands in for the
#       check scripts; skipped when the release exe is missing)
#   P9  disturb_checks.py killed right after its drive answers leaves no union and no disturber
#       (mounts scratch branches on -Drive; skipped when the exe is missing or the drive is in use)
#   P10 unmount.ps1 leaves alone a recorded PID whose process has another start time (also with
#       the same exe name) or is not a winunionfs exe (dummy ping processes); a record without a
#       start time is left alone too, but its record stays, the exit code is 1 and the output
#       says how to stop the process
#   P11 unmount.ps1 stops its own process that was started through an 8.3 path of the exe
#   P12 the other rules of the old .work\runs tree: a file, a link with a suite's name, and a tree
#       that is itself a link keep the tree and the targets of the links
#   P13 test.ps1 takes the lock before its build check: with the place locked and the exe older
#       than the sources, it stops without a build
#   P14 mount.ps1 and unmount.ps1 as a pair (a folder mount of scratch branches, the exe started
#       through an 8.3 path): the record holds the real start time of the process; when the
#       record names another winunionfs exe, unmount.ps1 leaves the process alone, keeps the
#       record and exits with 1; with the right record it stops the process and removes the
#       record (skipped when the exe is missing)
#   P15 the rules of DS3 (disturb_checks.py scan) on prepared scratch trees: nothing is found in a
#       tree with sources, editor files, the normal outputs and .git; each kind of thing of a
#       test union (metadata folder, copy-up temp folder, journal, markers, run and place
#       markers, the lock file of a place, both state files, mount logs, branch folders, a
#       folder link) is found and named, also
#       below .work\tp and .work\runs (only .work\mount is skipped); a folder mount point and
#       branch folders that only the reader's change events saw are found
#   P16 the verdict of DS2 (disturb_checks.py verdict) on prepared records: it passes only when
#       the reader ran the whole run and every other check passed; it fails for a reader that
#       died, never started or made no walk, that opened nothing or failed most opens, saw no
#       change, had an ended thread, stopped writing its statistics, stopped walking long
#       before the end, or stopped opening the names of its walk or of its change events while
#       the walk went on; that was not seen running when the first mount suite started, or
#       started after it; whose statistics name another PID or an older start; for a record
#       without its stop time; for a reader of a sub-folder, with a longer skip list or other
#       settings than DS1; whose holders did not open each name of its last full walk, or whose
#       last full walk listed far fewer names than the tree has; when the probe file of the end
#       of the run is not in its events, its last change events are older than the probe, no
#       holder took a new name after the probe, or there was no probe; for a failed or old
#       result of another suite, for a failed DS1 or DS3; DS3 fails when the reader's events
#       file is missing or shorter than its count of new names; without the reader DS2 and DS3
#       are skipped
#   P17 disturb.py itself, short runs on scratch trees: on a missing folder it counts no walk,
#       names its ended thread and ends itself with exit code 3; a change event below a --skip
#       folder is written to the events file but not opened; with --watch-new-only a change of a
#       listed file is not queued; it records the times of its last walk opens and of the last
#       queued and taken new name, the counts of its last full walk and its settings; a new
#       folder that becomes a link 0.6 s later gets a second events line with the link bit (a
#       folder turned into a junction in place); a rename inside the tree gets a line for the
#       new name
#   P18 Start-Reader, Set-ReaderFirstMountSuite, Invoke-ReaderProbe and Stop-Reader
#       (tools\common.ps1, used by tools\test.ps1): the reader starts with the settings of DS1,
#       its root and --parent-pid, and its PID is recorded; the start of the first mount suite
#       records whether the reader ran then; the probe file is reported and opened by a running
#       reader and removed, and no probe is made for a reader that does not run; Stop-Reader
#       finds a running reader alive and ends it; a reader ended before is recorded as not
#       running; a PID with another start time is left alone
#   Not in the self-test (they need a full run; done by hand, see ISSUE-29): DS3 with a real test
#   place inside a repository, and DS2 with the real reader ended by its PID during a run.
#
# The scratch folder is <temp folder>\winunionfs-selftest-<pid>; it is removed at the end. A
# scratch folder of an earlier self-test that was killed (its PID does not run pwsh any more) is
# removed at the start; links in it are removed as links, never followed. The self-test runs in a
# job object that ends its child processes when it is killed.
# -Drive is passed to disturb_checks.py and test.ps1; only P9 mounts on it.
#
# @relation(ISSUE-29, scope=file)
param([string]$Drive = 'T')

. (Join-Path $PSScriptRoot 'common.ps1')
$ErrorActionPreference = 'Stop'
$Drive = $Drive.TrimEnd(':', '\').ToUpperInvariant() + ':'
$Python = if ($env:WINUNIONFS_PYTHON) { $env:WINUNIONFS_PYTHON } else { 'python' }

$failures = [System.Collections.Generic.List[string]]::new()
$count = 0
function Check([string]$Id, [string]$What, [bool]$Ok, [string]$Detail = '') {
    $script:count++
    $state = if ($Ok) { 'PASS' } else { 'FAIL' }
    Write-Host ("{0,-4} {1} {2}{3}" -f $state, $Id, $What, $(if ($Detail) { " -- $Detail" } else { '' }))
    if (-not $Ok) { $failures.Add("$Id $What") }
}
# Runs $Block and returns the error text, or $null when it did not throw. A missing function is
# not a refusal: it stops the self-test.
function Get-Refusal([scriptblock]$Block) {
    try { $null = & $Block; return $null } catch {
        if ($_.Exception -is [System.Management.Automation.CommandNotFoundException]) { throw }
        return "$($_.Exception.Message)"
    }
}

$tempRoot = [IO.Path]::GetTempPath()
if (-not $tempRoot -or -not $tempRoot.Trim()) { throw 'the temp folder was not found' }
# A kill of the self-test must not leave its child processes (test.ps1, python, dummies) running.
$jobError = Join-KillOnCloseJob
if ($jobError) { Write-Host "note: $jobError; a killed self-test can leave child processes" }

# Removes a scratch tree of the self-test: links (junctions) first, as links only, then the rest.
function Remove-ScratchTree([string]$Tree) {
    if (-not $Tree -or -not $Tree.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -or
        (Split-Path -Leaf $Tree) -notmatch '^winunionfs-selftest-\d+$') { return }
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($Tree)
    while ($stack.Count) {
        foreach ($d in [IO.Directory]::GetDirectories($stack.Pop())) {
            if ([IO.File]::GetAttributes($d) -band [IO.FileAttributes]::ReparsePoint) { [IO.Directory]::Delete($d, $false) }
            else { $stack.Push($d) }
        }
    }
    Remove-Item -LiteralPath $Tree -Recurse -Force -ErrorAction SilentlyContinue
}
# Scratch folders of earlier self-tests that were killed: their PID no longer runs pwsh.
foreach ($old in @(Get-ChildItem -LiteralPath $tempRoot -Directory -Filter 'winunionfs-selftest-*' -ErrorAction SilentlyContinue)) {
    if ($old.Name -notmatch '^winunionfs-selftest-(\d+)$' -or [int]$Matches[1] -eq $PID) { continue }
    $owner = Get-Process -Id ([int]$Matches[1]) -ErrorAction SilentlyContinue
    if ($owner -and $owner.ProcessName -match '^(pwsh|powershell)$') { continue }
    try { Remove-ScratchTree $old.FullName; Write-Host "removed the scratch folder of a killed self-test: $($old.FullName)" } catch { }
}

$Scratch = Join-Path $tempRoot "winunionfs-selftest-$PID"
$junction = Join-Path $Scratch 'junction'
$runJunction = Join-Path $Scratch 'place with spaces\crash'
New-Item -ItemType Directory -Force $Scratch | Out-Null
try {
    # ---- P1
    Check 'P1' 'blank -TestRoot is refused' ($null -ne (Get-Refusal { Get-TestRoot '   ' }))
    $oldEnv = $env:WINUNIONFS_TEST_ROOT
    try {
        $env:WINUNIONFS_TEST_ROOT = ' '
        Check 'P1' 'blank WINUNIONFS_TEST_ROOT is refused' ($null -ne (Get-Refusal { Get-TestRoot '' }))
    } finally { $env:WINUNIONFS_TEST_ROOT = $oldEnv }

    # ---- P2
    $fake = Join-Path $Scratch 'fake home'
    $userFiles = @((Join-Path $fake 'rust\my-project\main.rs'), (Join-Path $fake 'disturb\notes.txt'))
    foreach ($f in $userFiles) { New-Item -ItemType Directory -Force (Split-Path -Parent $f) | Out-Null; Set-Content -LiteralPath $f 'user data' }
    $long = Join-Path $Scratch ('L' * [Math]::Max(1, $TestPlaceMaxLength + 5 - $Scratch.Length))
    $refused = [ordered]@{
        'a drive root'                    = [IO.Path]::GetPathRoot($tempRoot)
        'the temp folder'                 = $tempRoot
        'the user profile'                = $env:USERPROFILE
        'a folder inside the repository'  = (Join-Path $RepoRoot '.work\selftest-place')
        'a folder above the repository'   = (Split-Path -Parent $RepoRoot)
        'a too long path'                 = $long
        'a non-empty folder w/o marker'   = $fake
    }
    foreach ($k in $refused.Keys) {
        $p = $refused[$k]
        $msg = Get-Refusal { Assert-TestPlace (Get-TestRoot $p) }
        Check 'P2' "refused: $k" ($null -ne $msg) $(if ($msg) { '' } else { "accepted $p" })
    }
    # Cases that only one rule refuses (the places above are also refused by the non-empty rule,
    # so they would not show a missing rule; ISSUE-29 re-check F4).
    $aFile = Join-Path $Scratch 'a-file.txt'
    Set-Content -LiteralPath $aFile 'user data'
    Check 'P2' 'refused (only by its rule): a file' ($null -ne (Get-Refusal { Assert-TestPlace $aFile }))
    # the root of a share that does not exist: nothing else refuses it
    Check 'P2' 'refused (only by its rule): the root of a share' ($null -ne (Get-Refusal { Assert-TestPlace '\\localhost\winunionfs-selftest-no-such-share' }))
    # an empty folder of the user: PUBLIC points to a new scratch folder for this check
    $special = Join-Path $Scratch 'special-empty'
    New-Item -ItemType Directory -Force $special | Out-Null
    $oldPublic = $env:PUBLIC
    try {
        $env:PUBLIC = $special
        Check 'P2' 'refused (only by its rule): an empty folder of the user' ($null -ne (Get-Refusal { Assert-TestPlace $special }))
    } finally { $env:PUBLIC = $oldPublic }
    # a folder above the repository that carries a place marker: a scratch "repository" below it
    $outer = Join-Path $Scratch 'outer'
    New-Item -ItemType Directory -Force (Join-Path $outer 'repo') | Out-Null
    Set-Content -LiteralPath (Join-Path $outer $TestPlaceMarker) 'marker'
    $realRepo = $RepoRoot
    try {
        $RepoRoot = Join-Path $outer 'repo'
        Check 'P2' 'refused (only by its rule): a place with marker above the repository' ($null -ne (Get-Refusal { Assert-TestPlace $outer }))
    } finally { $RepoRoot = $realRepo }
    Check 'P2' 'not created: the folder inside the repository' (-not (Test-Path -LiteralPath (Join-Path $RepoRoot '.work\selftest-place')))
    $okPlace = Join-Path $Scratch 'place with spaces'
    Check 'P2' 'accepted: a new folder outside the repository' ($null -eq (Get-Refusal { Assert-TestPlace (Get-TestRoot $okPlace) }))

    # ---- P3: test.ps1 end to end (suite unit: with a broken check it would only run cargo test)
    $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'test.ps1') -Suite unit -TestRoot $fake 2>&1 | Out-String
    $code = $LASTEXITCODE
    Check 'P3' 'test.ps1 stops on a foreign non-empty place' (($code -ne 0) -and ($out -match 'cannot be used')) "exit code $code"
    $kept = @($userFiles | Where-Object { Test-Path -LiteralPath $_ }).Count
    Check 'P3' 'the user files in rust\ and disturb\ are still there' ($kept -eq $userFiles.Count) "$kept of $($userFiles.Count)"

    # ---- P4
    $place = Initialize-TestPlace $okPlace
    Check 'P4' 'a new place gets its marker' (Test-Path -LiteralPath (Join-Path $place $TestPlaceMarker) -PathType Leaf)
    $foreign = Join-Path $place 'rust\mine.txt'
    New-Item -ItemType Directory -Force (Split-Path -Parent $foreign) | Out-Null
    Set-Content -LiteralPath $foreign 'not a test file'
    Check 'P4' 'a run folder without marker is refused' ($null -ne (Get-Refusal { New-RunDir $place 'rust' }))
    Check 'P4' 'its file is still there' (Test-Path -LiteralPath $foreign)
    $dir = New-RunDir $place 'kill'
    Set-Content -LiteralPath (Join-Path $dir 'old.txt') 'old run'
    $dir = New-RunDir $place 'kill'
    Check 'P4' 'a run folder with marker is made again' ((Test-Path -LiteralPath (Join-Path $dir $TestRunMarker)) -and -not (Test-Path -LiteralPath (Join-Path $dir 'old.txt')))
    Check 'P4' 'an unknown run name is refused' ($null -ne (Get-Refusal { Remove-RunDir $place 'my-project' }))
    Check 'P4' 'an empty place or name is refused' (($null -ne (Get-Refusal { Remove-RunDir '' 'kill' })) -and ($null -ne (Get-Refusal { Remove-RunDir $place '' })))
    Check 'P4' 'a place without marker is refused' ($null -ne (Get-Refusal { Remove-RunDir $fake 'rust' }))
    Check 'P4' 'the run folders of a place with marker are not refused again' ($null -eq (Get-Refusal { Assert-TestPlace $place }))
    # a run folder WITH its marker in a place WITHOUT the place marker: only the place rule refuses
    $noMark = Join-Path $Scratch 'no-place-marker'
    $noMarkFile = Join-Path $noMark 'kill\mine.txt'
    New-Item -ItemType Directory -Force (Split-Path -Parent $noMarkFile) | Out-Null
    Set-Content -LiteralPath (Join-Path $noMark "kill\$TestRunMarker") 'marker'
    Set-Content -LiteralPath $noMarkFile 'user data'
    Check 'P4' 'a run folder in a place without marker is refused' (($null -ne (Get-Refusal { Remove-RunDir $noMark 'kill' })) -and (Test-Path -LiteralPath $noMarkFile))
    # a run folder that is a junction to a folder that has a run marker (ISSUE-29 re-check F5)
    $runTarget = Join-Path $Scratch 'run-target'
    New-Item -ItemType Directory -Force $runTarget | Out-Null
    Set-Content -LiteralPath (Join-Path $runTarget $TestRunMarker) 'marker'
    Set-Content -LiteralPath (Join-Path $runTarget 'mine.txt') 'user data'
    New-Item -ItemType Junction -Path $runJunction -Target $runTarget | Out-Null
    $msg = Get-Refusal { Remove-RunDir $place 'crash' }
    if (Test-Path -LiteralPath $runJunction) { [IO.Directory]::Delete($runJunction, $false) }   # the link only, never the target
    Check 'P4' 'a run folder that is a junction is refused and its target kept' (($null -ne $msg) -and (Test-Path -LiteralPath (Join-Path $runTarget 'mine.txt')))
    # the tree of the old layout (.work\runs): removed only when it holds only run folders (F6)
    $oldRuns = Join-Path $Scratch 'old-runs'
    New-Item -ItemType Directory -Force (Join-Path $oldRuns 'kill'), (Join-Path $oldRuns 'my-notes') | Out-Null
    Set-Content -LiteralPath (Join-Path $oldRuns 'my-notes\notes.txt') 'user data'
    $null = Remove-OldRunsTree $oldRuns
    Check 'P4' 'the old run tree with a foreign folder is kept' (Test-Path -LiteralPath (Join-Path $oldRuns 'my-notes\notes.txt'))
    Remove-Item -LiteralPath (Join-Path $oldRuns 'my-notes') -Recurse -Force -ErrorAction SilentlyContinue
    $null = Remove-OldRunsTree $oldRuns
    Check 'P4' 'the old run tree with only run folders is removed' (-not (Test-Path -LiteralPath $oldRuns))
    Check 'P4' 'an empty path for the old run tree does nothing' ($null -eq (Get-Refusal { $null = Remove-OldRunsTree '' }))

    # ---- P5
    $lock = Lock-TestPlace $place
    try {
        Check 'P5' 'a second lock on the place is refused' ($null -ne (Get-Refusal { $l2 = Lock-TestPlace $place; $l2.Dispose() }))
    } finally { $lock.Dispose() }
    Check 'P5' 'the place can be locked again after the run' ($null -eq (Get-Refusal { $l3 = Lock-TestPlace $place; $l3.Dispose() }))
    # test.ps1 itself: with the place locked it stops at once, before a build or a check runs
    # (re-check F4 and F7). A fake python (a .cmd file) stands in for the check scripts, so that
    # no union is mounted: it answers the version question and otherwise waits WUF_SELFTEST_HOLD
    # pings (default 1).
    $fakePy = Join-Path $Scratch 'fake-python.cmd'
    Set-Content -LiteralPath $fakePy -Encoding ascii -Value @(
        '@echo off',
        'if "%~1"=="-c" (echo 1& exit /b 0)',
        'if not defined WUF_SELFTEST_HOLD set WUF_SELFTEST_HOLD=1',
        'ping -n %WUF_SELFTEST_HOLD% 127.0.0.1 >nul',
        'exit /b 3')
    $testPs1 = Join-Path $PSScriptRoot 'test.ps1'
    $oldPy = $env:WINUNIONFS_PYTHON
    $oldHold = $env:WUF_SELFTEST_HOLD
    try {
        $env:WINUNIONFS_PYTHON = $fakePy
        $lock = Lock-TestPlace $place
        try {
            $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File $testPs1 -Suite kill -NoBuild -Kills 1 -KillPoints 0 -Drive $Drive -TestRoot $place 2>&1 | Out-String
            $code = $LASTEXITCODE
        } finally { $lock.Dispose() }
        Check 'P5' 'test.ps1 stops when another run holds the place' (($code -ne 0) -and ($out -match 'another test run uses the test place')) "exit code $code"

        # ---- P8: a hard kill of test.ps1 ends its child processes too (re-check F3)
        if (Test-Path -LiteralPath $ExePath) {
            $env:WUF_SELFTEST_HOLD = '60'
            $run = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -WindowStyle Hidden -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$testPs1`"", '-Suite', 'kill', '-NoBuild', '-Kills', '1',
                '-KillPoints', '0', '-Drive', $Drive, '-TestRoot', "`"$place`"")
            $cmdPid = 0
            $kids = @()
            try {
                for ($i = 0; $i -lt 300 -and -not $cmdPid -and -not $run.HasExited; $i++) {
                    Start-Sleep -Milliseconds 100
                    $c = @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $($run.Id)" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($fakePy) -and $_.CommandLine.Contains('random_kill') })
                    if ($c.Count) { $cmdPid = [int]$c[0].ProcessId }
                }
                if ($cmdPid) {
                    Start-Sleep -Milliseconds 500
                    $kids = @(Get-CimInstance Win32_Process -Filter "ParentProcessId = $cmdPid" | ForEach-Object { [int]$_.ProcessId })
                }
            } finally {
                Stop-Process -Id $run.Id -Force -ErrorAction SilentlyContinue   # a hard kill of test.ps1
            }
            Check 'P8' 'test.ps1 started its (fake) check script' ($cmdPid -gt 0)
            if ($cmdPid) {
                $left = @()
                for ($i = 0; $i -lt 50; $i++) {
                    $left = @(@($cmdPid) + $kids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
                    if (-not $left.Count) { break }
                    Start-Sleep -Milliseconds 100
                }
                Check 'P8' 'its child processes end when test.ps1 is killed' (-not $left.Count) $(if ($left.Count) { "left: $($left -join ', ')" } else { '' })
                # only when the check failed: end the processes this test started (by PID, after
                # checking their command line)
                foreach ($l in $left) {
                    $cl = (Get-CimInstance Win32_Process -Filter "ProcessId = $l").CommandLine
                    if ($cl -and ($cl.Contains($fakePy) -or $cl -match 'ping')) { Stop-Process -Id $l -Force -ErrorAction SilentlyContinue }
                }
            }
        } else {
            Write-Host "SKIP P8 $ExePath is missing (test.ps1 needs it before a mount suite)"
        }
    } finally {
        $env:WINUNIONFS_PYTHON = $oldPy
        $env:WUF_SELFTEST_HOLD = $oldHold
    }

    # ---- P6
    Check 'P6' 'the \\?\ form is inside the repository' (Test-InRepo ('\\?\' + (Join-Path $RepoRoot 'x')))
    if ($RepoRoot -match '^([A-Za-z]):\\(.*)$') {
        $share = "\\localhost\$($Matches[1])`$\$($Matches[2])\x"
        Check 'P6' 'the admin share form is inside the repository' (Test-InRepo $share)
    }
    # The junction points to a scratch folder, never to the repository: if this script is killed
    # here, a junction to the repository would stay in the temp folder, and a cleanup tool that
    # follows junctions (for example "del /s") could then delete files of the repository.
    # Test-InRepo is Test-PathBelow with the repository as the parent, so the same code is checked.
    $junctionTarget = Join-Path $Scratch 'junction-target'
    New-Item -ItemType Directory -Force $junctionTarget | Out-Null
    New-Item -ItemType Junction -Path $junction -Target $junctionTarget | Out-Null
    Check 'P6' 'a path through a junction is below the target of the junction' (Test-PathBelow (Join-Path $junction 'tests-place') $junctionTarget)
    Check 'P6' 'a folder next to the junction is not below its target' (-not (Test-PathBelow (Join-Path $Scratch 'other') $junctionTarget))
    [IO.Directory]::Delete($junction, $false)   # removes the link only, never the target
    Check 'P6' 'a folder outside the repository is not inside it' (-not (Test-InRepo $okPlace))

    # ---- P7
    $ds1 = Join-Path $RepoRoot 'tests\system\disturb_checks.py'
    $foreignWork = Join-Path $Scratch 'foreign-work'
    New-Item -ItemType Directory -Force $foreignWork | Out-Null
    Set-Content -LiteralPath (Join-Path $foreignWork 'keep.txt') 'user data'
    $null = & $Python -I -X utf8 $ds1 --exe (Join-Path $Scratch 'never-started.exe') --drive $Drive --work $foreignWork --repo $RepoRoot 2>&1
    Check 'P7' 'a foreign --work folder is refused and kept' (($LASTEXITCODE -ne 0) -and (Test-Path -LiteralPath (Join-Path $foreignWork 'keep.txt'))) "exit code $LASTEXITCODE"

    $work = Join-Path $Scratch 'ds1'
    $stats = Join-Path $work 'disturb-stats.json'
    $proc = Start-Process -FilePath (Get-Command $Python).Source -PassThru -WindowStyle Hidden -ArgumentList @(
        '-I', '-X', 'utf8', "`"$ds1`"", '--exe', "`"$(Join-Path $Scratch 'never-started.exe')`"", '--drive', $Drive,
        '--work', "`"$work`"", '--repo', "`"$RepoRoot`"", '--wait-before-mount', '60')
    $disturberPid = 0
    try {
        for ($i = 0; $i -lt 100 -and -not $disturberPid; $i++) {
            Start-Sleep -Milliseconds 100
            try { $disturberPid = [int](Get-Content -LiteralPath $stats -Raw -ErrorAction Stop | ConvertFrom-Json).pid } catch { }
        }
        Check 'P7' 'the disturber started' ($disturberPid -gt 0)
    } finally {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue   # a hard kill of disturb_checks.py
    }
    if ($disturberPid -gt 0) {
        $left = $null
        for ($i = 0; $i -lt 50; $i++) {
            $left = Get-Process -Id $disturberPid -ErrorAction SilentlyContinue
            if (-not $left) { break }
            Start-Sleep -Milliseconds 100
        }
        Check 'P7' 'the disturber ends when disturb_checks.py is killed' (-not $left) "disturber PID $disturberPid"
        # only when this check failed: end the process that this test started (by its PID, after
        # checking that it is the python of disturb.py)
        if ($left -and ((Get-CimInstance Win32_Process -Filter "ProcessId = $disturberPid").CommandLine -match 'disturb\.py')) {
            Stop-Process -Id $disturberPid -Force -ErrorAction SilentlyContinue
        }
    }

    # ---- P9: disturb_checks.py killed right after its drive answers: its union ends too
    # (re-check F1). This part mounts a union of scratch folders on -Drive; it is skipped when
    # the exe is missing or the drive is in use.
    if ((Test-Path -LiteralPath $ExePath) -and -not (Test-Path -LiteralPath "$Drive\")) {
        $work2 = Join-Path $Scratch 'ds1-mount'
        $proc2 = Start-Process -FilePath (Get-Command $Python).Source -PassThru -WindowStyle Hidden -ArgumentList @(
            '-I', '-X', 'utf8', "`"$ds1`"", '--exe', "`"$ExePath`"", '--drive', $Drive, '--work', "`"$work2`"",
            '--repo', "`"$RepoRoot`"", '--renames', '400', '--wait-before-mount', '0.2')
        $answered = $false
        try {
            $deadline = (Get-Date).AddSeconds(30)
            while ((Get-Date) -lt $deadline -and -not $proc2.HasExited) {
                if (Test-Path -LiteralPath "$Drive\") { $answered = $true; break }
                Start-Sleep -Milliseconds 5
            }
        } finally {
            Stop-Process -Id $proc2.Id -Force -ErrorAction SilentlyContinue   # a hard kill of disturb_checks.py
        }
        Check 'P9' 'DS1 mounted its union' $answered
        $leftU = @()
        for ($i = 0; $i -lt 50; $i++) {
            $leftU = @(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($work2) -and $_.ProcessId -ne $proc2.Id })
            if (-not $leftU.Count -and -not (Test-Path -LiteralPath "$Drive\")) { break }
            Start-Sleep -Milliseconds 100
        }
        Check 'P9' 'the union and the disturber end when DS1 is killed after its drive answers' ((-not $leftU.Count) -and -not (Test-Path -LiteralPath "$Drive\")) $(if ($leftU.Count) { "left: $(($leftU | ForEach-Object { "$($_.ProcessId) $($_.Name)" }) -join ', ')" } else { '' })
        # only when the check failed: end what this test started (their command line names the
        # scratch folder of this test)
        foreach ($u in $leftU) { Stop-Process -Id $u.ProcessId -Force -ErrorAction SilentlyContinue }
    } else {
        Write-Host "SKIP P9 $ExePath is missing or drive $Drive is in use"
    }

    # ---- P10: unmount.ps1 (which test.ps1 calls for an old run folder) leaves a process alone
    # that a state file names but that it did not start (re-check F2): a copy of ping.exe named
    # like the union exe, with another start time in the record; and ping.exe itself, with the
    # right start time but not a winunionfs exe.
    $stateDir = Join-Path $Scratch 'state'
    New-Item -ItemType Directory -Force $stateDir | Out-Null
    $pingExe = Join-Path $env:SystemRoot 'System32\PING.EXE'
    $lookAlike = Join-Path $Scratch 'winunionfs-selftest-dummy.exe'
    Copy-Item -LiteralPath $pingExe -Destination $lookAlike
    foreach ($case in @(
            @{ What = 'a process of the same exe name with another start time'; Exe = $lookAlike; Shift = -10000000 },
            @{ What = 'a process that is not a winunionfs exe'; Exe = $pingExe; Shift = 0 })) {
        $dummy = Start-Process -FilePath $case.Exe -ArgumentList @('-n', '60', '127.0.0.1') -PassThru -WindowStyle Hidden
        try {
            $ticks = $dummy.StartTime.ToUniversalTime().Ticks + $case.Shift
            [ordered]@{ Pid = $dummy.Id; StartTicks = $ticks; Exe = (Resolve-Path -LiteralPath $case.Exe).Path; Drive = 'Q:' } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $stateDir "pid-$($dummy.Id).json") -Encoding utf8
            $null = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'unmount.ps1') -StateDir $stateDir 2>&1
            $dummy.Refresh()
            Check 'P10' "unmount.ps1 leaves alone: $($case.What)" (-not $dummy.HasExited)
        } finally {
            Stop-Process -Id $dummy.Id -Force -ErrorAction SilentlyContinue   # the process this test started
            $null = $dummy.WaitForExit(5000)
        }
    }
    # A record without a start time (an older mount.ps1): left alone, but not forgotten: the record
    # stays, the exit code is 1, and the output says how to stop the process.
    $dummy = Start-Process -FilePath $lookAlike -ArgumentList @('-n', '60', '127.0.0.1') -PassThru -WindowStyle Hidden
    try {
        $recFile = Join-Path $stateDir "pid-$($dummy.Id).json"
        [ordered]@{ Pid = $dummy.Id; Exe = (Resolve-Path -LiteralPath $lookAlike).Path; Drive = 'Q:' } |
            ConvertTo-Json | Set-Content -LiteralPath $recFile -Encoding utf8
        $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'unmount.ps1') -StateDir $stateDir 2>&1 | Out-String
        $code = $LASTEXITCODE
        $dummy.Refresh()
        Check 'P10' 'unmount.ps1 leaves alone: a record without a start time' (-not $dummy.HasExited)
        Check 'P10' 'that record stays, the exit code is 1 and the output says how to stop it' (
            (Test-Path -LiteralPath $recFile) -and $code -eq 1 -and $out -match '--stop') "exit code $code"
        Remove-Item -LiteralPath $recFile -Force -ErrorAction SilentlyContinue
    } finally {
        Stop-Process -Id $dummy.Id -Force -ErrorAction SilentlyContinue
        $null = $dummy.WaitForExit(5000)
    }
    # P11: a process that mount.ps1 started through an 8.3 path of the exe (mount.ps1
    # -Exe with a short name) is still ours: unmount.ps1 must stop it. The record then holds the
    # 8.3 path, and the running process reports its image under the same 8.3 path.
    $own = Join-Path $Scratch 'winunionfs-selftest-own.exe'
    Copy-Item -LiteralPath $pingExe -Destination $own
    $short = (New-Object -ComObject Scripting.FileSystemObject).GetFile($own).ShortPath
    if ($short -ne $own) {
        $dummy = Start-Process -FilePath $short -ArgumentList @('-n', '60', '127.0.0.1') -PassThru -WindowStyle Hidden
        try {
            [ordered]@{ Pid = $dummy.Id; StartTicks = $dummy.StartTime.ToUniversalTime().Ticks; Exe = (Resolve-Path -LiteralPath $short).Path; Drive = 'Q:' } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $stateDir "pid-$($dummy.Id).json") -Encoding utf8
            $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'unmount.ps1') -StateDir $stateDir 2>&1 | Out-String
            $null = $dummy.WaitForExit(15000)
            Check 'P11' 'unmount.ps1 stops its own process started through an 8.3 path' $dummy.HasExited ($out.Trim() -replace '\s+', ' ')
        } finally {
            Stop-Process -Id $dummy.Id -Force -ErrorAction SilentlyContinue
            $null = $dummy.WaitForExit(5000)
        }
    } else {
        Write-Host 'SKIP P11 no 8.3 names on this volume'
    }

    # ---- P12: the other rules of the old .work\runs tree (F6): a file, a link that has a
    # suite's name, and a tree that is itself a link keep the tree (and the targets of links).
    $old2 = Join-Path $Scratch 'old-runs2'
    New-Item -ItemType Directory -Force (Join-Path $old2 'kill') | Out-Null
    Set-Content -LiteralPath (Join-Path $old2 'notes.txt') 'user data'
    $null = Remove-OldRunsTree $old2
    Check 'P12' 'the old run tree with a file is kept' (Test-Path -LiteralPath (Join-Path $old2 'notes.txt'))
    $linkTarget = Join-Path $Scratch 'old-link-target'
    New-Item -ItemType Directory -Force $linkTarget | Out-Null
    Set-Content -LiteralPath (Join-Path $linkTarget 'mine.txt') 'user data'
    $old3 = Join-Path $Scratch 'old-runs3'
    New-Item -ItemType Directory -Force (Join-Path $old3 'kill') | Out-Null
    $old3Link = Join-Path $old3 'rust'
    New-Item -ItemType Junction -Path $old3Link -Target $linkTarget | Out-Null
    $null = Remove-OldRunsTree $old3
    $kept3 = Test-Path -LiteralPath $old3Link
    if ($kept3) { [IO.Directory]::Delete($old3Link, $false) }
    Check 'P12' 'the old run tree with a junction of a suite name is kept' $kept3
    $old4 = Join-Path $Scratch 'old-runs4'
    New-Item -ItemType Directory -Force (Join-Path $linkTarget 'kill') | Out-Null
    New-Item -ItemType Junction -Path $old4 -Target $linkTarget | Out-Null
    Remove-Item -LiteralPath (Join-Path $linkTarget 'mine.txt')   # the target holds only a suite folder now
    $null = Remove-OldRunsTree $old4
    $kept4 = Test-Path -LiteralPath $old4
    if ($kept4) { [IO.Directory]::Delete($old4, $false) }
    Check 'P12' 'an old run tree that is a junction is kept' ($kept4 -and (Test-Path -LiteralPath (Join-Path $linkTarget 'kill')))

    # ---- P13: test.ps1 takes the lock before the build check (F7). The exe is made older
    # than the sources for this check, so that test.ps1 would build; with the place locked it must
    # stop before that.
    if (Test-Path -LiteralPath $ExePath) {
        $exeTime = (Get-Item -LiteralPath $ExePath).LastWriteTimeUtc
        $env:WINUNIONFS_PYTHON = $fakePy
        $lock = Lock-TestPlace $place
        try {
            (Get-Item -LiteralPath $ExePath).LastWriteTimeUtc = [datetime]::new(2000, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
            $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File $testPs1 -Suite kill -Kills 1 -KillPoints 0 -Drive $Drive -TestRoot $place 2>&1 | Out-String
        } finally {
            $lock.Dispose()
            (Get-Item -LiteralPath $ExePath).LastWriteTimeUtc = $exeTime
            $env:WINUNIONFS_PYTHON = $oldPy
        }
        Check 'P13' 'test.ps1 stops at a held lock before it builds' (($out -match 'another test run uses the test place') -and ($out -notmatch '(?m)^built |Compiling|Finished')) $(if ($out -match '(?m)^built ') { 'it built first' } else { '' })
    } else {
        Write-Host "SKIP P13 $ExePath is missing"
    }

    # ---- P14: mount.ps1 and unmount.ps1 as a pair: a folder mount of scratch branches, with the
    # exe started through an 8.3 path. The record must hold the real start time of the process,
    # and unmount.ps1 must stop it and remove the record.
    if (Test-Path -LiteralPath $ExePath) {
        $pairExe = Join-Path $Scratch 'winunionfs-selftest-pair.exe'
        Copy-Item -LiteralPath $ExePath -Destination $pairExe
        $pairShort = (New-Object -ComObject Scripting.FileSystemObject).GetFile($pairExe).ShortPath
        $pair = Join-Path $Scratch 'pair'
        foreach ($b in 'up', 'lo') { New-Item -ItemType Directory -Force (Join-Path $pair $b) | Out-Null }
        Set-Content -LiteralPath (Join-Path $pair 'lo\x.txt') 'lower'
        $pairState = Join-Path $pair 'state'
        $pairMnt = Join-Path $pair 'mnt'
        $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'mount.ps1') -Folder $pairMnt -Upper (Join-Path $pair 'up') -Lower (Join-Path $pair 'lo') -Exe $pairShort -StateDir $pairState 2>&1 | Out-String
        $recs = @(Get-ChildItem -LiteralPath $pairState -Filter 'pid-*.json' -File -ErrorAction SilentlyContinue)
        $pairPid = 0
        try {
            Check 'P14' 'mount.ps1 mounted the scratch union and wrote one record' ($recs.Count -eq 1 -and (Test-Path -LiteralPath (Join-Path $pairMnt 'x.txt'))) ($out.Trim() -replace '\s+', ' ')
            if ($recs.Count -eq 1) {
                $rec = Get-Content -LiteralPath $recs[0].FullName -Raw | ConvertFrom-Json
                $pairPid = [int]$rec.Pid
                $pp = Get-Process -Id $pairPid -ErrorAction SilentlyContinue
                $real = if ($pp) { $pp.StartTime.ToUniversalTime().Ticks } else { -1 }
                Check 'P14' 'the record holds the real start time of the process' ($rec.PSObject.Properties['StartTicks'] -and [long]$rec.StartTicks -eq $real) "record $($rec.StartTicks), process $real"
                # The same record, but it names another winunionfs exe: the PID and the start
                # time match, the exe does not, so unmount.ps1 must leave the process alone,
                # keep the record and exit with 1.
                $recText = Get-Content -LiteralPath $recs[0].FullName -Raw
                $otherExe = Join-Path $Scratch 'winunionfs-selftest-other.exe'
                Copy-Item -LiteralPath $ExePath -Destination $otherExe
                $rec.Exe = $otherExe
                Set-Content -LiteralPath $recs[0].FullName -Value ($rec | ConvertTo-Json)
                $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'unmount.ps1') -StateDir $pairState 2>&1 | Out-String
                $code = $LASTEXITCODE
                $alive = $pp -and -not $pp.WaitForExit(2000)
                Check 'P14' 'unmount.ps1 leaves alone the process when the record names another exe' (
                    $alive -and $code -eq 1 -and (Test-Path -LiteralPath $recs[0].FullName)) (($out.Trim() -replace '\s+', ' ') + " exit code $code")
                Set-Content -LiteralPath $recs[0].FullName -Value $recText -NoNewline
                $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'unmount.ps1') -StateDir $pairState 2>&1 | Out-String
                $code = $LASTEXITCODE
                $gone = $true
                if ($pp) { $gone = $pp.WaitForExit(15000) }
                Check 'P14' 'unmount.ps1 stops the union of an 8.3 exe path and removes its record' (
                    $gone -and $code -eq 0 -and -not (Test-Path -LiteralPath $recs[0].FullName)) (($out.Trim() -replace '\s+', ' ') + " exit code $code")
            }
        } finally {
            # only when a check failed: stop the union this test started, by its PID and exe
            if ($pairPid -and (Get-Process -Id $pairPid -ErrorAction SilentlyContinue)) { & $pairExe --stop $pairPid | Out-Null; Start-Sleep -Seconds 2 }
            if ($pairPid) { Stop-Process -Id $pairPid -Force -ErrorAction SilentlyContinue }
        }
    } else {
        Write-Host "SKIP P14 $ExePath is missing"
    }

    # ---- P15: the rules of DS3 (disturb_checks.py scan) on prepared scratch trees, no mount.
    # Each case is a tree that stands in for the repository; the rule must name what it found.
    $scanTree = {
        param([string]$Tree, [string]$Events = '')
        $a = @('-I', '-X', 'utf8', $ds1, 'scan', '--repo', $Tree)
        if ($Events) { $a += @('--events', $Events) }
        $o = & $Python @a 2>&1 | Out-String
        return @($LASTEXITCODE, $o)
    }
    $clean = Join-Path $Scratch 'ds3\clean'
    foreach ($f in 'crates\x\src\new_file.rs', '.work\docs\html\index.html', '.work\results\kill.json', '.work\results\kill.convert.log',
        '.work\coverage\summary.txt', 'docs\test-reports\kill.pytest.junit.xml', 'target\release\build\x\output',
        '.venv\Lib\site-packages\x\__init__.py', '.work\docs-server\cache.json', 'notes\upper.txt', 'notes\lower.txt',
        'docs\.~lock.x.sdoc#', '.git\objects\.unionfs\x', '.git\x_HIDDEN~', '.work\mount\pid-1.json', '.work\mount\mount-args.json') {
        $p = Join-Path $clean $f
        New-Item -ItemType Directory -Force (Split-Path -Parent $p) | Out-Null
        Set-Content -LiteralPath $p 'x'
    }
    Set-Content -LiteralPath (Join-Path $clean '.work\check-system.log') "==================== lint ====================`nmounted: pid 1"
    $r = & $scanTree $clean
    Check 'P15' 'DS3 finds nothing in a tree with sources, editor files, the normal outputs and .git' ($r[0] -eq 0) ($r[1].Trim() -replace '\s+', ' ')
    $mountLog = "08:18:29.794 loaded 0 whiteouts, 0 opaque markers from x`n08:18:29.797 mounted T:`n"
    $cases = [ordered]@{
        'the metadata folder of a union'       = @{ Dir = 'x\branches\upper\.unionfs' }
        'a delete-intent journal'              = @{ File = 'x\delete-intents.log' }
        'a whiteout marker'                    = @{ File = 'x\a.txt_HIDDEN~' }
        'an opaque marker'                     = @{ File = 'x\d_OPAQUE~' }
        'the marker file of a run folder'      = @{ File = 'x\.winunionfs-test-run' }
        'the marker file of a test place'      = @{ File = 'x\.winunionfs-test-place' }
        'the lock file of a test place'        = @{ File = 'x\.winunionfs-test-place.lock' }
        'the marker file of the DS1 work folder' = @{ File = 'x\.ds1-work' }
        'a state file of a test mount'         = @{ File = 'x\state\pid-4711.json' }
        'a mount log (tools\mount.ps1)'        = @{ File = 'x\state\winunionfs-20261204-081829-687.log' }
        'a mount log of a check script'        = @{ File = 'x\logs\CW1-0001.log' }
        'a mount log (its text'                = @{ File = 'x\any-name.log'; Text = $mountLog }
        'branch folders'                       = @{ Dir = 'x\lab\upper'; Dir2 = 'x\lab\lowerA' }
        'a folder that is a link'              = @{ Junction = 'x\mnt' }
        'the copy-up temp folder of a union'   = @{ Dir = 'x\branches\upper\.copyup_TMP~' }
        'a state file of a test mount (tools'  = @{ File = 'x\state\mount-args.json' }
    }
    $k = 0
    foreach ($what in $cases.Keys) {
        $k++
        $c = $cases[$what]
        $tree = Join-Path $Scratch "ds3\case$k"
        New-Item -ItemType Directory -Force (Join-Path $tree 'src') | Out-Null
        Set-Content -LiteralPath (Join-Path $tree 'src\main.rs') 'x'
        if ($c.Dir) { New-Item -ItemType Directory -Force (Join-Path $tree $c.Dir) | Out-Null }
        if ($c.Dir2) { New-Item -ItemType Directory -Force (Join-Path $tree $c.Dir2) | Out-Null }
        if ($c.File) {
            $p = Join-Path $tree $c.File
            New-Item -ItemType Directory -Force (Split-Path -Parent $p) | Out-Null
            Set-Content -LiteralPath $p -Value $(if ($c.Text) { $c.Text } else { '' }) -NoNewline
        }
        if ($c.Junction) {
            $target = Join-Path $Scratch "ds3\target$k"
            New-Item -ItemType Directory -Force $target, (Split-Path -Parent (Join-Path $tree $c.Junction)) | Out-Null
            New-Item -ItemType Junction -Path (Join-Path $tree $c.Junction) -Target $target | Out-Null
        }
        $r = & $scanTree $tree
        Check 'P15' "DS3 finds $what" ($r[0] -eq 1 -and $r[1].Contains($what)) ($r[1].Trim() -replace '\s+', ' ')
        if ($c.Junction) { [IO.Directory]::Delete((Join-Path $tree $c.Junction), $false) }   # the link only
    }
    # Only .work\mount is skipped (the state of a union mounted by hand), not the rest of .work:
    # a test place in .work (as with -AllowTestRootInRepo) and the old layout .work\runs must be found.
    foreach ($rel in '.work\tp\battery\branches\upper\.unionfs', '.work\runs\battery\branches\upper\.unionfs') {
        $k++
        $tree = Join-Path $Scratch "ds3\case$k"
        New-Item -ItemType Directory -Force (Join-Path $tree $rel), (Join-Path $tree '.work\mount') | Out-Null
        $r = & $scanTree $tree
        Check 'P15' "DS3 finds the metadata folder of a union below $(($rel -split '\\')[0..1] -join '\')" (
            $r[0] -eq 1 -and $r[1].Contains('the metadata folder of a union')) ($r[1].Trim() -replace '\s+', ' ')
    }
    # The reader's new names: a folder mount point that was gone at the end of the run, and a new
    # source file (no finding).
    $evTree = Join-Path $Scratch 'ds3\events'
    New-Item -ItemType Directory -Force (Join-Path $evTree 'src') | Out-Null
    $evOk = Join-Path $Scratch 'ds3\events-ok.txt'
    Set-Content -LiteralPath $evOk -Value ("20`t" + (Join-Path $evTree 'src\new.rs') + "`ngone`t" + (Join-Path $evTree '.work\docs\a.html'))
    $r = & $scanTree $evTree $evOk
    Check 'P15' 'DS3 finds nothing in new names of a source file and of the docs output' ($r[0] -eq 0) ($r[1].Trim() -replace '\s+', ' ')
    $evBad = Join-Path $Scratch 'ds3\events-bad.txt'
    Set-Content -LiteralPath $evBad -Value ("410`t" + (Join-Path $evTree 'x\mnt'))
    $r = & $scanTree $evTree $evBad
    Check 'P15' 'DS3 finds a folder mount point that only the change events saw' ($r[0] -eq 1 -and $r[1].Contains('a folder that is a link') -and $r[1].Contains('change event')) ($r[1].Trim() -replace '\s+', ' ')
    $evBranch = Join-Path $Scratch 'ds3\events-branch.txt'
    Set-Content -LiteralPath $evBranch -Value ("10`t" + (Join-Path $evTree 'gone\lab\upper') + "`n10`t" + (Join-Path $evTree 'gone\lab\lower1'))
    $r = & $scanTree $evTree $evBranch
    Check 'P15' 'DS3 finds branch folders that only the change events saw' ($r[0] -eq 1 -and $r[1].Contains('branch folders') -and $r[1].Contains('change event')) ($r[1].Trim() -replace '\s+', ' ')

    # ---- P16: the verdict of DS2 (disturb_checks.py verdict) on prepared records, no mount: a
    # reader that died, never started, made no walk; another check that failed or is older than
    # the run; no reader at all (then DS2 and DS3 are skipped).
    $vd = Join-Path $Scratch 'ds2'
    $vResults = Join-Path $vd 'results'
    New-Item -ItemType Directory -Force $vResults | Out-Null
    $now = (Get-Date).AddSeconds(-5).ToString('s')
    $good = @{ suite = 'x'; created = (Get-Date).ToString('s'); unexpected_failures = @() }
    foreach ($s in 'unit', 'battery') { $good | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $vResults "$s.json") }
    $vStats = Join-Path $vd 'stats.json'
    $vDs1 = Join-Path $vd 'ds1.json'
    @{ checks = @(@{ id = 'DS1'; title = 't'; status = 'PASS'; detail = ''; function = 'ds1_merged_folder_renames_while_the_repository_is_read' }) } |
        ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $vDs1
    $vEvents = Join-Path $vd 'new-names.txt'
    $verdict = {
        param([hashtable]$Change, [int]$Walks = 2, [string]$Tree = $clean, [string]$Ds1Status = 'PASS', [string]$Bad = '',
            [hashtable]$Stats = @{}, [string]$Events = 'ok', [hashtable]$Settings2 = @{})
        $e = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0
        $probe = Join-Path $Tree '.work\results\reader-probe-1-1.txt'
        $rec = [ordered]@{ reader = $true; why_off = ''; started = $true; pid = 1234; seen_before_first_mount_suite = $true
            first_mount_suite = 'battery'; first_mount_suite_at = $e - 95; alive_after_last_suite = $true; last_suite = 'disturb'
            run_started = $now; suites = @('unit', 'battery', 'disturb'); stats = $vStats; events = $vEvents; started_at = $e - 100
            stopped_at = $e; root = $Tree; probe_path = $probe; probe_at = $e - 3; probe_seen = $true }
        foreach ($key in $Change.Keys) { $rec[$key] = $Change[$key] }
        $settings = [ordered]@{ roots = @($Tree); skip = @('.git', '.venv', 'target'); mode = 'both'; hold_ms = 20.0; threads = 4
            watch_new_only = $true; follow_mounts = $false }
        $st = [ordered]@{ pid = 1234; seconds = 99; walks = $Walks; folders = 5; files = 7; failed_opens = 0; change_events = 3
            new_names = 3; started_at = $e - 99; updated_at = $e - 1; last_walk_at = $e - 10; walk_folder_at = $e - 2
            walk_file_at = $e - 2; watch_queued_at = $e - 5; watch_taken_at = $e - 2; last_event_at = $e - 2
            last_walk_listed = 100000; last_walk_opened = 99990; last_walk_failed = 10; settings = $settings; dead_threads = @() }
        foreach ($key in $Stats.Keys) { $st[$key] = $Stats[$key] }
        foreach ($key in $Settings2.Keys) { $st.settings[$key] = $Settings2[$key] }
        $st | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $vStats
        Remove-Item -LiteralPath $vEvents -ErrorAction SilentlyContinue
        if ($Events -in 'ok', 'noprobe') {
            $lines = "20`t" + (Join-Path $Tree 'src\a.rs') + "`n20`t" + (Join-Path $Tree 'src\b.rs')
            if ($Events -eq 'ok') { $lines += "`n20`t$probe" }
            Set-Content -LiteralPath $vEvents -Value $lines
        }
        $d1 = Get-Content -LiteralPath $vDs1 -Raw | ConvertFrom-Json
        $d1.checks[0].status = $Ds1Status
        $d1 | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $vDs1
        $bf = Join-Path $vResults 'battery.json'
        $b = $good.Clone()
        if ($Bad -eq 'failed') { $b.unexpected_failures = @('W6') }
        if ($Bad -eq 'old') { $b.created = (Get-Date).AddHours(-1).ToString('s') }
        $b | ConvertTo-Json | Set-Content -LiteralPath $bf
        if ($Bad -eq 'missing') { Remove-Item -LiteralPath $bf }
        $recFile = Join-Path $vd 'record.json'
        $rec | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $recFile
        $out = Join-Path $vd 'out.json'
        Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue
        $null = & $Python -I -X utf8 $ds1 verdict --record $recFile --repo $Tree --results $vResults --ds1 $vDs1 --json $out 2>&1
        $st = @{}
        if (Test-Path -LiteralPath $out) { foreach ($c in (Get-Content -LiteralPath $out -Raw | ConvertFrom-Json).checks) { $st[$c.id] = "$($c.status): $($c.detail)" } }
        return $st
    }
    $v = & $verdict @{}
    Check 'P16' 'DS2 and DS3 pass when the reader ran the whole run and all checks passed' ("$($v.DS2)".StartsWith('PASS') -and "$($v.DS3)".StartsWith('PASS')) "DS2 $($v.DS2) | DS3 $($v.DS3)"
    $v = & $verdict @{ alive_after_last_suite = $false }
    Check 'P16' 'DS2 fails when the reader did not run any more after the last suite' ("$($v.DS2)" -match '^FAIL: .*did not run any more') "$($v.DS2)"
    $v = & $verdict @{ started = $false; start_error = 'test' }
    Check 'P16' 'DS2 fails when the reader never started' ("$($v.DS2)" -match '^FAIL: .*did not start') "$($v.DS2)"
    $v = & $verdict @{} -Walks 0
    Check 'P16' 'DS2 fails when the reader made no full walk' ("$($v.DS2)" -match '^FAIL: .*no full walk') "$($v.DS2)"
    $v = & $verdict @{} -Bad 'failed'
    Check 'P16' 'DS2 fails when another check of the run failed' ("$($v.DS2)" -match '^FAIL: .*suite battery failed: W6') "$($v.DS2)"
    $v = & $verdict @{} -Bad 'old'
    Check 'P16' 'DS2 fails when a result file is older than the run' ("$($v.DS2)" -match '^FAIL: .*older than this run') "$($v.DS2)"
    $v = & $verdict @{} -Bad 'missing'
    Check 'P16' 'DS2 fails when a suite of the run has no result file' ("$($v.DS2)" -match '^FAIL: .*suite battery has no result file') "$($v.DS2)"
    $v = & $verdict @{ seen_before_first_mount_suite = $false }
    Check 'P16' 'DS2 fails when the reader was not seen running when the first mount suite started' ("$($v.DS2)" -match '^FAIL: .*not seen running when the first mount suite') "$($v.DS2)"
    $e0 = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0
    # a reader started late (its own statistics give the start time), with a record that says it ran
    $v = & $verdict @{ started_at = $e0 - 60 } -Stats @{ started_at = $e0 - 59 }
    Check 'P16' 'DS2 fails when the reader started after the first mount suite' ("$($v.DS2)" -match '^FAIL: .*reader started \d+ s after the first mount suite') "$($v.DS2)"
    $v = & $verdict @{} -Stats @{ pid = 9999 }
    Check 'P16' 'DS2 fails when the statistics name another PID than the reader of the run' ("$($v.DS2)" -match '^FAIL: .*statistics name the PID 9999') "$($v.DS2)"
    $v = & $verdict @{} -Stats @{ started_at = $e0 - 3700 }
    Check 'P16' 'DS2 fails when the statistics are of a reader that started before this run started it' ("$($v.DS2)" -match '^FAIL: .*not of this reader') "$($v.DS2)"
    $v = & $verdict @{ stopped_at = 0 }
    Check 'P16' 'DS2 fails when the record has no time of the look after the last suite' ("$($v.DS2)" -match '^FAIL: .*no time of the look') "$($v.DS2)"
    $v = & $verdict @{} -Settings2 @{ roots = @((Join-Path $clean '.work')) }
    Check 'P16' 'DS2 fails when the reader read a sub-folder of the repository' ("$($v.DS2)" -match '^FAIL: .*the reader read .*not the repository folder') "$($v.DS2)"
    $v = & $verdict @{} -Settings2 @{ skip = @('.git', '.venv', 'target', 'crates') }
    Check 'P16' 'DS2 fails when the reader skipped more folders than DS1' ("$($v.DS2)" -match '^FAIL: .*ran with skip') "$($v.DS2)"
    $v = & $verdict @{} -Settings2 @{ watch_new_only = $false; hold_ms = 5.0 }
    Check 'P16' 'DS2 fails when the reader ran with other settings than DS1' ("$($v.DS2)" -match '^FAIL: .*ran with hold_ms .*ran with watch_new_only') "$($v.DS2)"
    $v = & $verdict @{} -Stats @{ last_walk_listed = 100000; last_walk_opened = 11000; last_walk_failed = 0 }
    Check 'P16' 'DS2 fails when the holders did not open each name that the last full walk listed' ("$($v.DS2)" -match '^FAIL: .*does not open what it lists') "$($v.DS2)"
    $v = & $verdict @{} -Stats @{ last_walk_listed = 3; last_walk_opened = 3; last_walk_failed = 0 }
    Check 'P16' 'DS2 fails when the last full walk listed far fewer names than the tree has' ("$($v.DS2)" -match '^FAIL: .*did not read the whole tree') "$($v.DS2)"
    $v = & $verdict @{} -Events 'noprobe' -Stats @{ new_names = 2 }
    Check 'P16' 'DS2 fails when the change events do not have the probe file of the end of the run' ("$($v.DS2)" -match '^FAIL: .*do not have the probe file') "$($v.DS2)"
    $v = & $verdict @{} -Stats @{ last_event_at = $e0 - 50 }
    Check 'P16' 'DS2 fails when the last change events are older than the probe' ("$($v.DS2)" -match '^FAIL: .*last batch of change events is not from the probe') "$($v.DS2)"
    $v = & $verdict @{} -Stats @{ watch_taken_at = $e0 - 10 }
    Check 'P16' 'DS2 fails when no holder took a new name after the probe' ("$($v.DS2)" -match '^FAIL: .*took a new name of a change event after the probe') "$($v.DS2)"
    $v = & $verdict @{ probe_path = ''; probe_at = 0 }
    Check 'P16' 'DS2 fails when the run made no probe file' ("$($v.DS2)" -match '^FAIL: .*made no probe file') "$($v.DS2)"
    $v = & $verdict @{ suites = @() }
    Check 'P16' 'DS2 fails when the record lists no suites' ("$($v.DS2)" -match '^FAIL: .*the record lists the suites') "$($v.DS2)"
    $v = & $verdict @{} -Ds1Status 'FAIL'
    Check 'P16' 'DS2 fails when DS1 failed' ("$($v.DS2)" -match '^FAIL: .*DS1 did not pass') "$($v.DS2)"
    $v = & $verdict @{} -Tree (Join-Path $Scratch 'ds3\case1')
    Check 'P16' 'DS3 fails on a tree with a union folder, and DS2 with it' ("$($v.DS3)" -match '^FAIL: ' -and "$($v.DS2)" -match '^FAIL: .*DS3 did not pass') "DS3 $($v.DS3) | DS2 $($v.DS2)"
    # the reader looked alive, but its own statistics show that it did not read the repository
    $v = & $verdict @{} -Stats @{ folders = 0; files = 0; failed_opens = 4113078 }
    Check 'P16' 'DS2 fails when the reader opened nothing (a wrong folder)' ("$($v.DS2)" -match '^FAIL: .*opened no folder') "$($v.DS2)"
    $v = & $verdict @{} -Stats @{ failed_opens = 100 }
    Check 'P16' 'DS2 fails when most opens of the reader failed' ("$($v.DS2)" -match '^FAIL: .*failed to open 100') "$($v.DS2)"
    $v = & $verdict @{} -Stats @{ change_events = 0 }
    Check 'P16' 'DS2 fails when the reader saw no change event' ("$($v.DS2)" -match '^FAIL: .*saw no change') "$($v.DS2)"
    $v = & $verdict @{} -Stats @{ dead_threads = @('walker') }
    Check 'P16' 'DS2 fails when a thread of the reader had ended' ("$($v.DS2)" -match '^FAIL: .*threads of the reader had ended: walker') "$($v.DS2)"
    $e0 = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0
    $v = & $verdict @{} -Stats @{ updated_at = $e0 - 40 }
    Check 'P16' 'DS2 fails when the last statistics are older than the end of the run' ("$($v.DS2)" -match '^FAIL: .*last statistics were written') "$($v.DS2)"
    $v = & $verdict @{} -Stats @{ started_at = $e0 - 300; last_walk_at = $e0 - 200 }
    Check 'P16' 'DS2 fails when the last full walk ended long before the end of the run' ("$($v.DS2)" -match '^FAIL: .*last full walk ended') "$($v.DS2)"
    # the walk and the statistics went on, but the holders stopped opening
    $v = & $verdict @{} -Stats @{ walk_file_at = $e0 - 60 }
    Check 'P16' 'DS2 fails when the walk stopped opening files long before the end of the run' ("$($v.DS2)" -match '^FAIL: .*opened its last file') "$($v.DS2)"
    $v = & $verdict @{} -Stats @{ walk_folder_at = $e0 - 60 }
    Check 'P16' 'DS2 fails when the walk stopped opening folders long before the end of the run' ("$($v.DS2)" -match '^FAIL: .*opened its last folder') "$($v.DS2)"
    $v = & $verdict @{} -Stats @{ walk_file_at = 0 }
    Check 'P16' 'DS2 fails when the walk opened no file' ("$($v.DS2)" -match '^FAIL: .*walk opened no file') "$($v.DS2)"
    $v = & $verdict @{} -Stats @{ watch_queued_at = $e0 - 5; watch_taken_at = $e0 - 60 }
    Check 'P16' 'DS2 fails when new names of change events were no longer taken for opening' ("$($v.DS2)" -match '^FAIL: .*stopped opening new names') "$($v.DS2)"
    $v = & $verdict @{} -Events 'missing'
    Check 'P16' 'DS3 fails when the change events of the reader are missing' ("$($v.DS3)" -match '^FAIL: .*change events are missing') "$($v.DS3)"
    $v = & $verdict @{} -Stats @{ new_names = 5 }
    Check 'P16' 'DS3 fails when the events file has fewer lines than new names' ("$($v.DS3)" -match '^FAIL: .*3 lines, but the reader counted 5') "$($v.DS3)"
    $v = & $verdict @{ reader = $false; why_off = 'this run used -NoReader: without the reader it does not prove ISSUE-29' }
    Check 'P16' 'without the reader DS2 and DS3 are skipped and say that the run does not prove ISSUE-29' (
        "$($v.DS2)" -match '^SKIP: .*does not prove ISSUE-29' -and "$($v.DS3)" -match '^SKIP: ') "DS2 $($v.DS2) | DS3 $($v.DS3)"

    # ---- P17: disturb.py itself (the reader of DS2 and DS3): short runs on scratch trees, no mount.
    $dp = Join-Path $RepoRoot 'tests\system\disturb.py'
    $rt = Join-Path $Scratch 'reader'
    New-Item -ItemType Directory -Force $rt | Out-Null
    $pyExe = (Get-Command $Python).Source
    $startReader = {
        param([string[]]$A)
        $p = Start-Process -FilePath $pyExe -ArgumentList (@('-I', '-X', 'utf8', "`"$dp`"") + $A) -PassThru -WindowStyle Hidden
        $null = $p.Handle   # keeps the exit code readable
        return $p
    }
    $readStats = { param([string]$F) try { return (Get-Content -LiteralPath $F -Raw -ErrorAction Stop | ConvertFrom-Json) } catch { return $null } }
    $waitStats = {
        param([string]$F, [scriptblock]$Ok)
        for ($i = 0; $i -lt 100; $i++) { $d = & $readStats $F; if ($d -and (& $Ok $d)) { return $d }; Start-Sleep -Milliseconds 100 }
        return $null
    }
    # (a) a folder that does not exist: no walk counts, the thread of the change notification ends,
    # and the reader ends itself with exit code 3 (a reader that does not read must not look alive)
    $sa = Join-Path $rt 'a.json'
    $pa = & $startReader @("`"$(Join-Path $rt 'missing')`"", '--seconds', '30', '--stats', "`"$sa`"")
    $endedA = $pa.WaitForExit(15000)
    if (-not $endedA) { Stop-Process -Id $pa.Id -Force -ErrorAction SilentlyContinue }
    $docA = & $readStats $sa
    Check 'P17' 'the reader on a missing folder counts no walk, names its ended thread and ends itself with exit code 3' (
        $endedA -and $pa.ExitCode -eq 3 -and $docA -and $docA.walks -eq 0 -and "$($docA.dead_threads)" -match 'watcher') (
        "ended $endedA, exit code $(if ($endedA) { $pa.ExitCode }), walks $($docA.walks), ended threads $($docA.dead_threads)")
    # (b) --skip also holds for change events: new files below target are written to the events
    # file but not opened (this test holds them open without sharing, so an open would fail)
    $tb = Join-Path $rt 'tb'
    New-Item -ItemType Directory -Force (Join-Path $tb 'target'), (Join-Path $tb 'src') | Out-Null
    $sb = Join-Path $rt 'b.json'
    $eb = Join-Path $rt 'b-events.txt'
    $pb = & $startReader @("`"$tb`"", '--mode', 'watch', '--skip', 'target', '--seconds', '30', '--stats', "`"$sb`"", '--events', "`"$eb`"")
    $null = & $waitStats $sb { param($d) $d.pid }
    Start-Sleep -Milliseconds 500
    $held = @(foreach ($i in 1..5) { $h = [IO.File]::Open((Join-Path $tb "target\o$i.bin"), 'CreateNew', 'ReadWrite', 'None'); $h.WriteByte(1); $h.Flush(); $h })
    foreach ($i in 1..3) { Set-Content -LiteralPath (Join-Path $tb "src\n$i.rs") 'x' }
    $docB = & $waitStats $sb { param($d) $d.files -ge 1 }
    Start-Sleep -Milliseconds 1500
    $docB = & $readStats $sb
    foreach ($h in $held) { $h.Dispose() }
    Stop-Process -Id $pb.Id -Force -ErrorAction SilentlyContinue
    $evB = @(Get-Content -LiteralPath $eb -ErrorAction SilentlyContinue | Where-Object { $_ -like '*\target\o*.bin' })
    Check 'P17' 'a change event below a --skip folder is written to the events file but not opened' (
        $docB -and $docB.failed_opens -eq 0 -and $docB.files -ge 1 -and $evB.Count -ge 5) (
        "failed opens $($docB.failed_opens) (an open of a held file below target), files opened $($docB.files), events below target $($evB.Count)")
    Check 'P17' 'the reader records the times of the last new name queued for opening and taken by a holder' (
        $docB -and $docB.watch_queued_at -gt 0 -and $docB.watch_taken_at -gt 0) "queued at $($docB.watch_queued_at), taken at $($docB.watch_taken_at)"
    # (c) --watch-new-only: a change of a file that the walk has listed is not queued for opening
    # (a new name is, see (b)); the walk records the times of its last folder and file opens
    $tc = Join-Path $rt 'tc'
    New-Item -ItemType Directory -Force (Join-Path $tc 'src') | Out-Null
    Set-Content -LiteralPath (Join-Path $tc 'src\known.rs') 'x'
    $sc = Join-Path $rt 'c.json'
    $pc = & $startReader @("`"$tc`"", '--mode', 'both', '--watch-new-only', '--seconds', '30', '--stats', "`"$sc`"")
    $null = & $waitStats $sc { param($d) $d.walks -ge 1 }
    foreach ($i in 1..3) { Add-Content -LiteralPath (Join-Path $tc 'src\known.rs') "y$i"; Start-Sleep -Milliseconds 100 }
    Start-Sleep -Milliseconds 1500
    $docC1 = & $readStats $sc
    Stop-Process -Id $pc.Id -Force -ErrorAction SilentlyContinue
    Check 'P17' 'with --watch-new-only a change of a file that the walk listed is not queued for opening' (
        $docC1 -and $docC1.change_events -ge 1 -and $docC1.watch_queued_at -eq 0) "change events $($docC1.change_events), queued at $($docC1.watch_queued_at)"
    Check 'P17' 'the reader records the times of the last folder and file that its walk opened' (
        $docC1 -and $docC1.walk_folder_at -gt 0 -and $docC1.walk_file_at -gt 0) "walk folder at $($docC1.walk_folder_at), walk file at $($docC1.walk_file_at)"
    # the counts of the last full walk (tc has src and src\known.rs: 2 names) and the settings
    $setC = $docC1.settings
    Check 'P17' 'the reader records the counts of its last full walk and its settings' (
        $docC1 -and $docC1.last_walk_listed -eq 2 -and $docC1.last_walk_opened -eq 2 -and $docC1.last_walk_failed -eq 0 -and
        @($setC.roots).Count -eq 1 -and "$(@($setC.roots)[0])" -ieq $tc -and (@($setC.skip) -join ',') -eq '' -and $setC.mode -eq 'both' -and
        $setC.watch_new_only -eq $true -and $docC1.last_event_at -gt 0) (
        "listed $($docC1.last_walk_listed), opened $($docC1.last_walk_opened), failed $($docC1.last_walk_failed), roots $($setC.roots), mode $($setC.mode), last event at $($docC1.last_event_at)")
    # (d) a new folder that becomes a link a moment later (as WinFsp makes the folder of a folder
    # mount point): the events file gets a first line without and a second line with the link bit;
    # (e) a rename inside the tree: the events file gets a line for the new name
    if (-not ('WufsSelftest.Junction' -as [type])) {
        Add-Type -Language CSharp -TypeDefinition @'
using System; using System.Runtime.InteropServices; using System.Text;
namespace WufsSelftest {
public static class Junction {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string n, uint a, uint s, IntPtr sa, uint c, uint f, IntPtr t);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(IntPtr h, uint code, byte[] inb, int inlen, IntPtr outb, int outlen, out int ret, IntPtr ov);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    // Turns the existing empty folder into a junction to target (FSCTL_SET_REPARSE_POINT). 0 or a Windows error.
    public static int SetInPlace(string folder, string target) {
        byte[] sub = Encoding.Unicode.GetBytes(@"\??\" + target), prn = Encoding.Unicode.GetBytes(target);
        int dataLen = 8 + sub.Length + 2 + prn.Length + 2;
        byte[] buf = new byte[8 + dataLen];
        BitConverter.GetBytes(0xA0000003u).CopyTo(buf, 0);
        BitConverter.GetBytes((ushort)dataLen).CopyTo(buf, 4);
        BitConverter.GetBytes((ushort)sub.Length).CopyTo(buf, 10);
        BitConverter.GetBytes((ushort)(sub.Length + 2)).CopyTo(buf, 12);
        BitConverter.GetBytes((ushort)prn.Length).CopyTo(buf, 14);
        sub.CopyTo(buf, 16);
        prn.CopyTo(buf, 16 + sub.Length + 2);
        IntPtr h = CreateFileW(folder, 0x40000000, 7, IntPtr.Zero, 3, 0x02000000 | 0x00200000, IntPtr.Zero);
        if (h == new IntPtr(-1)) return Marshal.GetLastWin32Error();
        int ret;
        bool ok = DeviceIoControl(h, 0x900A4, buf, buf.Length, IntPtr.Zero, 0, out ret, IntPtr.Zero);
        int err = ok ? 0 : Marshal.GetLastWin32Error();
        CloseHandle(h);
        return err;
    }
}
}
'@
    }
    $td = Join-Path $rt 'td'
    New-Item -ItemType Directory -Force (Join-Path $td 'x'), (Join-Path $td 'src'), (Join-Path $rt 'td-target') | Out-Null
    Set-Content -LiteralPath (Join-Path $td 'src\old.txt') 'x'
    $sd = Join-Path $rt 'd.json'
    $ed = Join-Path $rt 'd-events.txt'
    $pd = & $startReader @("`"$td`"", '--mode', 'watch', '--seconds', '30', '--stats', "`"$sd`"", '--events', "`"$ed`"")
    $null = & $waitStats $sd { param($d) $d.pid }
    Start-Sleep -Milliseconds 500
    $mnt = Join-Path $td 'x\mnt'
    New-Item -ItemType Directory -Path $mnt | Out-Null
    Start-Sleep -Milliseconds 600
    $jerr = [WufsSelftest.Junction]::SetInPlace($mnt, (Join-Path $rt 'td-target'))
    Rename-Item -LiteralPath (Join-Path $td 'src\old.txt') -NewName 'renamed.txt'
    Start-Sleep -Milliseconds 3000
    Stop-Process -Id $pd.Id -Force -ErrorAction SilentlyContinue
    $evD = @(Get-Content -LiteralPath $ed -ErrorAction SilentlyContinue)
    $mntLines = @($evD | Where-Object { $_.EndsWith("`t$mnt") -and -not $_.StartsWith('gone') } | ForEach-Object { [Convert]::ToInt32(($_ -split "`t")[0], 16) })
    $isLink = [bool]((Get-Item -LiteralPath $mnt -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)
    Check 'P17' 'a new folder that becomes a link a moment later gets a second events line with the link bit' (
        $jerr -eq 0 -and $isLink -and $mntLines.Count -ge 2 -and -not ($mntLines[0] -band 0x400) -and ($mntLines[-1] -band 0x400)) (
        "junction error $jerr, link $isLink, lines for the folder: $(($mntLines | ForEach-Object { '{0:x}' -f $_ }) -join ', ')")
    Check 'P17' 'a rename inside the tree gets an events line for the new name' (
        @($evD | Where-Object { $_.EndsWith("`t$(Join-Path $td 'src\renamed.txt')") }).Count -ge 1) "$($evD.Count) lines"
    if ($isLink) { [IO.Directory]::Delete($mnt, $false) }

    # ---- P18: Start-Reader and Stop-Reader of tools\common.ps1 (the reader of tools\test.ps1).
    $Reader = New-ReaderRecord 'test'
    $rr = Join-Path $Scratch 'reader-run1'
    New-Item -ItemType Directory -Force $rr | Out-Null
    Start-Reader $rr 'battery' $tc
    $rpid = $Reader.pid
    Check 'P18' 'Start-Reader starts the reader and records its PID' ($Reader.started -and $rpid -gt 0 -and [bool](Get-Process -Id $rpid -ErrorAction SilentlyContinue)) "PID $rpid, start error '$($Reader.start_error)'"
    $cmd = "$((Get-CimInstance Win32_Process -Filter "ProcessId=$rpid" -ErrorAction SilentlyContinue).CommandLine)"
    Check 'P18' 'Start-Reader gives the reader the settings of DS1, its root and --parent-pid of this process' (
        $cmd -match "--parent-pid $PID(\s|$)" -and $cmd -match '--watch-new-only' -and $cmd -match '--skip \.git,\.venv,target\s' -and
        $cmd -match '--mode both' -and $cmd -match '--hold-ms 20 ' -and $cmd.Contains("`"$tc`"")) $cmd
    Set-ReaderFirstMountSuite 'battery'
    Check 'P18' 'Set-ReaderFirstMountSuite records the time and that the reader ran then' (
        $Reader.seen_before_first_mount_suite -and $Reader.first_mount_suite_at -gt $Reader.started_at) "seen $($Reader.seen_before_first_mount_suite), at $($Reader.first_mount_suite_at)"
    Start-Sleep -Milliseconds 500
    Invoke-ReaderProbe
    Check 'P18' 'Invoke-ReaderProbe makes a new file that the reader reports and opens, then removes it' (
        $Reader.probe_seen -and $Reader.probe_at -gt 0 -and $Reader.probe_path.StartsWith((Join-Path $tc '.work\results')) -and
        -not (Test-Path -LiteralPath $Reader.probe_path)) "seen $($Reader.probe_seen), $($Reader.probe_path)"
    Stop-Reader 'disturb'
    Check 'P18' 'Stop-Reader finds a running reader alive and ends it by its PID' (
        $Reader.alive_after_last_suite -and $Reader.stopped_at -gt 0 -and -not (Get-Process -Id $rpid -ErrorAction SilentlyContinue)) "$($Reader.ended)"
    $Reader = New-ReaderRecord 'test'
    $rr = Join-Path $Scratch 'reader-run2'
    New-Item -ItemType Directory -Force $rr | Out-Null
    Start-Reader $rr 'battery' $tc
    if ($Reader.pid) { Stop-Process -Id $Reader.pid -Force -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 500 }
    Set-ReaderFirstMountSuite 'battery'
    Check 'P18' 'Set-ReaderFirstMountSuite records a reader that does not run then as not seen' (
        -not $Reader.seen_before_first_mount_suite -and $Reader.first_mount_suite_at -gt 0) "seen $($Reader.seen_before_first_mount_suite)"
    Invoke-ReaderProbe
    Check 'P18' 'Invoke-ReaderProbe makes no probe for a reader that does not run' (-not $Reader.probe_seen -and -not $Reader.probe_path) "$($Reader.probe_path)"
    Stop-Reader 'disturb'
    Check 'P18' 'Stop-Reader records a reader that was ended during the run as not running' (
        $Reader.started -and -not $Reader.alive_after_last_suite -and $Reader.ended -match 'did not run any more') "$($Reader.ended)"
    $Reader = New-ReaderRecord 'test'
    $rr = Join-Path $Scratch 'reader-run3'
    New-Item -ItemType Directory -Force $rr | Out-Null
    Start-Reader $rr 'battery' $tc
    $rpid = $Reader.pid
    $Reader.start_ticks = 1   # as if the PID now belonged to another process
    Stop-Reader 'disturb'
    $still = [bool]($rpid -and (Get-Process -Id $rpid -ErrorAction SilentlyContinue))
    if ($still) { Stop-Process -Id $rpid -Force -ErrorAction SilentlyContinue }
    Check 'P18' 'Stop-Reader leaves a process with another start time alone and does not count it as the reader' (
        $rpid -and -not $Reader.alive_after_last_suite -and $still) "alive $($Reader.alive_after_last_suite), the process still ran: $still"
}
catch { Check 'ERR' "the self-test stopped: $($_.Exception.Message)" $false }
finally {
    # The scratch folder: its links go first, as links only (never through them).
    Remove-ScratchTree $Scratch
}

if ($failures.Count) {
    Write-Host "SELFTEST FAILED: $($failures.Count) of $count checks ($($failures -join '; '))"
    exit 1
}
Write-Host "SELFTEST PASSED: $count checks"
exit 0

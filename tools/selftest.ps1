# selftest.ps1 - checks of the test scripts themselves (no build; about 30 s).
#
# Usage:
#   pwsh -NoProfile -File tools\selftest.ps1 [-Drive T]
#
# What it checks (OPEN-29, the review of it and the re-check of 2026-12-04):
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
#
# The scratch folder is <temp folder>\winunionfs-selftest-<pid>; it is removed at the end. A
# scratch folder of an earlier self-test that was killed (its PID does not run pwsh any more) is
# removed at the start; links in it are removed as links, never followed. The self-test runs in a
# job object that ends its child processes when it is killed.
# -Drive is passed to disturb_checks.py and test.ps1; only P9 mounts on it.
#
# @relation(OPEN-29, scope=file)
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
    # so they would not show a missing rule; OPEN-29 re-check F4).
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
    # a run folder that is a junction to a folder that has a run marker (OPEN-29 re-check F5)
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

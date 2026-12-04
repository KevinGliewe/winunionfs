# selftest.ps1 - checks of the test scripts themselves (no build, no mount; about 10 s).
#
# Usage:
#   pwsh -NoProfile -File tools\selftest.ps1 [-Drive T]
#
# What it checks (OPEN-29 and the review of it):
#   P1  a test place of blanks only is refused (-TestRoot and WINUNIONFS_TEST_ROOT)
#   P2  places that test.ps1 must not use are refused: a drive root, the temp folder, the user
#       profile, a folder inside the repository, a folder above the repository, a too long path,
#       a folder that is not empty and has no place marker
#   P3  test.ps1 itself stops on such a place before it does anything, and the files of the user
#       in folders with a suite's name (rust, disturb) are still there
#   P4  in a place made by test.ps1, a run folder without its marker is not removed; one with the
#       marker is removed and made again
#   P5  a second lock on the same place is refused (one test run at a time)
#   P6  Test-InRepo sees the repository through the \\?\ form and the admin share of this
#       computer; a path through a junction counts as below the target of the junction (the
#       junction of the test points to a scratch folder, never to the repository)
#   P7  disturb_checks.py: when it is killed, its disturber (disturb.py) ends too (job object);
#       a --work folder that is not its own is not removed
#
# The scratch folder is <temp folder>\winunionfs-selftest-<pid>; it is removed at the end.
# -Drive is only passed to disturb_checks.py, which is killed before it mounts.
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
$Scratch = Join-Path $tempRoot "winunionfs-selftest-$PID"
$junction = Join-Path $Scratch 'junction'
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

    # ---- P5
    $lock = Lock-TestPlace $place
    try {
        Check 'P5' 'a second lock on the place is refused' ($null -ne (Get-Refusal { $l2 = Lock-TestPlace $place; $l2.Dispose() }))
    } finally { $lock.Dispose() }
    Check 'P5' 'the place can be locked again after the run' ($null -eq (Get-Refusal { $l3 = Lock-TestPlace $place; $l3.Dispose() }))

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
}
catch { Check 'ERR' "the self-test stopped: $($_.Exception.Message)" $false }
finally {
    if (Test-Path -LiteralPath $junction) { [IO.Directory]::Delete($junction, $false) }
    # The scratch folder: only when the junction is gone (Remove-Item must not go through a junction).
    if ($Scratch -and $Scratch.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path -Leaf $Scratch) -like 'winunionfs-selftest-*' -and -not (Test-Path -LiteralPath $junction)) {
        Remove-Item -LiteralPath $Scratch -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($failures.Count) {
    Write-Host "SELFTEST FAILED: $($failures.Count) of $count checks ($($failures -join '; '))"
    exit 1
}
Write-Host "SELFTEST PASSED: $count checks"
exit 0

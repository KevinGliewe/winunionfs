# unmount.ps1 - unmounts and stops what tools\mount.ps1 started.
#
# Usage:
#   pwsh -NoProfile -File tools\unmount.ps1                      everything in <repo>\.work\mount
#   pwsh -NoProfile -File tools\unmount.ps1 -StateDir <dir>      everything that mount.ps1 recorded there
#   pwsh -NoProfile -File tools\unmount.ps1 -ProcessId 1234      only that process (it must be recorded)
#
# It stops only processes that mount.ps1 recorded, and only when the process still runs the
# recorded exe (compared as final paths: 8.3 names and links are resolved) and has the recorded
# start time. A reused PID (another start time) is left alone and its record is removed. A
# process that may be ours but cannot be proven ours (a record without a start time) is left
# alone too; its record stays, the script prints how to stop it, and the exit code is 1. First
# it asks the process to stop (winunionfs --stop PID: the process unmounts and exits). If that
# does not work within 10 s, it ends the process. Running it twice is harmless.
param(
    [string]$StateDir = '',
    [int]$ProcessId = 0
)

. (Join-Path $PSScriptRoot 'common.ps1')
$ErrorActionPreference = 'Continue'

if (-not $StateDir) { $StateDir = Join-Path $RepoRoot '.work\mount' }
if (-not (Test-Path -LiteralPath $StateDir)) { Write-Host 'nothing to unmount'; exit 0 }

$files = @(Get-ChildItem -LiteralPath $StateDir -Filter 'pid-*.json' -File)
if ($ProcessId) { $files = @($files | Where-Object { $_.Name -eq "pid-$ProcessId.json" }) }
if ($files.Count -eq 0) { Write-Host 'nothing to unmount'; exit 0 }

$failed = 0
foreach ($f in $files) {
    $rec = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
    $procId = [int]$rec.Pid
    $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if (-not $p) {
        Write-Host "pid $procId is not running any more"
        Remove-Item -LiteralPath $f.FullName -Force
        continue
    }
    $path = ''
    try { $path = $p.Path } catch { }
    # The exe paths are compared as final paths (long names, junctions resolved): mount.ps1 can
    # have started the exe through an 8.3 name or a link, and Windows then reports that spelling.
    $final = if ($path) { Resolve-FinalPath $path } else { '' }
    $sameExe = $final -and ($final -ieq (Resolve-FinalPath $rec.Exe)) -and ((Split-Path -Leaf $final) -like 'winunionfs*.exe')
    # The same PID and the same exe are not enough: after a reboot or a killed run another union
    # of the same exe can have this PID. Only the process with the recorded start time is ours.
    $ticks = [long]0
    try { $ticks = $p.StartTime.ToUniversalTime().Ticks } catch { }
    $recTicks = [long]0
    if ($rec.PSObject.Properties['StartTicks']) { $recTicks = [long]$rec.StartTicks }
    if (-not ($sameExe -and $recTicks -and $ticks -eq $recTicks)) {
        if ($recTicks -and $ticks -and $ticks -ne $recTicks) {
            # the recorded process has ended; another process has its PID now
            Write-Host "pid $procId is another process now (it started at another time than the recorded one): left alone, record removed"
            Remove-Item -LiteralPath $f.FullName -Force
            continue
        }
        # Not sure that it is ours (an older record without a start time, or another exe at the
        # same start time): the record stays, and the run fails, so that nothing is forgotten.
        $why = if (-not $recTicks) { 'the record has no start time' } else { "it runs '$path', not $($rec.Exe)" }
        Write-Host "pid $procId is left alone: $why. If it is a union that you started, stop it with: `"$path`" --stop $procId, then delete $($f.FullName)"
        $failed++
        continue
    }
    # Run the exe of the running process (checked above to be the recorded one), so that only a
    # winunionfs exe that this record started gets the --stop request.
    & $path --stop $procId
    $p.Refresh()
    if (-not $p.HasExited) { $null = $p.WaitForExit(10000) }
    if (-not $p.HasExited) {
        Write-Host "pid $procId did not stop, ending it"
        Stop-Process -Id $procId -Force
        $null = $p.WaitForExit(10000)
    }
    if ($p.HasExited) {
        $where = (@($rec.Drive, $rec.Folder) | Where-Object { $_ }) -join ' and '
        Write-Host "stopped pid $procId ($where)"
        Remove-Item -LiteralPath $f.FullName -Force
    } else {
        Write-Host "pid $procId is still running"
        $failed++
    }
}
exit ([int]($failed -gt 0))

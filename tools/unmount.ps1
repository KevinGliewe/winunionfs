# unmount.ps1 - unmounts and stops what tools\mount.ps1 started.
#
# Usage:
#   pwsh -NoProfile -File tools\unmount.ps1                      everything in <repo>\.work\mount
#   pwsh -NoProfile -File tools\unmount.ps1 -StateDir <dir>      everything that mount.ps1 recorded there
#   pwsh -NoProfile -File tools\unmount.ps1 -ProcessId 1234      only that process (it must be recorded)
#
# It stops only processes that mount.ps1 recorded, and only when the process still runs the
# recorded exe (so a reused PID is left alone). First it asks the process to stop
# (winunionfs --stop PID: the process unmounts and exits). If that does not work within 10 s, it
# ends the process. Running it twice is harmless.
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
    if (-not $path -or ((Resolve-Path -LiteralPath $path).Path -ine $rec.Exe)) {
        Write-Host "pid $procId runs '$path', not $($rec.Exe): left alone"
        Remove-Item -LiteralPath $f.FullName -Force
        continue
    }
    & $rec.Exe --stop $procId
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

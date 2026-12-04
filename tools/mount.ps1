# mount.ps1 - starts winunionfs.exe and mounts a union for a manual trial or a test run.
#
# Usage:
#   pwsh -NoProfile -File tools\mount.ps1 -Drive T -Upper D:\u -Lower D:\a,D:\b
#   pwsh -NoProfile -File tools\mount.ps1 -Folder D:\mnt\u -Lower D:\a,D:\b          (read-only union)
#   pwsh -NoProfile -File tools\mount.ps1 -Drive T -Folder D:\mnt\u -Upper D:\u -Lower D:\a -Extra '--verbose'
#
#   -Drive     drive letter, for example T or T: (must be free)
#   -Folder    folder mount point; the folder must NOT exist (WinFsp creates it), its parent must
#   -Upper     the writable branch (optional; without it the union is read-only)
#   -Lower     one or more read-only branches, highest priority first, separated by commas
#   -StateDir  where the PID file, the saved arguments and the log go (default <repo>\.work\mount)
#   -Exe       the program (default target\release\winunionfs.exe; built when it is missing)
#   -Extra     more winunionfs options, separated by commas, for example --threads,4
#
# The script returns when the union is usable. tools\unmount.ps1 -StateDir <same> stops it.
# Note: a drive that a non-elevated process mounts is visible only in the same logon session.
param(
    [string]$Drive = '',
    [string]$Folder = '',
    [string]$Upper = '',
    [Parameter(Mandatory = $true)][string[]]$Lower,
    [string]$StateDir = '',
    [string]$Exe = '',
    [string[]]$Extra = @(),
    [int]$TimeoutSeconds = 30
)

. (Join-Path $PSScriptRoot 'common.ps1')

# With 'pwsh -File', "-Lower D:\a,D:\b" arrives as one string: split it at the commas.
$Lower = @($Lower | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$Extra = @($Extra | ForEach-Object { $_ -split ',' } | Where-Object { $_ })

if (-not $StateDir) { $StateDir = Join-Path $RepoRoot '.work\mount' }
if (-not $Exe) {
    $Exe = $ExePath
    if (-not (Test-Path -LiteralPath $Exe)) {
        & (Join-Path $PSScriptRoot 'build.ps1')
        if (-not (Test-Path -LiteralPath $Exe)) { throw 'the build did not produce winunionfs.exe' }
    }
}
$Exe = (Resolve-Path -LiteralPath $Exe).Path
if (-not $Drive -and -not $Folder) { throw 'give -Drive, -Folder or both' }

$mountArgs = @()
$where = @()
if ($Drive) {
    $Drive = $Drive.TrimEnd(':', '\').ToUpperInvariant() + ':'
    if ($Drive -notmatch '^[A-Z]:$') { throw "not a drive letter: $Drive" }
    if (Test-Path -LiteralPath "$Drive\") { throw "drive $Drive is already in use" }
    $mountArgs += @('-m', $Drive); $where += $Drive
}
if ($Folder) {
    $Folder = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Folder)
    if (Test-Path -LiteralPath $Folder) { throw "the mount folder $Folder exists already; WinFsp needs a path that does not exist" }
    $parent = Split-Path -Parent $Folder
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { throw "the parent folder $parent does not exist" }
    $mountArgs += @('-m', $Folder); $where += $Folder
}
if ($Upper) {
    if (-not (Test-Path -LiteralPath $Upper -PathType Container)) { throw "upper branch not found: $Upper" }
    $mountArgs += @('--rw', (Resolve-Path -LiteralPath $Upper).Path)
}
foreach ($l in $Lower) {
    if (-not (Test-Path -LiteralPath $l -PathType Container)) { throw "lower branch not found: $l" }
    $mountArgs += @('--ro', (Resolve-Path -LiteralPath $l).Path)
}

New-Item -ItemType Directory -Force $StateDir | Out-Null
$StateDir = (Resolve-Path -LiteralPath $StateDir).Path
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
$log = Join-Path $StateDir "winunionfs-$stamp.log"
$mountArgs += @('--log', $log) + $Extra

# Save the parameters, so that tests\system\remount.ps1 can mount the same union again.
$saved = [ordered]@{ Drive = $Drive; Folder = $Folder; Upper = $Upper; Lower = $Lower; Exe = $Exe; Extra = $Extra; TimeoutSeconds = $TimeoutSeconds }
$saved | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $StateDir 'mount-args.json') -Encoding utf8

$quoted = $mountArgs | ForEach-Object { if ($_ -match '[\s"]') { '"' + $_ + '"' } else { $_ } }
# No -Redirect*: the child would inherit our pipes and keep the caller waiting.
$p = Start-Process -FilePath $Exe -ArgumentList $quoted -WindowStyle Hidden -PassThru
$null = $p.Handle   # keep the handle, so that ExitCode can be read after the process ends
# StartTicks (the start time of the process, UTC ticks) lets unmount.ps1 tell this process from a
# later one that got the same PID, also when that one runs the same exe.
$startTicks = 0
try { $startTicks = $p.StartTime.ToUniversalTime().Ticks } catch { }
$record = [ordered]@{ Pid = $p.Id; StartTicks = $startTicks; Exe = $Exe; Log = $log; Drive = $Drive; Folder = $Folder; Started = (Get-Date).ToString('s') }
$record | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $StateDir "pid-$($p.Id).json") -Encoding utf8

function Test-Usable {
    try {
        if ($Drive) { $null = Get-ChildItem -LiteralPath "$Drive\" -Force -ErrorAction Stop | Select-Object -First 1 }
        if ($Folder) { $null = Get-ChildItem -LiteralPath $Folder -Force -ErrorAction Stop | Select-Object -First 1 }
        return $true
    } catch { return $false }
}

$deadline = (Get-Date).AddSeconds($TimeoutSeconds)
while ((Get-Date) -lt $deadline) {
    if ($p.HasExited) {
        if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log | Write-Host }
        Remove-Item -LiteralPath (Join-Path $StateDir "pid-$($p.Id).json") -Force -ErrorAction SilentlyContinue
        throw "winunionfs exited with code $($p.ExitCode)"
    }
    if ((Test-Path -LiteralPath $log) -and (Select-String -LiteralPath $log -Pattern 'READY' -Quiet) -and (Test-Usable)) {
        Write-Host "mounted: pid $($p.Id), $($where -join ' and '), log $log"
        exit 0
    }
    Start-Sleep -Milliseconds 200
}
& (Join-Path $PSScriptRoot 'unmount.ps1') -StateDir $StateDir -ProcessId $p.Id
throw "the union did not become usable within $TimeoutSeconds s (see $log)"

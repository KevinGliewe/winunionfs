# remount.ps1 - unmounts the union in -StateDir and mounts it again with the same parameters
# (read from mount-args.json, which tools\mount.ps1 writes). Battery check D5 calls this through
# --remount-cmd. Exit code 0 when the union is back.
param([Parameter(Mandatory = $true)][string]$StateDir)
$ErrorActionPreference = 'Stop'
$tools = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'tools'
$a = Get-Content -LiteralPath (Join-Path $StateDir 'mount-args.json') -Raw | ConvertFrom-Json

& (Join-Path $tools 'unmount.ps1') -StateDir $StateDir
if ($LASTEXITCODE -ne 0) { throw 'unmount failed' }

$p = @{ StateDir = $StateDir; Exe = $a.Exe; Lower = @($a.Lower); TimeoutSeconds = [int]$a.TimeoutSeconds }
if ($a.Drive) { $p.Drive = $a.Drive }
if ($a.Folder) { $p.Folder = $a.Folder }
if ($a.Upper) { $p.Upper = $a.Upper }
if ($a.Extra) { $p.Extra = @($a.Extra) }
# WinFsp removes the folder mount point when it unmounts; wait until it is gone.
if ($a.Folder) {
    for ($i = 0; $i -lt 50 -and (Test-Path -LiteralPath $a.Folder); $i++) { Start-Sleep -Milliseconds 100 }
}
& (Join-Path $tools 'mount.ps1') @p
exit $LASTEXITCODE

# package.ps1 - makes the release files of WinUnionFs in dist\.
#
# Usage:
#   pwsh -NoProfile -File tools\package.ps1                        package target\release\winunionfs.exe
#   pwsh -NoProfile -File tools\package.ps1 -Build                 release build first (tools\build.ps1)
#   pwsh -NoProfile -File tools\package.ps1 -Exe D:\x\winunionfs.exe -OutDir D:\out
#   pwsh -NoProfile -File tools\package.ps1 -VersionSuffix dev.1a2b3c4d
#   pwsh -NoProfile -File tools\package.ps1 -ExpectTag v0.2.0      fail when the tag is not v<version>
#                                                                  (exact case) or when
#                                                                  THIRD-PARTY-LICENSES.txt is not
#                                                                  up to date
#   pwsh -NoProfile -File tools\package.ps1 -ExpectTag v0.2.0 -CheckOnly   only that check, no package
#
# Output (in -OutDir, default dist\, which git ignores):
#   winunionfs-<version>-windows-x64.zip   winunionfs.exe, LICENSE, README.md, CHANGELOG.md,
#                                          install.ps1, uninstall.ps1, THIRD-PARTY-LICENSES.txt
#                                          (no folders in the zip)
#   install.ps1                            the installer, also as a separate release file
#   SHA256SUMS.txt                         "<sha256 in lower case>  <name>", one line per file
#
# <version> is the version in Cargo.toml ([workspace.package]). -VersionSuffix adds "-<suffix>",
# so that two CI builds that are not a release can be told apart.
#
# Reproducible: the zip has a fixed file order, a fixed time stamp for every entry (the commit
# time of HEAD, or 2000-01-01 without git) and no extra fields. Not reproducible: the exe itself
# (the Rust build is not checked for that), and the deflate output can change with the .NET
# version of PowerShell. The text files are taken as they are in the working tree.
#
# @relation(REQ-REL-01, scope=file)
param(
    [string]$Exe,
    [string]$OutDir,
    [string]$VersionSuffix = '',
    [string]$ExpectTag = '',
    [switch]$Build,
    [switch]$CheckOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

$RepoRoot = Split-Path -Parent $PSScriptRoot
if (-not $Exe) { $Exe = Join-Path $RepoRoot 'target\release\winunionfs.exe' }
if (-not $OutDir) { $OutDir = Join-Path $RepoRoot 'dist' }

function Get-ManifestVersion {
    $toml = Get-Content -LiteralPath (Join-Path $RepoRoot 'Cargo.toml') -Raw
    # The version line of the section [workspace.package].
    $m = [regex]::Match($toml, '(?ms)^\[workspace\.package\]\s*$(.*?)(?=^\[|\z)')
    if (-not $m.Success) { throw 'Cargo.toml has no section [workspace.package]' }
    $v = [regex]::Match($m.Groups[1].Value, '(?m)^version\s*=\s*"([^"]+)"')
    if (-not $v.Success) { throw 'Cargo.toml: [workspace.package] has no version' }
    return $v.Groups[1].Value
}

$version = Get-ManifestVersion
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "Cargo.toml: version '$version' is not of the form X.Y.Z" }

# @relation(REQ-REL-03, scope=line)
if ($ExpectTag) {
    # Case-sensitive: a tag V0.2.0 would make a release that install.ps1 (it asks for
    # .../download/v<version>/...) cannot find.
    if ($ExpectTag -cne "v$version") {
        throw "the tag '$ExpectTag' does not match the version in Cargo.toml ($version): the tag must be 'v$version'"
    }
    if ($VersionSuffix) { throw 'a release (-ExpectTag) takes no -VersionSuffix' }
}
if ($VersionSuffix) {
    if ($VersionSuffix -notmatch '^[0-9A-Za-z.]+$') { throw "-VersionSuffix '$VersionSuffix': use only letters, digits and dots" }
    $version = "$version-$VersionSuffix"
}
if ($CheckOnly) {
    Write-Host "version $version (Cargo.toml) is fine"
    exit 0
}

if ($Build) {
    & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'build.ps1')
    if ($LASTEXITCODE -ne 0) { throw "tools\build.ps1 failed with exit code $LASTEXITCODE" }
}
if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) {
    throw "the program is missing: $Exe. Build it first (tools\build.ps1), use -Build, or give -Exe PATH."
}

# The files of the zip, in this order: the name in the zip, and the source file. The program
# is always winunionfs.exe in the zip, whatever the name of -Exe is.
$files = @(
    @('winunionfs.exe', (Resolve-Path -LiteralPath $Exe).Path),
    @('LICENSE', (Join-Path $RepoRoot 'LICENSE')),
    @('README.md', (Join-Path $RepoRoot 'README.md')),
    @('CHANGELOG.md', (Join-Path $RepoRoot 'CHANGELOG.md')),
    @('install.ps1', (Join-Path $RepoRoot 'install.ps1')),
    @('uninstall.ps1', (Join-Path $RepoRoot 'uninstall.ps1')),
    # the licence notices of the crates in the program (made by tools\licenses.ps1)
    @('THIRD-PARTY-LICENSES.txt', (Join-Path $RepoRoot 'THIRD-PARTY-LICENSES.txt'))
)
foreach ($f in $files) {
    if (-not (Test-Path -LiteralPath $f[1] -PathType Leaf)) { throw "file for the package is missing: $($f[1])" }
}
# A release (-ExpectTag) must not ship old licence notices: THIRD-PARTY-LICENSES.txt must be the
# same as a new one made from Cargo.lock (tools\licenses.ps1 -Check, it needs cargo). Other
# runs only take the file; tools\check.ps1 and CI check it in their own step.
if ($ExpectTag) {
    & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'licenses.ps1') -Check
    if ($LASTEXITCODE -ne 0) { throw 'THIRD-PARTY-LICENSES.txt is not up to date (tools\licenses.ps1 -Check failed); make it again with: pwsh -NoProfile -File tools\licenses.ps1' }
}

# The time stamp of every zip entry: the commit time of HEAD, so that the same commit gives the
# same zip. Zip times have a resolution of 2 s and no time zone; the UTC time is written.
$stamp = [datetime]::new(2000, 1, 1, 0, 0, 0)
$ct = $null
try { $ct = & git -C $RepoRoot log -1 --format=%ct 2>$null } catch { $ct = $null }
if ($ct -match '^\d+$') { $stamp = [DateTimeOffset]::FromUnixTimeSeconds([long]$ct).UtcDateTime }
$stamp = [datetime]::new($stamp.Year, $stamp.Month, $stamp.Day, $stamp.Hour, $stamp.Minute, $stamp.Second - ($stamp.Second % 2))

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path
# The output folder must not hold a source file of the package: the old release files there
# are removed below, and install.ps1 has the same name as the source.
foreach ($f in $files) {
    if ((Join-Path $OutDir $f[0]) -ieq [IO.Path]::GetFullPath($f[1])) {
        throw "-OutDir '$OutDir' holds the source file $($f[0]). Use another folder, for example dist\."
    }
}
$zipName = "winunionfs-$version-windows-x64.zip"
$zipPath = Join-Path $OutDir $zipName
$zipTmp = "$zipPath.tmp"
if (Test-Path -LiteralPath $zipTmp) { Remove-Item -LiteralPath $zipTmp -Force }

# The zip goes to a temp name first; old release files go only when it is complete.
Add-Type -AssemblyName System.IO.Compression
$stream = [IO.File]::Open($zipTmp, [IO.FileMode]::CreateNew)
try {
    $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($f in $files) {
            $entry = $zip.CreateEntry($f[0], [IO.Compression.CompressionLevel]::Optimal)
            $entry.LastWriteTime = [DateTimeOffset]::new($stamp, [TimeSpan]::Zero)
            $out = $entry.Open()
            try {
                $in = [IO.File]::OpenRead($f[1])
                try { $in.CopyTo($out) } finally { $in.Dispose() }
            } finally { $out.Dispose() }
        }
    } finally { $zip.Dispose() }
} catch {
    $stream.Dispose(); $stream = $null
    Remove-Item -LiteralPath $zipTmp -Force -ErrorAction SilentlyContinue
    throw
} finally { if ($stream) { $stream.Dispose() } }

# Remove the release files of an earlier run (only these names), so that the folder holds one set.
Get-ChildItem -LiteralPath $OutDir -File | Where-Object {
    $_.Name -like 'winunionfs-*-windows-x64.zip' -or $_.Name -in @('SHA256SUMS.txt', 'install.ps1')
} | Remove-Item -Force
Move-Item -LiteralPath $zipTmp -Destination $zipPath

Copy-Item -LiteralPath (Join-Path $RepoRoot 'install.ps1') -Destination (Join-Path $OutDir 'install.ps1')

# SHA256SUMS.txt in the form of sha256sum: lower case hex, two spaces, the name. LF line ends.
$lines = foreach ($name in @($zipName, 'install.ps1')) {
    $h = (Get-FileHash -LiteralPath (Join-Path $OutDir $name) -Algorithm SHA256).Hash.ToLowerInvariant()
    "$h  $name"
}
[IO.File]::WriteAllText((Join-Path $OutDir 'SHA256SUMS.txt'), (($lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))

Write-Host "packaged version $version in $OutDir"
foreach ($l in $lines) { Write-Host "  $l" }

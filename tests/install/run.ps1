# run.ps1 - tests install.ps1, uninstall.ps1 and tools\package.ps1 without GitHub.
#
# Usage:
#   pwsh -NoProfile -File tests\install\run.ps1 [-Exe PATH] [-Work PATH] [-Hosts powershell,pwsh]
#
# What it does:
#   1. makes fake releases with tools\package.ps1 and a copy of winunionfs.exe (default
#      target\release\winunionfs.exe; nothing is built) in a scratch folder (default: a new
#      folder in the temp folder, outside the repository), and checks the zip (P1 to P6);
#   1b. checks tools\licenses.ps1 -Check (P7 to P14): it passes on the tree (also with the
#      culture tr-TR) and fails on changed copies of THIRD-PARTY-LICENSES.txt in the scratch
#      folder (also CRLF and BOM), on a fake crate without a licence file, on another Rust
#      version, and in Windows PowerShell 5.1. It runs "cargo metadata", so it needs cargo (see
#      tools\local-env.ps1);
#   2. serves them from 127.0.0.1 on a free port above 20000 with Python's http.server, which
#      it starts and stops by its PID;
#   3. runs the installer in Windows PowerShell 5.1 (powershell.exe) and in PowerShell 7 (pwsh),
#      in the documented forms "irm | iex" (also inside a calling script and function),
#      "& ([scriptblock]::Create((irm URL))) -Param" and "-File install.ps1 -Param", each host
#      into its own scratch install folders, with WINUNIONFS_INSTALL_BASE_URL;
#   4. runs tests\install\unit.ps1 in both hosts (the functions one by one).
#
# It needs no administrator rights and changes nothing on the machine: every install uses
# -SkipWinFsp or -DryRun (so no WinFsp setup can start), and every PATH change goes to a test
# key HKCU\Software\WinUnionFs-Test\run-<id> (WINUNIONFS_INSTALL_TEST_PATH_KEY) of this run
# only, which the test removes at the end. It checks that HKCU\Environment is the same before
# and after. To stand for a running winunionfs.exe it compiles a small program that only waits
# (Add-Type in powershell.exe), starts it in a scratch folder and stops it by its PID. The
# cases with -ExecutionPolicy Restricted set it for that one process only.
#
# Prints one line "PASS ..." or "FAIL ..." per case; exit code 1 when one failed. About 2.5 minutes.
param(
    [string]$Exe,
    [string]$Work,
    [string[]]$Hosts = @('powershell', 'pwsh'),
    [switch]$Keep
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0

$Repo = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
if (-not $Exe) { $Exe = Join-Path $Repo 'target\release\winunionfs.exe' }
if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { Write-Host "FAIL setup: the program is missing: $Exe (build it first, or give -Exe)"; exit 1 }
if (-not $Work) { $Work = Join-Path ([IO.Path]::GetTempPath()) ("winunionfs-install-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
$Work = [IO.Path]::GetFullPath($Work)
if ($Work.StartsWith($Repo + '\', [StringComparison]::OrdinalIgnoreCase) -or $Work -ieq $Repo) {
    Write-Host "FAIL setup: the scratch folder must be outside the repository: $Work"; exit 1
}
New-Item -ItemType Directory -Force -Path $Work | Out-Null
$started = Get-Date
$TestKeyRoot = 'Software\WinUnionFs-Test'
# Each run has its own key below the root, so that two runs at the same time do not remove
# each other's key. Only this key is removed at the end (and the root when it is then empty).
$RunKey = "$TestKeyRoot\run-" + [guid]::NewGuid().ToString('N').Substring(0, 8)
$ManifestName = '.winunionfs-install.json'
$PackageFiles = @('CHANGELOG.md', 'install.ps1', 'LICENSE', 'README.md', 'THIRD-PARTY-LICENSES.txt', 'uninstall.ps1', 'winunionfs.exe')

$script:failed = 0
$script:passed = 0
function Report([string]$Id, [bool]$Ok, [string]$Text) {
    if ($Ok) { Write-Host "PASS $Id $Text"; $script:passed++ } else { Write-Host "FAIL $Id $Text"; $script:failed++ }
}

function Get-UserEnvPath {
    $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
    try { return [string]$k.GetValue('Path', '', 'DoNotExpandEnvironmentNames') } finally { $k.Close() }
}
function Get-FreePort {
    for ($i = 0; $i -lt 50; $i++) {
        $port = Get-Random -Minimum 20001 -Maximum 60000
        $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $port)
        try { $l.Start(); $l.Stop(); return $port } catch { continue }
    }
    throw 'no free port found'
}

# Runs a command in a new host process with the given WINUNIONFS_INSTALL_* variables. Returns
# the exit code and the output.
function Invoke-Host([string]$HostExe, [string]$Command, [hashtable]$EnvVars, [string]$Policy = 'Bypass') {
    return Invoke-HostArgs $HostExe @('-Command', $Command) $EnvVars $Policy
}
# The same with other host arguments (-File PATH ARGS, -EncodedCommand TEXT).
function Invoke-HostArgs([string]$HostExe, [string[]]$HostArgs, [hashtable]$EnvVars, [string]$Policy = 'Bypass') {
    $saved = @{}
    foreach ($k in $EnvVars.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process'); [Environment]::SetEnvironmentVariable($k, $EnvVars[$k], 'Process') }
    # Windows PowerShell 5.1 turns stderr of a native program into an error under 'Stop'.
    $ErrorActionPreference = 'Continue'
    try {
        # -ExecutionPolicy applies to this one process only; no setting is changed.
        $out = & $HostExe -NoProfile -NonInteractive -ExecutionPolicy $Policy @HostArgs 2>&1 | ForEach-Object { [string]$_ }
        return [pscustomobject]@{ Code = $LASTEXITCODE; Text = ($out -join "`n") }
    } finally {
        foreach ($k in $EnvVars.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') }
    }
}
# Runs a block with native programs; their stderr is output, not an error (Windows PowerShell 5.1).
function Invoke-Native([scriptblock]$Block) {
    $ErrorActionPreference = 'Continue'
    & $Block
}
function Get-DirState([string]$Dir) {
    if (-not (Test-Path -LiteralPath $Dir)) { return '<none>' }
    return (@(Get-ChildItem -LiteralPath $Dir -Force -Recurse | Sort-Object FullName | ForEach-Object {
                if ($_.PSIsContainer) { "$($_.Name)/" } else { "$($_.Name):$($_.Length):$((Get-FileHash -LiteralPath $_.FullName).Hash)" }
            }) -join '|')
}
function Test-Installed([string]$Dir, [string]$Version) {
    $m = $null
    try { $m = Get-Content -LiteralPath (Join-Path $Dir $ManifestName) -Raw | ConvertFrom-Json } catch { return "no manifest: $($_.Exception.Message)" }
    if ($m.version -ne $Version) { return "manifest version $($m.version), expected $Version" }
    $files = @($m.files | Sort-Object)
    if (($files -join ',') -ne (($PackageFiles | Sort-Object) -join ',')) { return "manifest files: $($files -join ',')" }
    foreach ($f in $PackageFiles) { if (-not (Test-Path -LiteralPath (Join-Path $Dir $f))) { return "missing $f" } }
    if ((Get-FileHash -LiteralPath (Join-Path $Dir 'winunionfs.exe')).Hash -ne (Get-FileHash -LiteralPath $Exe).Hash) { return 'winunionfs.exe differs from the packaged one' }
    $left = @(Get-ChildItem -LiteralPath $Dir -Force | Where-Object { $_.Name -match '\.winunionfs-(new|old)$' })
    if ($left.Count) { return "temp files left: $($left.Name -join ',')" }
    return ''
}

$envPathBefore = Get-UserEnvPath
$server = $null
try {
    # ---- Fake releases ----
    $exeCopy = Join-Path $Work 'exe\winunionfs.exe'
    New-Item -ItemType Directory -Force -Path (Split-Path $exeCopy) | Out-Null
    Copy-Item -LiteralPath $Exe -Destination $exeCopy -Force
    $pkg = Join-Path $Repo 'tools\package.ps1'
    $relNew = Join-Path $Work 'pkg-new'; $relOld = Join-Path $Work 'pkg-old'
    $o = Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $pkg -Exe $exeCopy -OutDir $relNew 2>&1 }
    if ($LASTEXITCODE) { throw "package.ps1 failed: $o" }
    $o = Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $pkg -Exe $exeCopy -OutDir $relOld -VersionSuffix test.1 2>&1 }
    if ($LASTEXITCODE) { throw "package.ps1 -VersionSuffix failed: $o" }
    $newZip = Get-Item (Join-Path $relNew 'winunionfs-*-windows-x64.zip')
    $Version = [regex]::Match($newZip.Name, '^winunionfs-(.+)-windows-x64\.zip$').Groups[1].Value
    $OldVersion = "$Version-test.1"

    # P1: package content and SHA256SUMS.txt form.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $za = [IO.Compression.ZipFile]::OpenRead($newZip.FullName)
    $names = @($za.Entries | ForEach-Object { $_.FullName }); $za.Dispose()
    $sumText = [IO.File]::ReadAllText((Join-Path $relNew 'SHA256SUMS.txt'))
    $sumOk = $sumText -match "^[0-9a-f]{64}  $([regex]::Escape($newZip.Name))`n[0-9a-f]{64}  install\.ps1`n$"
    $hashOk = $sumText.Contains((Get-FileHash $newZip.FullName).Hash.ToLowerInvariant())
    Report 'P1' (($names -join ',') -eq 'winunionfs.exe,LICENSE,README.md,CHANGELOG.md,install.ps1,uninstall.ps1,THIRD-PARTY-LICENSES.txt' -and $sumOk -and $hashOk) "package: zip entries in fixed order, SHA256SUMS.txt in sha256sum form ($($names -join ','))"
    # P2: two runs give the same zip.
    $again = Join-Path $Work 'pkg-again'
    $null = Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $pkg -Exe $exeCopy -OutDir $again 2>&1 }
    $h2 = (Get-FileHash (Join-Path $again $newZip.Name)).Hash
    Report 'P2' ($h2 -eq (Get-FileHash $newZip.FullName).Hash) 'package: a second run gives the same zip (same SHA-256)'
    # P3: a missing exe and a wrong tag fail clearly.
    $o1 = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $pkg -Exe (Join-Path $Work 'none.exe') -OutDir (Join-Path $Work 'pkg-x') 2>&1 }) -join ' '; $c1 = $LASTEXITCODE
    $o2 = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $pkg -Exe $exeCopy -OutDir (Join-Path $Work 'pkg-x') -ExpectTag v99.0.0 2>&1 }) -join ' '; $c2 = $LASTEXITCODE
    # The tag rule is case-sensitive: V<version> (capital V) fails too.
    $o3 = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $pkg -ExpectTag "V$Version" -CheckOnly 2>&1 }) -join ' '; $c3 = $LASTEXITCODE
    $o3b = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $pkg -ExpectTag "v$Version" -CheckOnly 2>&1 }) -join ' '; $c3b = $LASTEXITCODE
    Report 'P3' ($c1 -ne 0 -and $o1 -match 'program is missing' -and $c2 -ne 0 -and $o2 -match 'does not match the version' -and $c3 -ne 0 -and $o3 -match 'does not match the version' -and $c3b -eq 0) "package: missing exe, a tag that does not match the version and the tag V$Version stop with a clear message; v$Version passes (exit $c3b)"
    # P3b: a release package (-ExpectTag) runs tools\licenses.ps1 -Check first.
    $o3c = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $pkg -Exe $exeCopy -OutDir (Join-Path $Work 'pkg-tag') -ExpectTag "v$Version" 2>&1 }) -join ' '; $c3c = $LASTEXITCODE
    Report 'P3b' ($c3c -eq 0 -and $o3c -match 'licenses: THIRD-PARTY-LICENSES\.txt is up to date' -and (Test-Path -LiteralPath (Join-Path $Work "pkg-tag\winunionfs-$Version-windows-x64.zip"))) "package: -ExpectTag v$Version checks THIRD-PARTY-LICENSES.txt with tools\licenses.ps1 -Check before it packages (exit $c3c)"
    # P4: -OutDir that holds the source install.ps1 is refused, and no source file is lost. It
    # runs on a copy of the files, so that the repository itself is never at risk.
    $tree = Join-Path $Work 'tree'
    New-Item -ItemType Directory -Force -Path (Join-Path $tree 'tools') | Out-Null
    foreach ($f in @('Cargo.toml', 'LICENSE', 'README.md', 'CHANGELOG.md', 'install.ps1', 'uninstall.ps1', 'THIRD-PARTY-LICENSES.txt')) { Copy-Item -LiteralPath (Join-Path $Repo $f) -Destination (Join-Path $tree $f) }
    Copy-Item -LiteralPath $pkg -Destination (Join-Path $tree 'tools\package.ps1')
    $o4 = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $tree 'tools\package.ps1') -Exe $exeCopy -OutDir $tree 2>&1 }) -join ' '; $c4 = $LASTEXITCODE
    $zipsLeft = @(Get-ChildItem -LiteralPath $tree -Filter 'winunionfs-*' -File)
    Report 'P4' ($c4 -ne 0 -and $o4 -match 'holds the source file' -and (Test-Path -LiteralPath (Join-Path $tree 'install.ps1')) -and $zipsLeft.Count -eq 0) "package: -OutDir with the source install.ps1 is refused, install.ps1 stays, no zip is left (exit $c4)"
    # P5: an -Exe with another file name is still winunionfs.exe in the zip.
    $otherExe = Join-Path $Work 'exe\other-name.exe'; Copy-Item -LiteralPath $exeCopy -Destination $otherExe -Force
    $null = Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $pkg -Exe $otherExe -OutDir (Join-Path $Work 'pkg-other') 2>&1 }
    $za = [IO.Compression.ZipFile]::OpenRead((Get-Item (Join-Path $Work 'pkg-other\winunionfs-*-windows-x64.zip')).FullName)
    $names5 = @($za.Entries | ForEach-Object { $_.FullName }); $za.Dispose()
    Report 'P5' (($names5 -join ',') -eq 'winunionfs.exe,LICENSE,README.md,CHANGELOG.md,install.ps1,uninstall.ps1,THIRD-PARTY-LICENSES.txt') "package: -Exe other-name.exe gives the entry winunionfs.exe ($($names5 -join ','))"
    # P6: THIRD-PARTY-LICENSES.txt in the zip is the tracked file, byte for byte.
    $tracked = Join-Path $Repo 'THIRD-PARTY-LICENSES.txt'
    $za = [IO.Compression.ZipFile]::OpenRead($newZip.FullName)
    $ms6 = [IO.MemoryStream]::new()
    $e6 = $null
    try {
        $e6 = $za.GetEntry('THIRD-PARTY-LICENSES.txt')
        if ($e6) { $s6 = $e6.Open(); try { $s6.CopyTo($ms6) } finally { $s6.Dispose() } }
    } finally { $za.Dispose() }
    $same6 = $null -ne $e6 -and (Test-Path -LiteralPath $tracked) -and [Convert]::ToBase64String($ms6.ToArray()) -ceq [Convert]::ToBase64String([IO.File]::ReadAllBytes($tracked))
    Report 'P6' $same6 "package: THIRD-PARTY-LICENSES.txt is in the zip and equals the tracked file ($($ms6.Length) bytes)"

    # P7 to P10: tools\licenses.ps1 -Check. It reads "cargo metadata" (the toolchain of
    # tools\local-env.ps1 when that file exists). The changed files are copies in the scratch
    # folder; the tracked file and Cargo.lock stay as they are.
    $lic = Join-Path $Repo 'tools\licenses.ps1'
    $o7 = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $lic -Check 2>&1 }) -join ' '; $c7 = $LASTEXITCODE
    Report 'P7' ($c7 -eq 0 -and $o7 -match 'is up to date') "licenses: -Check passes on the tree (exit $c7): $o7"
    # P8: one changed character in a copy of the file, and a missing file.
    $licDir = Join-Path $Work 'licenses'; New-Item -ItemType Directory -Force -Path $licDir | Out-Null
    $trackedText = [IO.File]::ReadAllText($tracked, [Text.UTF8Encoding]::new($false))
    $copy8 = Join-Path $licDir 'changed.txt'
    $at = $trackedText.IndexOf('Permission is hereby granted')
    [IO.File]::WriteAllText($copy8, $trackedText.Substring(0, $at) + 'X' + $trackedText.Substring($at + 1), [Text.UTF8Encoding]::new($false))
    $o8 = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $lic -Check -File $copy8 2>&1 }) -join ' '; $c8 = $LASTEXITCODE
    $o8b = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $lic -Check -File (Join-Path $licDir 'none.txt') 2>&1 }) -join ' '; $c8b = $LASTEXITCODE
    Report 'P8' ($at -gt 0 -and $c8 -eq 1 -and $o8 -match 'is not the same' -and $o8 -match 'first difference in line' -and $c8b -eq 1 -and $o8b -match 'is missing') "licenses: -Check fails on a changed copy (exit $c8) and on a missing file (exit $c8b)"
    # P9: a copy without the first crate of part 2 (its block and its lines in part 3).
    $first = [regex]::Match($trackedText, '(?m)^crate: (\S+) (\S+)$')
    $crate9 = "$($first.Groups[1].Value) $($first.Groups[2].Value)"
    $keep9 = [System.Collections.Generic.List[string]]::new()
    $skip = $false
    foreach ($l in $trackedText.Split("`n")) {
        if ($l -ceq "crate: $crate9") { $skip = $true; continue }
        if ($skip) { if ($l -eq '') { $skip = $false }; continue }
        if ($l.StartsWith("  $crate9 (")) { continue }
        $keep9.Add($l)
    }
    $copy9 = Join-Path $licDir 'no-crate.txt'
    [IO.File]::WriteAllText($copy9, ($keep9 -join "`n"), [Text.UTF8Encoding]::new($false))
    $o9 = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $lic -Check -File $copy9 2>&1 }) -join ' '; $c9 = $LASTEXITCODE
    Report 'P9' ($first.Success -and $c9 -eq 1 -and $o9 -match ('crates missing in the file: ' + [regex]::Escape($crate9) + '(,| |$)')) "licenses: -Check fails on a copy without the crate $crate9 and names it (exit $c9)"
    # P10: a crate without a licence file stops the script. A fake "cargo metadata": the root,
    # a normal dependency without a licence file, and a build dependency without one (it is
    # not linked, so it must not be named).
    $meta = Join-Path $licDir 'meta'
    foreach ($d in 'root', 'dep', 'build') { New-Item -ItemType Directory -Force -Path (Join-Path $meta $d) | Out-Null; Set-Content -LiteralPath (Join-Path $meta "$d\Cargo.toml") -Value '[package]' }
    $fake = [ordered]@{
        packages          = @(
            [ordered]@{ name = 'winunionfs'; version = '9.9.9'; id = 'root-id'; license = 'GPL-3.0-only'; repository = $null; manifest_path = (Join-Path $meta 'root\Cargo.toml') },
            [ordered]@{ name = 'no-notice'; version = '1.0.0'; id = 'dep-id'; license = 'MIT'; repository = $null; manifest_path = (Join-Path $meta 'dep\Cargo.toml') },
            [ordered]@{ name = 'build-only'; version = '1.0.0'; id = 'build-id'; license = 'MIT'; repository = $null; manifest_path = (Join-Path $meta 'build\Cargo.toml') })
        workspace_members = @('root-id')
        resolve           = [ordered]@{ nodes = @(
                [ordered]@{ id = 'root-id'; deps = @(
                        [ordered]@{ pkg = 'dep-id'; dep_kinds = @([ordered]@{ kind = $null; target = $null }) },
                        [ordered]@{ pkg = 'build-id'; dep_kinds = @([ordered]@{ kind = 'build'; target = $null }) }) },
                [ordered]@{ id = 'dep-id'; deps = @() },
                [ordered]@{ id = 'build-id'; deps = @() }) }
    }
    $metaFile = Join-Path $licDir 'meta.json'
    [IO.File]::WriteAllText($metaFile, ($fake | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
    $copy10 = Join-Path $licDir 'fake.txt'
    $o10 = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $lic -Check -File $copy10 -Metadata $metaFile 2>&1 }) -join ' '; $c10 = $LASTEXITCODE
    Report 'P10' ($c10 -eq 1 -and $o10 -match 'crate no-notice 1\.0\.0 has no licence' -and $o10 -notmatch 'build-only' -and -not (Test-Path -LiteralPath $copy10)) "licenses: a linked crate without a licence file stops the script with its name, a build dependency is not named (exit $c10)"

    # P11: part 1 (the Rust standard library) has the notices of the crates that std links and
    # of the Unicode tables of core, with their texts; and another Rust version in
    # rust-toolchain.toml stops the script, so that part 1 is checked again. The second half
    # uses a fake "cargo metadata" with only the root and a copy of rust-toolchain.toml.
    $need11 = @("Copyright (c) 2016 Amanieu d'Antras", 'rustc-demangle 0.1.28', 'cfg-if 1.0.4', 'windows-link 0.2.1', 'library/core/src/unicode',
        'COPYRIGHT-library.html', 'UNICODE LICENSE V3', 'LLVM Exceptions to the Apache 2.0 License')
    $miss11 = @($need11 | Where-Object { -not $trackedText.Contains($_) })
    $meta11 = [ordered]@{
        packages          = @([ordered]@{ name = 'winunionfs'; version = '9.9.9'; id = 'root-id'; license = 'GPL-3.0-only'; repository = $null; manifest_path = (Join-Path $meta 'root\Cargo.toml') })
        workspace_members = @('root-id')
        resolve           = [ordered]@{ nodes = @([ordered]@{ id = 'root-id'; deps = @() }) }
    }
    $metaFile11 = Join-Path $licDir 'meta-root.json'
    [IO.File]::WriteAllText($metaFile11, ($meta11 | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
    $tc11 = Join-Path $licDir 'rust-toolchain.toml'
    $tcText = [IO.File]::ReadAllText((Join-Path $Repo 'rust-toolchain.toml'))
    [IO.File]::WriteAllText($tc11, ($tcText -replace '(?m)^channel\s*=\s*"[^"]+"', 'channel = "1.999.0"'), [Text.UTF8Encoding]::new($false))
    $copy11 = Join-Path $licDir 'root-only.txt'
    # (P7 shows that the pinned version passes.)
    $o11 = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $lic -File $copy11 -Metadata $metaFile11 -ToolchainFile $tc11 2>&1 }) -join ' '; $c11 = $LASTEXITCODE
    Report 'P11' ($miss11.Count -eq 0 -and $c11 -eq 1 -and $o11 -match 'names Rust 1\.999\.0, but part 1' -and -not (Test-Path -LiteralPath $copy11)) "licenses: part 1 has the notices of std's crates and texts (missing: $($miss11 -join ', ')); another Rust version in rust-toolchain.toml stops the script (exit $c11)"
    # P12: -Check passes also when the culture is Turkish (there, a culture-aware compare
    # without case finds no "licen" in "LICENSE").
    $o12 = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -Command "[cultureinfo]::CurrentCulture = 'tr-TR'; & '$lic' -Check; exit `$LASTEXITCODE" 2>&1 }) -join ' '; $c12 = $LASTEXITCODE
    Report 'P12' ($c12 -eq 0 -and $o12 -match 'is up to date') "licenses: -Check passes with the culture tr-TR (exit $c12)"
    # P13: a copy with CRLF line ends and a copy with a UTF-8 BOM fail, and the message names
    # the cause (and no crate as missing).
    $copy13 = Join-Path $licDir 'crlf.txt'
    [IO.File]::WriteAllText($copy13, $trackedText.Replace("`n", "`r`n"), [Text.UTF8Encoding]::new($false))
    $o13 = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $lic -Check -File $copy13 2>&1 }) -join ' '; $c13 = $LASTEXITCODE
    $copy13b = Join-Path $licDir 'bom.txt'
    [IO.File]::WriteAllText($copy13b, $trackedText, [Text.UTF8Encoding]::new($true))
    $o13b = (Invoke-Native { & pwsh -NoProfile -ExecutionPolicy Bypass -File $lic -Check -File $copy13b 2>&1 }) -join ' '; $c13b = $LASTEXITCODE
    Report 'P13' ($c13 -eq 1 -and $o13 -match 'has CR characters' -and $o13 -notmatch 'crates missing' -and $o13 -notmatch 'first difference' -and
        $c13b -eq 1 -and $o13b -match 'starts with a UTF-8 BOM' -and $o13b -notmatch 'crates missing') "licenses: -Check fails on a CRLF copy (exit $c13) and on a copy with a BOM (exit $c13b) and names the cause"
    # P14: in Windows PowerShell 5.1 the script stops with a clear message.
    $o14 = (Invoke-Native { & powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $lic -Check 2>&1 }) -join ' '; $c14 = $LASTEXITCODE
    Report 'P14' ($c14 -eq 1 -and $o14 -match 'needs PowerShell 7') "licenses: Windows PowerShell 5.1 stops with 'needs PowerShell 7' (exit $c14)"

    # Web root: good (latest = $Version, also $OldVersion), badsum, nozip.
    $www = Join-Path $Work 'www'
    function Publish([string]$Site, [string]$From, [string]$Ver, [switch]$Latest) {
        $dirs = @(Join-Path $www "$Site\download\v$Ver")
        if ($Latest) { $dirs += Join-Path $www "$Site\latest\download" }
        foreach ($d in $dirs) {
            New-Item -ItemType Directory -Force -Path $d | Out-Null
            Copy-Item -Path (Join-Path $From '*') -Destination $d -Force
        }
    }
    Publish 'good' $relNew $Version -Latest
    Publish 'good' $relOld $OldVersion
    Publish 'badsum' $relNew $Version -Latest
    foreach ($d in @("$www\badsum\download\v$Version", "$www\badsum\latest\download")) {
        $f = Join-Path $d 'SHA256SUMS.txt'
        $t = [IO.File]::ReadAllText($f)
        $first = $t.Substring(0, 1); if ($first -eq '0') { $r = '1' } else { $r = '0' }
        [IO.File]::WriteAllText($f, $r + $t.Substring(1))
    }
    Publish 'nozip' $relNew $Version -Latest
    Get-ChildItem -Path (Join-Path $www 'nozip') -Recurse -Filter '*.zip' | Remove-Item -Force
    # Sites with a zip that has the right checksum but bad content, and a sums file with "./".
    function Publish-Zip([string]$Site, [byte[]]$Bytes, [string]$Prefix) {
        foreach ($d in @((Join-Path $www "$Site\download\v$Version"), (Join-Path $www "$Site\latest\download"))) {
            New-Item -ItemType Directory -Force -Path $d | Out-Null
            [IO.File]::WriteAllBytes((Join-Path $d $newZip.Name), $Bytes)
            Copy-Item -LiteralPath (Join-Path $relNew 'install.ps1') -Destination $d -Force
            $h = (Get-FileHash -LiteralPath (Join-Path $d $newZip.Name)).Hash.ToLowerInvariant()
            [IO.File]::WriteAllText((Join-Path $d 'SHA256SUMS.txt'), "$h  $Prefix$($newZip.Name)`n")
        }
    }
    $goodBytes = [IO.File]::ReadAllBytes($newZip.FullName)
    # slip: the package files plus an entry that points out of the folder.
    $ms = [IO.MemoryStream]::new()
    $zw = [IO.Compression.ZipArchive]::new($ms, [IO.Compression.ZipArchiveMode]::Create, $true)
    $zr = [IO.Compression.ZipFile]::OpenRead($newZip.FullName)
    foreach ($e in @($zr.Entries)) {
        $o = $zw.CreateEntry($e.FullName).Open(); $i = $e.Open(); $i.CopyTo($o); $i.Dispose(); $o.Dispose()
    }
    $zr.Dispose()
    $o = $zw.CreateEntry('../../../slip-fwd.txt').Open(); $b = [Text.Encoding]::ASCII.GetBytes('slip'); $o.Write($b, 0, $b.Length); $o.Dispose()
    $zw.Dispose()
    Publish-Zip 'slip' $ms.ToArray() ''
    Publish-Zip 'trunc' $goodBytes[0..([int]($goodBytes.Length / 2))] ''
    Publish-Zip 'dotslash' $goodBytes './'
    # nolic: an older release whose zip has no THIRD-PARTY-LICENSES.txt (like a release before
    # that file came), and the latest one with it.
    Publish 'nolic' $relNew $Version -Latest
    $nolicDir = Join-Path $www "nolic\download\v$OldVersion"
    New-Item -ItemType Directory -Force -Path $nolicDir | Out-Null
    $oldZip = Get-Item (Join-Path $relOld 'winunionfs-*-windows-x64.zip')
    $zw = [IO.Compression.ZipArchive]::new([IO.File]::Open((Join-Path $nolicDir $oldZip.Name), [IO.FileMode]::CreateNew), [IO.Compression.ZipArchiveMode]::Create)
    $zr = [IO.Compression.ZipFile]::OpenRead($oldZip.FullName)
    foreach ($e in @($zr.Entries | Where-Object { $_.FullName -ne 'THIRD-PARTY-LICENSES.txt' })) {
        $o = $zw.CreateEntry($e.FullName).Open(); $i = $e.Open(); $i.CopyTo($o); $i.Dispose(); $o.Dispose()
    }
    $zr.Dispose(); $zw.Dispose()
    Copy-Item -LiteralPath (Join-Path $relOld 'install.ps1') -Destination $nolicDir -Force
    $h = (Get-FileHash -LiteralPath (Join-Path $nolicDir $oldZip.Name)).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText((Join-Path $nolicDir 'SHA256SUMS.txt'), "$h  $($oldZip.Name)`n")

    # A small program named winunionfs.exe that only waits, to stand for a running WinUnionFs.
    $sleeper = Join-Path $Work 'sleeper\winunionfs.exe'
    New-Item -ItemType Directory -Force -Path (Split-Path $sleeper) | Out-Null
    $src = 'public static class P { public static void Main() { System.Threading.Thread.Sleep(60000); } }'
    $null = Invoke-Native { & powershell -NoProfile -NonInteractive -Command "Add-Type -TypeDefinition '$src' -OutputAssembly '$sleeper' -OutputType ConsoleApplication" 2>&1 }
    if (-not (Test-Path -LiteralPath $sleeper)) { throw "could not make the test program $sleeper" }

    # ---- Web server on 127.0.0.1 ----
    $port = Get-FreePort
    $py = (Get-Command python -ErrorAction SilentlyContinue)
    if (-not $py) { $py = Get-Command py -ErrorAction Stop }
    $server = Start-Process -FilePath $py.Source -ArgumentList @('-I', '-m', 'http.server', "$port", '--bind', '127.0.0.1', '--directory', "`"$www`"") `
        -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $Work 'server.out') -RedirectStandardError (Join-Path $Work 'server.err')
    $base = "http://127.0.0.1:$port"
    $up = $false
    for ($i = 0; $i -lt 50 -and -not $up; $i++) {
        try { $null = Invoke-WebRequest -Uri "$base/good/latest/download/SHA256SUMS.txt" -UseBasicParsing -TimeoutSec 2; $up = $true } catch { Start-Sleep -Milliseconds 200 }
    }
    if (-not $up) { throw "the web server did not answer on $base" }
    Write-Host "web server: $base (PID $($server.Id)); scratch folder: $Work"

    foreach ($h in $Hosts) {
        $hostExe = (Get-Command $h -ErrorAction Stop).Source
        $tag = if ($h -eq 'powershell') { 'ps5' } else { 'ps7' }
        $root = Join-Path $Work $tag
        New-Item -ItemType Directory -Force -Path $root | Out-Null
        $ver = (& $hostExe -NoProfile -Command '$PSVersionTable.PSVersion.ToString()')
        Write-Host "--- $h ($ver)"
        $pathKey = "$RunKey\$tag"
        # Every run: PATH goes to the test key; no WinFsp setup can start (skip, or dry run).
        # The temp folders of the installer go to the scratch folder too (a simulated crash
        # leaves its temp folder behind).
        $hostTemp = Join-Path $root 'tmp'; New-Item -ItemType Directory -Force -Path $hostTemp | Out-Null
        $common = @{ WINUNIONFS_INSTALL_TEST_PATH_KEY = $pathKey; WINUNIONFS_INSTALL_SKIP_WINFSP = '1'; TEMP = $hostTemp; TMP = $hostTemp }
        function New-Env([hashtable]$Extra) { $e = $common.Clone(); foreach ($k in $Extra.Keys) { $e[$k] = $Extra[$k] }; return $e }
        $urlGood = "$base/good/latest/download/install.ps1"

        # I1 fresh install of a fixed version, scriptblock form with parameters (also the form
        # -Switch:$true).
        $dirA = Join-Path $root 'A'
        $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -Version $OldVersion -InstallDir '$dirA' -NoPathChange:`$true -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        $p = Test-Installed $dirA $OldVersion
        Report "$tag I1" ($r.Code -eq 0 -and -not $p -and $r.Text -match 'is installed in') "fresh install of $OldVersion with '& ([scriptblock]::Create((irm URL))) -Version ...' (exit $($r.Code)) $p"
        if ($r.Code -ne 0) { Write-Host $r.Text }

        # I2 second run: upgrade to the latest with "irm | iex" and environment variables. A
        # changed file is replaced, an old file of the installer goes, a foreign file stays.
        Add-Content -LiteralPath (Join-Path $dirA 'LICENSE') -Value 'changed'
        Set-Content -LiteralPath (Join-Path $dirA 'old-part.txt') -Value 'old'
        Set-Content -LiteralPath (Join-Path $dirA 'my-notes.txt') -Value 'mine'
        $mf = Join-Path $dirA $ManifestName
        $mj = Get-Content -LiteralPath $mf -Raw | ConvertFrom-Json
        $mj.files = @($mj.files) + 'old-part.txt'
        [IO.File]::WriteAllText($mf, ($mj | ConvertTo-Json))
        $r = Invoke-Host $hostExe "irm '$urlGood' | iex; exit `$LASTEXITCODE" (New-Env @{ WINUNIONFS_INSTALL_DIR = $dirA; WINUNIONFS_INSTALL_NO_PATH_CHANGE = '1'; WINUNIONFS_INSTALL_BASE_URL = "$base/good" })
        $p = Test-Installed $dirA $Version
        $licOk = (Get-FileHash (Join-Path $dirA 'LICENSE')).Hash -eq (Get-FileHash (Join-Path $Repo 'LICENSE')).Hash
        Report "$tag I2" ($r.Code -eq 0 -and -not $p -and $licOk -and -not (Test-Path (Join-Path $dirA 'old-part.txt')) -and (Test-Path (Join-Path $dirA 'my-notes.txt'))) "upgrade to $Version with 'irm | iex' (exit $($r.Code)): files replaced, old file of the installer removed, foreign file kept $p"
        if ($r.Code -ne 0) { Write-Host $r.Text }

        # I3 wrong checksum: stop, nothing installed.
        $dirC = Join-Path $root 'C'
        $r = Invoke-Host $hostExe "irm '$urlGood' | iex; exit `$LASTEXITCODE" (New-Env @{ WINUNIONFS_INSTALL_DIR = $dirC; WINUNIONFS_INSTALL_NO_PATH_CHANGE = '1'; WINUNIONFS_INSTALL_BASE_URL = "$base/badsum" })
        Report "$tag I3" ($r.Code -eq 1 -and $r.Text -match 'Checksum mismatch' -and -not (Test-Path $dirC)) "wrong checksum: exit $($r.Code), 'Checksum mismatch', install folder not made"
        # I3b a wrong checksum on an upgrade leaves the installed files as they were.
        $before = Get-DirState $dirA
        $r = Invoke-Host $hostExe "irm '$urlGood' | iex; exit `$LASTEXITCODE" (New-Env @{ WINUNIONFS_INSTALL_DIR = $dirA; WINUNIONFS_INSTALL_NO_PATH_CHANGE = '1'; WINUNIONFS_INSTALL_BASE_URL = "$base/badsum" })
        Report "$tag I3b" ($r.Code -eq 1 -and (Get-DirState $dirA) -eq $before) "wrong checksum over an install: exit $($r.Code), installed files unchanged"

        # I4 zip missing: clear error.
        $dirD = Join-Path $root 'D'
        $r = Invoke-Host $hostExe "irm '$urlGood' | iex; exit `$LASTEXITCODE" (New-Env @{ WINUNIONFS_INSTALL_DIR = $dirD; WINUNIONFS_INSTALL_NO_PATH_CHANGE = '1'; WINUNIONFS_INSTALL_BASE_URL = "$base/nozip" })
        Report "$tag I4" ($r.Code -eq 1 -and $r.Text -match 'The download of \S+\.zip failed' -and -not (Test-Path $dirD)) "zip missing: exit $($r.Code), 'The download of ...zip failed', install folder not made"

        # I5 dry run with the WinFsp test hook "missing" and without -NoPathChange: nothing changes.
        $dirE = Join-Path $root 'E'
        $envE = New-Env @{ WINUNIONFS_INSTALL_TEST_WINFSP = 'missing' }; $envE.Remove('WINUNIONFS_INSTALL_SKIP_WINFSP')
        $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -DryRun -InstallDir '$dirE' -BaseUrl '$base/good'; exit `$LASTEXITCODE" $envE
        $keyThere = Test-Path "HKCU:\$pathKey"
        Report "$tag I5" ($r.Code -eq 0 -and -not (Test-Path $dirE) -and -not $keyThere -and $r.Text -match 'would download the setup' -and $r.Text -match 'msiexec' -and $r.Text -match 'would add' -and $r.Text -match 'Nothing was installed or changed') "dry run, WinFsp reported missing: exit $($r.Code), WinFsp setup only described, no folder, no PATH key"
        # I5b dry run over an install: the files stay the same; real WinFsp detection (read only).
        $before = Get-DirState $dirA
        $envF = $common.Clone(); $envF.Remove('WINUNIONFS_INSTALL_SKIP_WINFSP')
        $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -DryRun -InstallDir '$dirA' -BaseUrl '$base/good'; exit `$LASTEXITCODE" $envF
        Report "$tag I5b" ($r.Code -eq 0 -and (Get-DirState $dirA) -eq $before -and $r.Text -match 'WinFsp') "dry run over an install: exit $($r.Code), files unchanged"
        # I5c the test hook works only together with -DryRun.
        $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirE' -BaseUrl '$base/good'; exit `$LASTEXITCODE" $envE
        Report "$tag I5c" ($r.Code -eq 1 -and $r.Text -match 'only with -DryRun' -and -not (Test-Path $dirE)) "the WinFsp test hook without -DryRun is refused"

        # I6 a folder with spaces, and PATH on the test key (value type kept, no duplicate).
        $dirS = Join-Path $root 'with space\Win Union'
        $reg = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($pathKey)
        $reg.SetValue('Path', 'C:\Before;%SystemRoot%\x', [Microsoft.Win32.RegistryValueKind]::ExpandString); $reg.Close()
        $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirS' -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        $r2 = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirS' -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        $reg = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($pathKey)
        $pv = $reg.GetValue('Path', '', 'DoNotExpandEnvironmentNames'); $pk = $reg.GetValueKind('Path'); $reg.Close()
        $p = Test-Installed $dirS $Version
        Report "$tag I6" ($r.Code -eq 0 -and $r2.Code -eq 0 -and -not $p -and $pv -eq "C:\Before;%SystemRoot%\x;$dirS" -and $pk -eq 'ExpandString') "folder with spaces; PATH (test key) added once, type $pk kept $p"
        if ($r.Code -ne 0) { Write-Host $r.Text }

        # I7 uninstall: only the listed files go, a foreign file stays, the PATH entry goes.
        $un = Join-Path $dirA 'uninstall.ps1'
        $r = Invoke-Host $hostExe "& '$un'; exit `$LASTEXITCODE" (New-Env @{})
        $leftA = @(Get-ChildItem -LiteralPath $dirA -Force | ForEach-Object { $_.Name })
        Report "$tag I7" ($r.Code -eq 0 -and ($leftA -join ',') -eq 'my-notes.txt') "uninstall from the install folder: exit $($r.Code), left: $($leftA -join ',')"
        $unS = Join-Path $dirS 'uninstall.ps1'
        $r = Invoke-Host $hostExe "& '$unS'; exit `$LASTEXITCODE" (New-Env @{})
        $reg = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($pathKey)
        $pv = $reg.GetValue('Path', '', 'DoNotExpandEnvironmentNames'); $pk = $reg.GetValueKind('Path'); $reg.Close()
        Report "$tag I7b" ($r.Code -eq 0 -and -not (Test-Path -LiteralPath $dirS) -and $pv -eq 'C:\Before;%SystemRoot%\x' -and $pk -eq 'ExpandString') "uninstall: folder removed, PATH entry removed, other entries and type kept ('$pv')"
        # I7c uninstall refuses a folder without a manifest of the installer.
        $dirF = Join-Path $root 'foreign'
        New-Item -ItemType Directory -Force -Path $dirF | Out-Null
        Set-Content -LiteralPath (Join-Path $dirF 'winunionfs.exe') -Value 'not ours'
        $before = Get-DirState $dirF
        $unRepo = Join-Path $Repo 'uninstall.ps1'
        $r = Invoke-Host $hostExe "& '$unRepo' -InstallDir '$dirF'; exit `$LASTEXITCODE" (New-Env @{})
        Report "$tag I7c" ($r.Code -eq 1 -and (Get-DirState $dirF) -eq $before -and $r.Text -match 'no manifest') "uninstall of a folder without a manifest: refused, nothing removed"
        # I7d uninstall refuses a path that goes through a link in a parent (not only a link at
        # the folder itself), like install.ps1. A folder with a manifest stands for an install.
        $lkReal = Join-Path $root 'LK-real'; $lkInst = Join-Path $lkReal 'inst'
        New-Item -ItemType Directory -Force -Path $lkInst | Out-Null
        [IO.File]::WriteAllText((Join-Path $lkInst $ManifestName), '{"installer":"WinUnionFs install.ps1","format":1,"state":"installed","version":"0.0.1","files":["winunionfs.exe"],"pathAdded":false}')
        Set-Content -LiteralPath (Join-Path $lkInst 'winunionfs.exe') -Value 'stands for the program'
        $lkLink = Join-Path $root 'LK-link'
        $null = New-Item -ItemType Junction -Path $lkLink -Target $lkReal
        $before = Get-DirState $lkReal
        try {
            $r = Invoke-Host $hostExe "& '$unRepo' -InstallDir '$(Join-Path $lkLink 'inst')'; exit `$LASTEXITCODE" (New-Env @{})
        } finally { [IO.Directory]::Delete($lkLink, $false) }
        Report "$tag I7d" ($r.Code -eq 1 -and $r.Text -match 'goes through a link' -and (Get-DirState $lkReal) -eq $before) "uninstall through a junction in a parent folder: refused (exit $($r.Code)), nothing removed"
        # I7e uninstall with an unknown option: a clear error, nothing removed.
        $r = Invoke-Host $hostExe "& '$unRepo' -InstallDir '$lkInst' -Bogus x; exit `$LASTEXITCODE" (New-Env @{})
        Report "$tag I7e" ($r.Code -eq 1 -and $r.Text -match 'Bogus' -and $r.Text -match 'Options: -InstallDir' -and (Get-DirState $lkReal) -eq $before) "uninstall with an unknown option: refused (exit $($r.Code)), nothing removed"

        # I8 dangerous install folders are refused before anything is downloaded.
        $bad = @([IO.Path]::GetPathRoot($env:SystemRoot), $env:SystemRoot, [Environment]::GetFolderPath('UserProfile'), $dirF)
        # One host process for the four folders (it saves time); each one is a separate install.
        $before = Get-DirState $dirF
        $list = ($bad | ForEach-Object { "'$_'" }) -join ','
        $r = Invoke-Host $hostExe "`$s = irm '$urlGood'; foreach (`$d in @($list)) { & ([scriptblock]::Create(`$s)) -InstallDir `$d -NoPathChange -BaseUrl '$base/good'; 'RESULT ' + `$LASTEXITCODE + ' ' + `$d }; exit 0" (New-Env @{})
        $wrong = @($bad | Where-Object { $r.Text -notmatch ('RESULT 1 ' + [regex]::Escape($_) + '(\r?\n|$)') })
        $refusedN = ([regex]::Matches($r.Text, 'Refused install folder')).Count
        Report "$tag I8" ($wrong.Count -eq 0 -and $refusedN -eq $bad.Count -and $r.Text -notmatch '==> Download' -and (Get-DirState $dirF) -eq $before) "refused: drive root, Windows folder, user profile, folder with foreign files ($refusedN of $($bad.Count)) $($wrong -join ', ')"
        # I8b -Force on the foreign folder: installs, overwrites only package files; uninstall
        # then removes only the listed files.
        Set-Content -LiteralPath (Join-Path $dirF 'keep.txt') -Value 'mine'
        $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirF' -NoPathChange -Force -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        $ok1 = $r.Code -eq 0 -and -not (Test-Installed $dirF $Version) -and (Test-Path (Join-Path $dirF 'keep.txt'))
        $r = Invoke-Host $hostExe "& '$(Join-Path $dirF 'uninstall.ps1')'; exit `$LASTEXITCODE" (New-Env @{})
        $leftF = @(Get-ChildItem -LiteralPath $dirF -Force | ForEach-Object { $_.Name })
        Report "$tag I8b" ($ok1 -and $r.Code -eq 0 -and ($leftF -join ',') -eq 'keep.txt') "-Force into a foreign folder, then uninstall: left $($leftF -join ',')"

        # I9 program in use: the install stops and changes nothing.
        $dirU = Join-Path $root 'U'
        $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirU' -NoPathChange -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        $mfU = Join-Path $dirU $ManifestName
        $mj = Get-Content -LiteralPath $mfU -Raw | ConvertFrom-Json; $mj.version = '0.0.1'
        [IO.File]::WriteAllText($mfU, ($mj | ConvertTo-Json))
        $before = Get-DirState $dirU
        $lock = [IO.File]::Open((Join-Path $dirU 'winunionfs.exe'), 'Open', 'Read', 'Read')
        try {
            $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirU' -NoPathChange -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        } finally { $lock.Close() }
        Report "$tag I9" ($r.Code -eq 1 -and $r.Text -match 'in use' -and (Get-DirState $dirU) -eq $before) "winunionfs.exe in use: exit $($r.Code), 'in use', nothing changed"

        # I10 a script that was cut off runs nothing. Every cut keeps the start of the file and
        # loses at least its last '}': at every 512th byte, and at each of the last 300 bytes.
        # One host process runs each cut text for real with iex, one after the other, with its
        # own install folder and temp folder; after each cut both must still be missing or empty.
        $full = [IO.File]::ReadAllText((Join-Path $Repo 'install.ps1'))
        $end = $full.TrimEnd().Length - 1
        $cuts = @(@(for ($c = 0; $c -lt $end - 300; $c += 512) { $c }) + @(($end - 300)..$end))
        $dirT = Join-Path $root 'T'
        $tmpT = Join-Path $root 'T-tmp'; New-Item -ItemType Directory -Force -Path $tmpT | Out-Null
        $cutList = Join-Path $root 'cuts.txt'
        [IO.File]::WriteAllText($cutList, ($cuts -join "`n"))
        $cmd = "`$t = [IO.File]::ReadAllText('$(Join-Path $Repo 'install.ps1')'); `$n = 0; " +
            "foreach (`$c in [IO.File]::ReadAllLines('$cutList')) { `$n++; try { `$t.Substring(0, [int]`$c) | iex } catch { `$null = `$_ }; " +
            "if ((Test-Path -LiteralPath '$dirT') -or @(Get-ChildItem -LiteralPath '$tmpT' -Force).Count) { 'RAN ' + `$c; break } }; 'CUTS DONE ' + `$n; exit 0"
        $r = Invoke-Host $hostExe $cmd (New-Env @{ WINUNIONFS_INSTALL_DIR = $dirT; WINUNIONFS_INSTALL_NO_PATH_CHANGE = '1'; WINUNIONFS_INSTALL_BASE_URL = "$base/good"; TEMP = $tmpT; TMP = $tmpT })
        $ranAt = [regex]::Match($r.Text, 'RAN (\d+)').Groups[1].Value
        $cutsOk = $r.Text -match "CUTS DONE $($cuts.Count)\b" -and -not $ranAt -and $r.Text -notmatch 'WinUnionFs installer' -and -not (Test-Path $dirT) -and @(Get-ChildItem -LiteralPath $tmpT -Force).Count -eq 0
        Report "$tag I10" $cutsOk "a cut-off script runs nothing and writes nothing: $($cuts.Count) cuts of $($full.Length) bytes run with iex (every 512th byte, the last 300 one by one) $(if ($ranAt) { "ran at $ranAt" })"
        if (-not $cutsOk -and -not $ranAt) { Write-Host $r.Text.Substring(0, [Math]::Min(2000, $r.Text.Length)) }

        # I11 a zip with an entry that points out of the folder (right checksum): stop, nothing installed.
        $dirZ = Join-Path $root 'Z'
        $r = Invoke-Host $hostExe "irm '$urlGood' | iex; exit `$LASTEXITCODE" (New-Env @{ WINUNIONFS_INSTALL_DIR = $dirZ; WINUNIONFS_INSTALL_NO_PATH_CHANGE = '1'; WINUNIONFS_INSTALL_BASE_URL = "$base/slip" })
        $slipped = @(Get-ChildItem -LiteralPath $Work -Recurse -Force -Filter 'slip-fwd.txt' -ErrorAction SilentlyContinue)
        Report "$tag I11" ($r.Code -eq 1 -and $r.Text -match 'unexpected entry' -and -not (Test-Path $dirZ) -and $slipped.Count -eq 0) "zip with '../../../slip-fwd.txt': exit $($r.Code), 'unexpected entry', nothing installed, nothing written outside"
        # I12 a damaged zip with the right checksum: a plain message, nothing installed.
        $r = Invoke-Host $hostExe "irm '$urlGood' | iex; exit `$LASTEXITCODE" (New-Env @{ WINUNIONFS_INSTALL_DIR = $dirZ; WINUNIONFS_INSTALL_NO_PATH_CHANGE = '1'; WINUNIONFS_INSTALL_BASE_URL = "$base/trunc" })
        Report "$tag I12" ($r.Code -eq 1 -and $r.Text -match 'is damaged and cannot be unpacked' -and -not (Test-Path $dirZ)) "damaged zip: exit $($r.Code), 'is damaged', nothing installed"
        # I13 execution policy Restricted (this process only): "irm | iex" still installs.
        $dirR = Join-Path $root 'R'
        $r = Invoke-Host $hostExe "irm '$urlGood' | iex; exit `$LASTEXITCODE" (New-Env @{ WINUNIONFS_INSTALL_DIR = $dirR; WINUNIONFS_INSTALL_NO_PATH_CHANGE = '1'; WINUNIONFS_INSTALL_BASE_URL = "$base/good" }) 'Restricted'
        $p = Test-Installed $dirR $Version
        Report "$tag I13" ($r.Code -eq 0 -and -not $p) "execution policy Restricted: 'irm | iex' installs (exit $($r.Code)) $p"
        if ($r.Code -ne 0) { Write-Host $r.Text }
        # I14 "irm | iex" in the scope of a caller: a) at a prompt, b) in a script run with -File
        # under Set-StrictMode -Version Latest and $ErrorActionPreference = 'Stop', c) in a script
        # run with & in -Command; in each also inside a function with its own parameters, $args,
        # StrictMode Latest and 'Stop'. The caller has variables with the names of all installer
        # parameters, its own parameters and $args, $Repo and the preferences. The install must
        # use only the environment variables (a real install, not a dry run, into the folder of
        # the environment), change no variable and no function of the caller, leave StrictMode
        # and the preferences of the caller as they were, never exit, and set $LASTEXITCODE to 0
        # on success (R1) and to 1 on a failure (R2, a release without a zip). The caller also
        # has $PSDefaultParameterValues for the options of the installer (another install
        # folder, a dry run, another version), $WhatIfPreference = $true, $ConfirmPreference =
        # 'Low', $InformationPreference = 'Stop' and $PSNativeCommandUseErrorActionPreference = $true: none of them may steer
        # the installer.
        $callerBody = @'
$Repo = 'caller-repo'
$ProgressPreference = 'Continue'
$PSDefaultParameterValues = @{ '*:InstallDir' = $env:CALLER_HIJACK_DIR; 'Install-WinUnionFs:DryRun' = $true; 'Install-WinUnionFs:Version' = '9.9.9' }
$WhatIfPreference = $true
$ConfirmPreference = 'Low'
$InformationPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ($env:CALLER_STRICT) { Set-StrictMode -Version Latest; $ErrorActionPreference = 'Stop' } else { $ErrorActionPreference = 'Continue' }
$skip = '^(\?|\^|\$|_|PSItem|Error|LASTEXITCODE|StackTrace|Matches|input|skip|s0|s1|c)$'
function Get-CallerState {
    $v = @(Get-Variable -Scope 1 | Where-Object { $_.Name -notmatch $skip } | Sort-Object Name | ForEach-Object { $_.Name + '=' + (@($_.Value) -join ',') })
    $f = @(Get-ChildItem -Path function: | Sort-Object Name | ForEach-Object { $_.Name })
    return (($v -join ';') + ' FUNCTIONS ' + ($f -join ','))
}
$s0 = Get-CallerState
$env:WINUNIONFS_INSTALL_DIR = $env:CALLER_OK_DIR; $env:WINUNIONFS_INSTALL_BASE_URL = $env:CALLER_GOOD
$global:LASTEXITCODE = 77
irm '__URL__' | iex
$c = $LASTEXITCODE
$s1 = Get-CallerState
"R1 code=$c same=$($s0 -ceq $s1)"
if ($s0 -cne $s1) { "R1 before: $s0"; "R1 after: $s1" }
function Test-InFunction {
    param([string]$Version, [string]$InstallDir, [switch]$DryRun, [switch]$Force)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $Repo = 'function-repo'
    $s0 = Get-CallerState
    $env:WINUNIONFS_INSTALL_DIR = $env:CALLER_FAIL_DIR; $env:WINUNIONFS_INSTALL_BASE_URL = $env:CALLER_BAD
    $global:LASTEXITCODE = 77
    irm '__URL__' | iex
    $c = $LASTEXITCODE
    $s1 = Get-CallerState
    "R2 code=$c same=$($s0 -ceq $s1)"
    if ($s0 -cne $s1) { "R2 before: $s0"; "R2 after: $s1" }
}
Test-InFunction -Version function-1 -InstallDir 'function dir' -DryRun -Force function-arg 'function arg 2'
$strict = 'off'; try { $null = $notDefinedAnywhere } catch { $strict = 'on' }
"R3 strict=$strict eap=$ErrorActionPreference progress=$ProgressPreference"
'END'
'@.Replace('__URL__', $urlGood)
        $wrapper = Join-Path $root 'setup machine.ps1'
        [IO.File]::WriteAllText($wrapper, "param([string]`$Version, [string]`$InstallDir, [string]`$BaseUrl, [switch]`$NoPathChange, [switch]`$SkipWinFsp, [switch]`$DryRun, [switch]`$Force)`n" + $callerBody)
        $callerArgs = @('-Version', 'caller-1', '-InstallDir', 'caller dir', '-BaseUrl', 'caller-url', '-NoPathChange', '-SkipWinFsp', '-DryRun', '-Force', 'caller-arg', 'caller arg 2')
        $promptText = "`$Version = 'prompt-1'; `$InstallDir = 'prompt dir'; `$BaseUrl = 'prompt-url'; `$NoPathChange = `$true; `$SkipWinFsp = `$true; `$DryRun = `$true; `$Force = `$true`n" + $callerBody
        $variants = @(
            @('a', 'at a prompt', @('-OutputFormat', 'Text', '-EncodedCommand',[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($promptText))), '', 'off eap=Continue'),
            @('b', 'script with -File, StrictMode Latest, Stop', (@('-File', $wrapper) + $callerArgs), '1', 'on eap=Stop'),
            @('c', 'script with & in -Command', @('-Command', "& '$wrapper' $(($callerArgs | ForEach-Object { if ($_ -match ' ') { "'$_'" } else { $_ } }) -join ' ')"), '', 'off eap=Continue')
        )
        foreach ($vr in $variants) {
            $dirW = Join-Path $root "W$($vr[0])"; $dirWF = Join-Path $root "WF$($vr[0])"; $dirWH = Join-Path $root "WH$($vr[0])"
            $r = Invoke-HostArgs $hostExe $vr[2] (New-Env @{ WINUNIONFS_INSTALL_NO_PATH_CHANGE = '1'; CALLER_OK_DIR = $dirW; CALLER_FAIL_DIR = $dirWF; CALLER_HIJACK_DIR = $dirWH; CALLER_GOOD = "$base/good"; CALLER_BAD = "$base/nozip"; CALLER_STRICT = $vr[3] })
            $p = Test-Installed $dirW $Version
            $ok = $r.Text -match 'R1 code=0 same=True' -and $r.Text -match 'R2 code=1 same=True' -and $r.Text -match "R3 strict=$($vr[4]) progress=Continue" -and $r.Text -match '(?m)^END$' -and -not $p -and -not (Test-Path $dirWF) -and -not (Test-Path $dirWH)
            Report "$tag I14$($vr[0])" $ok "'irm | iex' $($vr[1]): installed with the environment only, caller variables, functions, StrictMode and preferences unchanged, no exit, `$LASTEXITCODE 0 and 1 $p"
            if (-not $ok) { Write-Host $r.Text }
        }
        # I15 messages: a release that does not exist; no server at the address.
        $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -Version 9.9.9 -InstallDir '$dirZ' -NoPathChange -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        $deadPort = Get-FreePort
        $r2 = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirZ' -NoPathChange -BaseUrl 'http://127.0.0.1:$deadPort/x'; exit `$LASTEXITCODE" (New-Env @{})
        Report "$tag I15" ($r.Code -eq 1 -and $r.Text -match 'Release 9\.9\.9 was not found' -and $r2.Code -eq 1 -and $r2.Text -match 'Check the internet connection') "messages: 'Release 9.9.9 was not found', 'Check the internet connection'"
        # I16 WinUnionFs runs from the install folder: the message names the PID in the command.
        $dirP = Join-Path $root 'P'
        $null = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirP' -NoPathChange -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        Copy-Item -LiteralPath $sleeper -Destination (Join-Path $dirP 'winunionfs.exe') -Force
        $before = Get-DirState $dirP
        $proc = Start-Process -FilePath (Join-Path $dirP 'winunionfs.exe') -PassThru -WindowStyle Hidden
        try {
            $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirP' -NoPathChange -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        } finally { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue; $proc.WaitForExit(5000) | Out-Null }
        Report "$tag I16" ($r.Code -eq 1 -and $r.Text -match "winunionfs --stop $($proc.Id)\b" -and $r.Text -notmatch 'unmount\.ps1' -and (Get-DirState $dirP) -eq $before) "program running (PID $($proc.Id)): 'winunionfs --stop $($proc.Id)', nothing changed"
        # I17 a crash during the first copy: a rerun finishes the install; uninstall cleans up.
        $dirK = Join-Path $root 'K'
        $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirK' -NoPathChange -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{ WINUNIONFS_INSTALL_TEST_ABORT = 'copy' })
        $crashed = $r.Code -eq 9 -and (Test-Path -LiteralPath (Join-Path $dirK $ManifestName))
        $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirK' -NoPathChange -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        $p = Test-Installed $dirK $Version
        $dirK2 = Join-Path $root 'K2'
        $r2 = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirK2' -NoPathChange -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{ WINUNIONFS_INSTALL_TEST_ABORT = 'copy' })
        $r3 = Invoke-Host $hostExe "& '$unRepo' -InstallDir '$dirK2'; exit `$LASTEXITCODE" (New-Env @{})
        Report "$tag I17" ($crashed -and $r.Code -eq 0 -and -not $p -and $r2.Code -eq 9 -and $r3.Code -eq 0 -and -not (Test-Path -LiteralPath $dirK2)) "crash during the first copy: rerun installs (exit $($r.Code)) $p; uninstall removes all (exit $($r3.Code))"
        # I18 a crash right after the PATH change: uninstall still removes the entry.
        $dirK3 = Join-Path $root 'K3'
        $reg = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($pathKey)
        $reg.SetValue('Path', 'C:\Before', [Microsoft.Win32.RegistryValueKind]::ExpandString); $reg.Close()
        $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirK3' -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{ WINUNIONFS_INSTALL_TEST_ABORT = 'path' })
        $reg = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($pathKey); $pv1 = $reg.GetValue('Path', '', 'DoNotExpandEnvironmentNames'); $reg.Close()
        $r2 = Invoke-Host $hostExe "& '$unRepo' -InstallDir '$dirK3'; exit `$LASTEXITCODE" (New-Env @{})
        $reg = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($pathKey); $pv2 = $reg.GetValue('Path', '', 'DoNotExpandEnvironmentNames'); $reg.Close()
        Report "$tag I18" ($r.Code -eq 9 -and $pv1 -eq "C:\Before;$dirK3" -and $r2.Code -eq 0 -and $pv2 -eq 'C:\Before' -and -not (Test-Path -LiteralPath $dirK3)) "crash after the PATH change: uninstall removes the entry ('$pv2') and the folder"
        # I19 links planted at the temp names before an upgrade are removed, never written through.
        $dirL = Join-Path $root 'L'
        $null = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -Version $OldVersion -InstallDir '$dirL' -NoPathChange -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        $outside = Join-Path $root 'L-outside'; New-Item -ItemType Directory -Force -Path $outside | Out-Null
        Set-Content -LiteralPath (Join-Path $root 'L-victim.txt') -Value 'VICTIM'
        Set-Content -LiteralPath (Join-Path $root 'L-victim2.txt') -Value 'VICTIM2'
        $null = New-Item -ItemType HardLink -Path (Join-Path $dirL 'README.md.winunionfs-new') -Target (Join-Path $root 'L-victim.txt')
        $null = New-Item -ItemType HardLink -Path (Join-Path $dirL "$ManifestName.winunionfs-new") -Target (Join-Path $root 'L-victim2.txt')
        $null = New-Item -ItemType Junction -Path (Join-Path $dirL 'LICENSE.winunionfs-new') -Target $outside
        $null = New-Item -ItemType Junction -Path (Join-Path $dirL 'CHANGELOG.md.winunionfs-old') -Target $outside
        $r = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirL' -NoPathChange -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        $p = Test-Installed $dirL $Version
        $vOk = (Get-Content -LiteralPath (Join-Path $root 'L-victim.txt')) -eq 'VICTIM' -and (Get-Content -LiteralPath (Join-Path $root 'L-victim2.txt')) -eq 'VICTIM2'
        $outOk = @(Get-ChildItem -LiteralPath $outside -Force).Count -eq 0
        $noLink = -not ((Get-Item -LiteralPath (Join-Path $dirL 'README.md') -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -and -not ((Get-Item -LiteralPath (Join-Path $dirL 'LICENSE') -Force).PSIsContainer)
        Report "$tag I19" ($r.Code -eq 0 -and -not $p -and $vOk -and $outOk -and $noLink) "planted hard links and junctions at the temp names: upgrade ok (exit $($r.Code)), files outside unchanged $p"
        if ($r.Code -ne 0) { Write-Host $r.Text }
        # I20 uninstall ignores a PATH entry in the manifest that is not the install folder.
        $reg = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($pathKey)
        $reg.SetValue('Path', 'C:\keep1;C:\victim-entry;C:\keep2', [Microsoft.Win32.RegistryValueKind]::ExpandString); $reg.Close()
        $mfL = Join-Path $dirL $ManifestName
        $mj = Get-Content -LiteralPath $mfL -Raw | ConvertFrom-Json; $mj.pathAdded = $true; $mj.pathEntry = 'C:\victim-entry'
        [IO.File]::WriteAllText($mfL, ($mj | ConvertTo-Json))
        $r = Invoke-Host $hostExe "& '$unRepo' -InstallDir '$dirL'; exit `$LASTEXITCODE" (New-Env @{})
        $reg = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($pathKey); $pv = $reg.GetValue('Path', '', 'DoNotExpandEnvironmentNames'); $reg.Close()
        Report "$tag I20" ($r.Code -eq 0 -and $pv -eq 'C:\keep1;C:\victim-entry;C:\keep2' -and $r.Text -match 'It is ignored') "uninstall with an edited pathEntry: the other PATH entry stays ('$pv')"
        # I21 SHA256SUMS.txt with "./" before the name is accepted.
        $dirD2 = Join-Path $root 'D2'
        $r = Invoke-Host $hostExe "irm '$urlGood' | iex; exit `$LASTEXITCODE" (New-Env @{ WINUNIONFS_INSTALL_DIR = $dirD2; WINUNIONFS_INSTALL_NO_PATH_CHANGE = '1'; WINUNIONFS_INSTALL_BASE_URL = "$base/dotslash" })
        $p = Test-Installed $dirD2 $Version
        Report "$tag I21" ($r.Code -eq 0 -and -not $p) "SHA256SUMS.txt line '<hex>  ./name' is accepted (exit $($r.Code)) $p"
        # I22 the downloaded file with options: -File with a value with spaces ends with exit 0;
        # -File -DryRun changes nothing; an unknown option (-File, & form, script block form)
        # and a value without a name stop with exit 1 or $LASTEXITCODE 1 and install nothing.
        # A switch with a value works with -File too: -DryRun:$true is a dry run, and
        # -DryRun:$false with -NoPathChange:$true is a real install.
        $dl = Join-Path $root 'dl dir'; New-Item -ItemType Directory -Force -Path $dl | Out-Null
        $file = Join-Path $dl 'install.ps1'
        Copy-Item -LiteralPath (Join-Path $relNew 'install.ps1') -Destination $file
        $dirG = Join-Path $root 'G dir\Win Union'
        $r1 = Invoke-HostArgs $hostExe @('-File', $file, '-Version', $OldVersion, '-InstallDir', $dirG, '-NoPathChange', '-BaseUrl', "$base/good") (New-Env @{})
        $p = Test-Installed $dirG $OldVersion
        $dirH = Join-Path $root 'H'
        $r2 = Invoke-HostArgs $hostExe @('-File', $file, '-DryRun', '-InstallDir', $dirH, '-BaseUrl', "$base/good") (New-Env @{})
        $r3 = Invoke-HostArgs $hostExe @('-File', $file, '-InstallDir', $dirH, '-NoPathChange', '-Bogus', 'x', '-BaseUrl', "$base/good") (New-Env @{})
        $r4 = Invoke-Host $hostExe "& '$file' -InstallDir '$dirH' -NoPathChange -BaseUrl '$base/good' $Version; exit `$LASTEXITCODE" (New-Env @{})
        $r5 = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirH' -NoPathChange -Bogus -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        $bad = @(@($r3, $r4, $r5) | Where-Object { $_.Code -ne 1 -or $_.Text -notmatch 'Options: -Version' -or $_.Text -match '==> ' })
        $r6 = Invoke-HostArgs $hostExe @('-File', $file, '-DryRun:$true', '-InstallDir', $dirH, '-BaseUrl', "$base/good") (New-Env @{})
        $ok6 = $r6.Code -eq 0 -and $r6.Text -match 'Dry run done' -and -not (Test-Path $dirH)
        $dirG2 = Join-Path $root 'G2'
        $r7 = Invoke-HostArgs $hostExe @('-File', $file, '-Version', $OldVersion, '-DryRun:$false', '-NoPathChange:$true', '-InstallDir', $dirG2, '-BaseUrl', "$base/good") (New-Env @{})
        $p7 = Test-Installed $dirG2 $OldVersion
        # An empty -InstallDir is refused (it would fall back to the default folder without a word).
        $r8 = Invoke-Host $hostExe "& '$file' -InstallDir '' -DryRun -BaseUrl '$base/good'; exit `$LASTEXITCODE" (New-Env @{})
        $ok8 = $r8.Code -eq 1 -and $r8.Text -match '-InstallDir is empty' -and $r8.Text -notmatch 'Dry run done'
        $ok = $r1.Code -eq 0 -and -not $p -and $r2.Code -eq 0 -and $r2.Text -match 'Dry run done' -and $bad.Count -eq 0 -and -not (Test-Path $dirH) -and $r3.Text -match 'Bogus' -and $r5.Text -match 'Bogus' -and $ok6 -and $r7.Code -eq 0 -and -not $p7 -and $ok8
        Report "$tag I22" $ok "-File with options: exit $($r1.Code) $p; -File -DryRun: exit $($r2.Code); unknown option or a value without a name: exit $($r3.Code), $($r4.Code), $($r5.Code), nothing installed; -File -DryRun:`$true: exit $($r6.Code); -File -DryRun:`$false -NoPathChange:`$true: exit $($r7.Code) $p7; empty -InstallDir: exit $($r8.Code)"
        if (-not $ok) { foreach ($x in @($r1, $r2, $r3, $r4, $r5, $r6, $r7, $r8)) { Write-Host "--- exit $($x.Code)"; Write-Host $x.Text } }
        # I23 an upgrade from a release without THIRD-PARTY-LICENSES.txt to one with it: the
        # new file is installed and listed in the manifest. Then back to the release without it:
        # the file is removed. Then uninstall removes the rest.
        $dirN = Join-Path $root 'N'
        $r1 = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -Version $OldVersion -InstallDir '$dirN' -NoPathChange -BaseUrl '$base/nolic'; exit `$LASTEXITCODE" (New-Env @{})
        $m1 = @(); try { $m1 = @((Get-Content -LiteralPath (Join-Path $dirN $ManifestName) -Raw | ConvertFrom-Json).files) } catch { $m1 = @() }
        $before23 = $r1.Code -eq 0 -and $m1.Count -eq 6 -and $m1 -notcontains 'THIRD-PARTY-LICENSES.txt' -and -not (Test-Path -LiteralPath (Join-Path $dirN 'THIRD-PARTY-LICENSES.txt'))
        $r2 = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -InstallDir '$dirN' -NoPathChange -BaseUrl '$base/nolic'; exit `$LASTEXITCODE" (New-Env @{})
        $p = Test-Installed $dirN $Version
        $licSame = (Test-Path -LiteralPath (Join-Path $dirN 'THIRD-PARTY-LICENSES.txt')) -and (Get-FileHash -LiteralPath (Join-Path $dirN 'THIRD-PARTY-LICENSES.txt')).Hash -eq (Get-FileHash -LiteralPath (Join-Path $Repo 'THIRD-PARTY-LICENSES.txt')).Hash
        # Back to the release without the file (a downgrade): the file goes, the manifest lists 6 files.
        $r2b = Invoke-Host $hostExe "& ([scriptblock]::Create((irm '$urlGood'))) -Version $OldVersion -InstallDir '$dirN' -NoPathChange -BaseUrl '$base/nolic'; exit `$LASTEXITCODE" (New-Env @{})
        $m2b = @(); $v2b = ''
        try { $j2b = Get-Content -LiteralPath (Join-Path $dirN $ManifestName) -Raw | ConvertFrom-Json; $m2b = @($j2b.files); $v2b = [string]$j2b.version } catch { $m2b = @() }
        $down23 = $r2b.Code -eq 0 -and $v2b -eq $OldVersion -and $m2b.Count -eq 6 -and $m2b -notcontains 'THIRD-PARTY-LICENSES.txt' -and -not (Test-Path -LiteralPath (Join-Path $dirN 'THIRD-PARTY-LICENSES.txt'))
        $r3 = Invoke-Host $hostExe "& '$(Join-Path $dirN 'uninstall.ps1')'; exit `$LASTEXITCODE" (New-Env @{})
        Report "$tag I23" ($before23 -and $r2.Code -eq 0 -and -not $p -and $licSame -and $down23 -and $r3.Code -eq 0 -and -not (Test-Path -LiteralPath $dirN)) "upgrade from $OldVersion without THIRD-PARTY-LICENSES.txt ($($m1.Count) files, exit $($r1.Code)) to $Version with it (exit $($r2.Code)) $p; back to $OldVersion removes it ($($m2b.Count) files, exit $($r2b.Code)); uninstall removes all (exit $($r3.Code))"
        if (-not ($r2.Code -eq 0 -and -not $p -and $down23)) { Write-Host $r1.Text; Write-Host $r2.Text; Write-Host $r2b.Text }

        # Unit-level checks in this host.
        $u = Invoke-Native { & $hostExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'unit.ps1') -Repo $Repo -Work (Join-Path $root 'unit') -Tag $tag -TestKey "$RunKey\unit-$tag" 2>&1 } | ForEach-Object { [string]$_ }
        foreach ($line in $u) {
            Write-Host $line
            if ($line -match '^PASS ') { $script:passed++ } elseif ($line -match '^FAIL ') { $script:failed++ }
        }
        if ($LASTEXITCODE -ne 0 -and -not ($u -match '^FAIL ')) { Report "$tag U" $false "unit.ps1 exit $LASTEXITCODE" }

        # The test key of this host goes.
        [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($pathKey, $false)
    }
} catch {
    Report 'setup' $false "unexpected error: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
} finally {
    if ($server) {
        Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue
        Write-Host "web server stopped (PID $($server.Id))"
    }
    try {
        [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($RunKey, $false)
        $rk = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($TestKeyRoot)
        if ($rk) {
            $n = $rk.SubKeyCount + $rk.ValueCount; $rk.Close()
            if ($n -eq 0) { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKey($TestKeyRoot, $false) }
        }
    } catch { Write-Host "note: could not remove HKCU\$RunKey" }
}

Report 'ENV' ((Get-UserEnvPath) -ceq $envPathBefore) 'HKCU\Environment Path is the same as before the test'
if (-not $Keep -and $script:failed -eq 0) { Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue }
$secs = [int]((Get-Date) - $started).TotalSeconds
Write-Host "install tests: $($script:passed) passed, $($script:failed) failed, $secs s"
if ($script:failed -gt 0) { exit 1 }
exit 0

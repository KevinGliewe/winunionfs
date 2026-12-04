# install.ps1 - installs WinUnionFs for the current user.
#
# WinUnionFs is a union file system for Windows. It needs WinFsp 2.x. This script:
#   1. checks Windows (10 or later, x64) and PowerShell (5.1 or 7);
#   2. looks for WinFsp 2.x. When it is missing or too old, it downloads the official WinFsp
#      setup (pinned URL and SHA-256) and starts it. Windows then asks you for administrator
#      consent (UAC), because WinFsp installs a driver;
#   3. downloads winunionfs-<version>-windows-x64.zip and SHA256SUMS.txt from the GitHub release,
#      checks the SHA-256 of the zip and stops on a mismatch;
#   4. copies the files to %LOCALAPPDATA%\Programs\WinUnionFs (no administrator rights);
#   5. adds that folder to the PATH of the current user;
#   6. runs winunionfs.exe once to show that it starts.
#
# Use (Windows PowerShell 5.1 or PowerShell 7):
#   irm https://github.com/KevinGliewe/winunionfs/releases/latest/download/install.ps1 | iex
#   & ([scriptblock]::Create((irm https://github.com/KevinGliewe/winunionfs/releases/latest/download/install.ps1))) -Version 0.2.0 -NoPathChange
#   powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -DryRun
#
# Parameters (each one also as an environment variable; a parameter wins). "irm | iex" takes no
# parameters; it reads only the environment variables:
#   -Version X.Y.Z      a fixed release instead of the latest      WINUNIONFS_INSTALL_VERSION
#   -InstallDir PATH    the install folder                         WINUNIONFS_INSTALL_DIR
#   -BaseUrl URL        where the releases are (mirrors, tests)    WINUNIONFS_INSTALL_BASE_URL
#   -NoPathChange       do not change PATH                         WINUNIONFS_INSTALL_NO_PATH_CHANGE=1
#   -SkipWinFsp         do not check or install WinFsp             WINUNIONFS_INSTALL_SKIP_WINFSP=1
#   -DryRun             print the steps and change nothing         WINUNIONFS_INSTALL_DRY_RUN=1
#   -Force              use a folder that has files but no manifest of this installer
#                       (it then overwrites only the files of the package)
#
# Test hooks (for tests\install only): WINUNIONFS_INSTALL_TEST_WINFSP=missing makes the WinFsp
# check report "missing"; it works only with -DryRun. WINUNIONFS_INSTALL_TEST_PATH_KEY=
# Software\WinUnionFs-Test\... makes the PATH step use that key below HKCU instead of
# HKCU\Environment. WINUNIONFS_INSTALL_TEST_ABORT=copy|path stops the process in the middle of
# the install (like a crash); it works only together with WINUNIONFS_INSTALL_TEST_PATH_KEY.
#
# The whole script is one statement "& { ... }" with no parameter block at the top:
#  - A download that was cut off at any point does not parse, so it runs nothing.
#  - Under "irm | iex" the text runs in the scope of the caller. The statement only opens a new
#    child scope, so it leaves no variable, function or setting in the caller's scope. It does
#    not read the caller's parameters or $args, and it never calls exit. It sets the global
#    $LASTEXITCODE to 0 on success and to 1 on a failure.
#  - When this file runs as a script file or in the script block form, its own arguments are
#    the options. An unknown option stops it with a clear error before anything is done. A
#    script file ends with exit 0 on success and exit 1 on a failure.
#
# Copyright (C) 2026 the WinUnionFs authors. GNU General Public License version 3.
#
# @relation(REQ-INST-01, REQ-INST-02, REQ-INST-03, REQ-INST-04, REQ-INST-06, REQ-INST-07, scope=file)
& {
    Set-StrictMode -Version 2.0
    $ErrorActionPreference = 'Stop'
    # Under "irm | iex" the settings of the caller reach this scope. These local values keep
    # them from steering this script: default parameter values (they could set an option),
    # WhatIf and Confirm (they would stop the file steps), the rule that turns the exit
    # code of a program into an error, and the settings of the message streams (with 'Stop'
    # or 'Inquire' a message would end the script).
    $PSDefaultParameterValues = @{}
    $WhatIfPreference = $false
    $ConfirmPreference = 'High'
    $PSNativeCommandUseErrorActionPreference = $false
    $InformationPreference = 'Continue'
    $WarningPreference = 'Continue'
    $VerbosePreference = 'SilentlyContinue'
    $DebugPreference = 'SilentlyContinue'

    # The installer. Its parameters come from the arguments of this file (see the end).
    function Install-WinUnionFs {
        [CmdletBinding(PositionalBinding = $false)]
        param(
            [string]$Version,
            [string]$InstallDir,
            [string]$BaseUrl,
            [switch]$NoPathChange,
            [switch]$SkipWinFsp,
            [switch]$DryRun,
            [switch]$Force
        )
        Set-StrictMode -Version 2.0
        $ErrorActionPreference = 'Stop'
        # The progress bar makes downloads in Windows PowerShell 5.1 very slow.
        $ProgressPreference = 'SilentlyContinue'

        # ---- Settings. The repository: the one place to change when the project moves. ----
        $Repo = 'KevinGliewe/winunionfs'
        # The WinFsp setup: the same URL and SHA-256 as in .github\workflows\ci.yml (a test in
        # tests\install checks that the two agree).
        $WinFspMsiUrl = 'https://github.com/winfsp/winfsp/releases/download/v2.2/winfsp-2.2.26323.msi'
        $WinFspMsiSha256 = '36CE01F9EEDBBE6842B7FB4BEDC79D7D4F71983E8ACEB6877B46A07B331C7E19'
        $WinFspMinVersion = [version]'2.0'
        $WinFspRegKey = 'HKLM:\SOFTWARE\WOW6432Node\WinFsp'
        $ManifestName = '.winunionfs-install.json'
        $ExeName = 'winunionfs.exe'

        # ---- Output ----
        function Write-Step([string]$Text) { Write-Host "==> $Text" -ForegroundColor Cyan }
        function Write-Info([string]$Text) { Write-Host "    $Text" }
        function Write-Warn([string]$Text) { Write-Host "    WARNING: $Text" -ForegroundColor Yellow }

        # ---- Settings from parameters and environment variables ----
        function Get-EnvSetting([string]$Name) {
            $v = [Environment]::GetEnvironmentVariable("WINUNIONFS_INSTALL_$Name", 'Process')
            if ($null -eq $v) { return '' }
            return $v.Trim()
        }
        function Test-EnvFlag([string]$Name) {
            return (Get-EnvSetting $Name) -match '^(1|true|yes|on)$'
        }

        # ---- Versions ----
        # Compares two release versions X.Y.Z[-suffix]. Returns -1, 0 or 1. A version with a
        # suffix is older than the same version without one.
        function Compare-ReleaseVersion([string]$A, [string]$B) {
            $ma = [regex]::Match($A, '^(\d+)\.(\d+)\.(\d+)(?:-(.+))?$')
            $mb = [regex]::Match($B, '^(\d+)\.(\d+)\.(\d+)(?:-(.+))?$')
            if (-not $ma.Success -or -not $mb.Success) { throw "not a version: '$A' or '$B'" }
            for ($i = 1; $i -le 3; $i++) {
                $x = [long]$ma.Groups[$i].Value; $y = [long]$mb.Groups[$i].Value
                if ($x -lt $y) { return -1 }
                if ($x -gt $y) { return 1 }
            }
            $sa = $ma.Groups[4].Value; $sb = $mb.Groups[4].Value
            if ($sa -eq $sb) { return 0 }
            if ($sa -eq '') { return 1 }
            if ($sb -eq '') { return -1 }
            return [Math]::Sign([string]::CompareOrdinal($sa, $sb))
        }
        function Test-ReleaseVersion([string]$V) { return $V -match '^\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?$' }

        # ---- WinFsp ----
        # Finds WinFsp through its registry key (value InstallDir) and bin\winfsp-x64.dll. Returns
        # Found, Ok (found and at least the minimum version), Dir, Dll, Version and Reason.
        function Get-WinFspState([string]$RegKey, [version]$MinVersion) {
            $state = [pscustomobject]@{ Found = $false; Ok = $false; Dir = ''; Dll = ''; Version = $null; Reason = '' }
            $dir = $null
            try {
                $p = Get-ItemProperty -LiteralPath $RegKey -Name InstallDir -ErrorAction Stop
                $dir = [string]$p.InstallDir
            } catch { $dir = $null }
            if (-not $dir) { $state.Reason = 'WinFsp is not installed (no registry value InstallDir).'; return $state }
            $state.Dir = $dir
            $dll = Join-Path $dir 'bin\winfsp-x64.dll'
            $state.Dll = $dll
            if (-not (Test-Path -LiteralPath $dll -PathType Leaf)) {
                $state.Reason = "WinFsp is registered, but $dll is missing."
                return $state
            }
            $state.Found = $true
            $vi = (Get-Item -LiteralPath $dll).VersionInfo
            $v = [version]::new($vi.FileMajorPart, $vi.FileMinorPart, $vi.FileBuildPart)
            $state.Version = $v
            if ($v.Major -eq 0) {
                $state.Reason = "The version of $dll cannot be read."
            } elseif ($v -lt $MinVersion) {
                $state.Reason = "WinFsp $v is too old; WinUnionFs needs $MinVersion or later."
            } else {
                $state.Ok = $true
            }
            return $state
        }
        # Opens a file so that nobody can change, rename or delete it while the handle is open
        # (other programs can still read it), and checks its SHA-256 from that handle. Returns the
        # open stream; the caller closes it. Throws (and closes it) on a wrong SHA-256.
        function Open-VerifiedFile([string]$Path, [string]$Sha256) {
            $s = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
            $h = ''
            try {
                $sha = [Security.Cryptography.SHA256]::Create()
                try { $h = -join @($sha.ComputeHash($s) | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
            } catch { $s.Dispose(); throw }
            if ($h -ne $Sha256.ToLowerInvariant()) {
                $s.Dispose()
                throw "$([IO.Path]::GetFileName($Path)) has SHA-256 $h, expected $($Sha256.ToLowerInvariant())."
            }
            $s.Position = 0
            return $s
        }

        # ---- Install folder ----
        function Get-FullPathNoSlash([string]$P) {
            $f = [IO.Path]::GetFullPath($P)
            $root = [IO.Path]::GetPathRoot($f)
            if ($f.Length -gt $root.Length) { $f = $f.TrimEnd('\', '/') }
            return $f
        }
        # Returns 'none', 'file' (a file, a hard link or a file link), 'link' (a folder link or
        # junction) or 'dir' (a real folder). It never follows a link.
        function Get-EntryKind([string]$P) {
            $fi = [IO.FileInfo]::new($P)
            $fi.Refresh()
            $a = [int]$fi.Attributes
            if ($a -eq -1) { return 'none' }
            if ($a -band [int][IO.FileAttributes]::Directory) {
                if ($a -band [int][IO.FileAttributes]::ReparsePoint) { return 'link' }
                return 'dir'
            }
            return 'file'
        }
        # Removes one name of the installer: a file, a hard link or a link. It never follows a
        # link and never removes a real folder (it throws then).
        function Remove-OwnEntry([string]$P) {
            $k = Get-EntryKind $P
            if ($k -eq 'none') { return $false }
            if ($k -eq 'dir') { throw "$P is a folder; the installer does not remove it." }
            # A virus scanner may hold a new file for a moment; try again for up to 2 s.
            for ($i = 0; ; $i++) {
                try {
                    if ($k -eq 'link') { [IO.Directory]::Delete($P, $false) } else { [IO.File]::Delete($P) }
                    return $true
                } catch {
                    if ($i -ge 9) { throw }
                    Start-Sleep -Milliseconds 200
                }
            }
        }
        # Returns the first part of the path (the path itself or a parent) that is a link
        # (reparse point), or ''.
        function Get-LinkInPath([string]$Full) {
            $p = $Full
            while ($p) {
                $fi = [IO.FileInfo]::new($p)
                $fi.Refresh()
                $a = [int]$fi.Attributes
                if ($a -ne -1 -and ($a -band [int][IO.FileAttributes]::ReparsePoint)) { return $p }
                $parent = [IO.Path]::GetDirectoryName($p)
                if (-not $parent -or $parent -eq $p) { break }
                $p = $parent
            }
            return ''
        }
        # Returns the accounts other than the current user, SYSTEM and Administrators that may
        # write to the folder. With $ForNewChild, it looks at what a new folder below it inherits.
        function Get-OtherWriters([string]$Path, [bool]$ForNewChild) {
            $di = [IO.DirectoryInfo]::new($Path)
            if ($di.PSObject.Methods['GetAccessControl']) { $acl = $di.GetAccessControl() }
            else { $acl = [IO.FileSystemAclExtensions]::GetAccessControl($di) }
            $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            # The user, SYSTEM, Administrators, CREATOR OWNER, OWNER RIGHTS, TrustedInstaller.
            $trusted = @($me, 'S-1-5-18', 'S-1-5-32-544', 'S-1-3-0', 'S-1-3-4',
                'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
            # WriteData, AppendData, DeleteSubdirectoriesAndFiles, Delete, ChangePermissions,
            # TakeOwnership, GENERIC_ALL, GENERIC_WRITE.
            $writeMask = 0x2 -bor 0x4 -bor 0x40 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000 -bor 0x40000000
            $who = @()
            foreach ($r in @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))) {
                if ([string]$r.AccessControlType -ne 'Allow') { continue }
                if ($ForNewChild) {
                    if (-not ([int]$r.InheritanceFlags -band 1)) { continue }   # ContainerInherit
                } elseif ([int]$r.PropagationFlags -band 2) { continue }          # InheritOnly
                if (-not ([long][int]$r.FileSystemRights -band $writeMask)) { continue }
                $sid = $r.IdentityReference.Value
                if ($trusted -contains $sid) { continue }
                $name = $sid
                try { $name = $r.IdentityReference.Translate([Security.Principal.NTAccount]).Value } catch { $name = $sid }
                if ($who -notcontains $name) { $who += $name }
            }
            return $who
        }
        # Returns why a folder must not be the install folder, or '' when it may be used.
        function Get-InstallDirProblem([string]$Dir, [string]$Manifest, [bool]$AllowForeign) {
            if (-not $Dir) { return 'No install folder was given.' }
            if ($Dir -match '^[\\/]{2}') {
                return "'$Dir' is a network or device path (\\...). Use a folder on a local drive, for example C:\Tools\WinUnionFs."
            }
            # "C:" and "C:dir" are relative to the current folder of drive C:, so they are refused too.
            if ($Dir -notmatch '^[A-Za-z]:[\\/]') { return "'$Dir' is not a full path with a drive letter, such as C:\Tools\WinUnionFs." }
            if ($Dir.IndexOf(':', 2) -ge 0) { return "'$Dir' has a ':' after the drive letter." }
            if ($Dir -match '[;%]') { return "'$Dir' contains ';' or '%'. These characters break the PATH value. Choose another folder name." }
            $full = Get-FullPathNoSlash $Dir
            if ($full -notmatch '^[A-Za-z]:\\') { return "'$Dir' is not a full path with a drive letter." }
            if ($full -eq [IO.Path]::GetPathRoot($full)) { return "'$full' is a drive root." }
            if ($Dir -match '~\d' -or $full -match '~\d') { return "'$Dir' looks like a short (8.3) name. Use the long folder name." }
            $win = Get-FullPathNoSlash ([Environment]::GetFolderPath('Windows'))
            if ($win -and ($full -ieq $win -or $full.StartsWith($win + '\', [StringComparison]::OrdinalIgnoreCase))) {
                return "'$full' is the Windows folder or a folder in it."
            }
            $special = @('UserProfile', 'LocalApplicationData', 'ApplicationData', 'ProgramFiles',
                'ProgramFilesX86', 'Desktop', 'MyDocuments', 'CommonApplicationData')
            foreach ($s in $special) {
                $sp = [Environment]::GetFolderPath($s)
                if ($sp -and $full -ieq (Get-FullPathNoSlash $sp)) { return "'$full' is a folder of the system or of the user ($s)." }
            }
            $temp = Get-FullPathNoSlash ([IO.Path]::GetTempPath())
            if ($full -ieq $temp) { return "'$full' is the temp folder." }
            $la = [Environment]::GetFolderPath('LocalApplicationData')
            if ($la -and $full -ieq (Get-FullPathNoSlash (Join-Path $la 'Programs'))) { return "'$full' is the folder of all user programs." }
            # A link in the path could point anywhere, also to a folder that is refused above.
            $link = Get-LinkInPath $full
            if ($link) { return "'$full' goes through a link (reparse point): '$link'. Use the real folder." }
            $kind = Get-EntryKind $full
            if ($kind -eq 'file') { return "'$full' is a file." }
            # Others must not be able to change a program folder that goes on your PATH.
            if ($kind -eq 'dir') {
                $who = @(Get-OtherWriters $full $false)
                $what = "'$full'"
            } else {
                $p = [IO.Path]::GetDirectoryName($full)
                while ($p -and (Get-EntryKind $p) -eq 'none') { $p = [IO.Path]::GetDirectoryName($p) }
                $who = @(); if ($p) { $who = @(Get-OtherWriters $p $true) }
                $what = "a new folder in '$p'"
            }
            if ($who.Count -gt 0) {
                return "other accounts may change files in $what ($($who -join ', ')). A program folder on your PATH must be writable only by you and the administrators. Use a folder in your user profile, for example the default folder."
            }
            if ($kind -eq 'dir') {
                $entries = @(Get-ChildItem -LiteralPath $full -Force)
                if ($entries.Count -gt 0) {
                    $m = Read-InstallManifest (Join-Path $full $Manifest)
                    if ($null -eq $m -and -not $AllowForeign) {
                        return "'$full' has files, but no manifest of this installer ($Manifest). Choose an empty or new folder, or use -Force (it then overwrites only the files of the package)."
                    }
                }
            }
            return ''
        }
        # Reads the manifest. Returns $null when it is missing or not one of this installer.
        function Read-InstallManifest([string]$Path) {
            if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
            try { $m = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json } catch { return $null }
            if ($null -eq $m) { return $null }
            $names = @($m.PSObject.Properties | ForEach-Object { $_.Name })
            if ($names -notcontains 'installer' -or $m.installer -ne 'WinUnionFs install.ps1') { return $null }
            if ($names -notcontains 'files') { return $null }
            foreach ($f in @($m.files)) {
                if ([string]$f -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { return $null }
            }
            return $m
        }
        # Writes the manifest through a new temp file, so that a crash leaves the old or the new one.
        function Write-InstallManifest([string]$Dir, [System.Collections.IDictionary]$Data) {
            $mpath = Join-Path $Dir $ManifestName
            $tmp = "$mpath.winunionfs-new"
            $null = Remove-OwnEntry $tmp
            $bytes = [Text.UTF8Encoding]::new($false).GetBytes(($Data | ConvertTo-Json))
            $fs = [IO.File]::Open($tmp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
            if ((Get-EntryKind $mpath) -eq 'file') { [IO.File]::Replace($tmp, $mpath, [NullString]::Value) } else { [IO.File]::Move($tmp, $mpath) }
        }

        # ---- PATH of the current user ----
        function Get-NormalPathEntry([string]$E) {
            $x = [Environment]::ExpandEnvironmentVariables($E.Trim().Trim('"'))
            if ($x.Length -gt 3) { $x = $x.TrimEnd('\') }
            return $x
        }
        function Test-PathValueHas([string]$Value, [string]$Dir) {
            $want = Get-NormalPathEntry $Dir
            foreach ($e in ($Value -split ';')) {
                if ($e.Trim() -and (Get-NormalPathEntry $e) -ieq $want) { return $true }
            }
            return $false
        }
        # Returns the PATH value with Dir added at the end (unchanged when it is there already).
        function Add-PathValueEntry([string]$Value, [string]$Dir) {
            if (Test-PathValueHas $Value $Dir) { return $Value }
            if (-not $Value) { return $Dir }
            return $Value.TrimEnd(';') + ';' + $Dir
        }
        # Returns the PATH value without Dir (each entry equal to Dir is removed; the rest stays).
        function Remove-PathValueEntry([string]$Value, [string]$Dir) {
            $want = Get-NormalPathEntry $Dir
            $keep = @($Value -split ';' | Where-Object { -not ($_.Trim() -and (Get-NormalPathEntry $_) -ieq $want) })
            return ($keep -join ';')
        }
        # Returns the value Path of HKCU\<KeyPath> as it is stored (no %VAR% expanded), or ''.
        function Get-UserPathValue([string]$KeyPath) {
            $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($KeyPath)
            if ($null -eq $key) { return '' }
            try { return [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } finally { $key.Close() }
        }
        # Adds or removes Dir in the value Path of HKCU\<KeyPath>. Keeps the value type (REG_SZ or
        # REG_EXPAND_SZ). Returns $true when the value changed.
        function Set-UserPathEntry([string]$KeyPath, [string]$Dir, [bool]$Remove) {
            $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($KeyPath)
            try {
                $names = @($key.GetValueNames())
                $old = ''
                $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
                if ($names -contains 'Path') {
                    $old = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                    $kind = $key.GetValueKind('Path')
                }
                if ($Remove) { $new = Remove-PathValueEntry $old $Dir } else { $new = Add-PathValueEntry $old $Dir }
                if ($new -ceq $old) { return $false }
                $key.SetValue('Path', $new, $kind)
                return $true
            } finally { $key.Close() }
        }
        function Get-PathKey {
            $k = Get-EnvSetting 'TEST_PATH_KEY'
            if (-not $k) { return 'Environment' }
            if ($k -notmatch '^Software\\WinUnionFs-Test(\\[A-Za-z0-9_-][A-Za-z0-9 ._-]*)*$') {
                throw "WINUNIONFS_INSTALL_TEST_PATH_KEY must be below Software\WinUnionFs-Test, not '$k'."
            }
            return $k
        }
        # Tells running programs (Explorer) that the environment changed, so new terminals see PATH.
        function Send-EnvironmentChange {
            try {
                if (-not ('WinUnionFsInstall.NativeMethods' -as [type])) {
                    Add-Type -Namespace WinUnionFsInstall -Name NativeMethods -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@
                }
                $r = [UIntPtr]::Zero
                # HWND_BROADCAST, WM_SETTINGCHANGE, SMTO_ABORTIFHUNG, 5 s
                [void][WinUnionFsInstall.NativeMethods]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$r)
            } catch {
                Write-Warn 'Could not tell Windows that PATH changed. Sign out and in again if a new terminal does not find winunionfs.'
            }
        }

        # ---- Files ----
        function Get-RunningPids([string]$ExePath) {
            $pids = @()
            foreach ($p in @(Get-Process -Name 'winunionfs' -ErrorAction SilentlyContinue)) {
                $path = $null
                try { $path = $p.Path } catch { $path = $null }
                if ($path -and $path -ieq $ExePath) { $pids += $p.Id }
            }
            return $pids
        }
        function Test-FileLocked([string]$Path) {
            if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
            try {
                $s = [IO.File]::Open($Path, 'Open', 'ReadWrite', 'None')
                $s.Close()
                return $false
            } catch { return $true }
        }
        # Downloads Url to OutFile. NotFound: the message for HTTP 404 (empty: a general message).
        function Get-Download([string]$Url, [string]$OutFile, [string]$NotFound) {
            Write-Info "download $Url"
            try {
                Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing -TimeoutSec 300
            } catch {
                $err = $_
                $code = 0
                try { $code = [int]$err.Exception.Response.StatusCode } catch { $code = 0 }
                if ($code -eq 404 -and $NotFound) { throw $NotFound }
                if ($code -gt 0) { throw "The download of $Url failed: HTTP $code. Try again later." }
                throw "The download of $Url failed: $($err.Exception.Message) Check the internet connection and the proxy settings, then try again."
            }
        }
        # Not Get-FileHash: in Windows PowerShell 5.1 it is a script function of a module, and
        # a module reads $WhatIfPreference of the session, not the value of this script.
        function Get-Sha256([string]$Path) {
            $s = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
            try {
                $sha = [Security.Cryptography.SHA256]::Create()
                try { return (-join @($sha.ComputeHash($s) | ForEach-Object { $_.ToString('x2') })) } finally { $sha.Dispose() }
            } finally { $s.Dispose() }
        }
        # Unpacks the release zip into Dest without a script module (Expand-Archive needs one, and
        # a policy can block it). Only plain file names are allowed; anything else stops the install.
        function Expand-ReleaseZip([string]$Zip, [string]$Dest) {
            $zipName = [IO.Path]::GetFileName($Zip)
            Add-Type -AssemblyName System.IO.Compression
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            try { $za = [IO.Compression.ZipFile]::OpenRead($Zip) } catch {
                $why = $_.Exception.Message; if ($why) { $why = " ($why)" }
                throw "The zip $zipName is damaged and cannot be unpacked$why. Nothing was installed. Try again later, or report it to the project."
            }
            try {
                $seen = @{}
                foreach ($e in @($za.Entries)) {
                    $n = [string]$e.FullName
                    if ($n -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*\z' -or $n -eq $ManifestName -or $n -match '\.winunionfs-(new|old)$' -or $seen.ContainsKey($n.ToLowerInvariant())) {
                        throw "The zip $zipName holds an unexpected entry '$n'. Nothing was installed."
                    }
                    $seen[$n.ToLowerInvariant()] = $true
                }
                New-Item -ItemType Directory -Path $Dest | Out-Null
                try {
                    foreach ($e in @($za.Entries)) {
                        $out = [IO.File]::Open((Join-Path $Dest $e.FullName), [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                        try {
                            $in = $e.Open()
                            try { $in.CopyTo($out) } finally { $in.Dispose() }
                        } finally { $out.Dispose() }
                    }
                } catch {
                    $why = $_.Exception.Message; if ($why) { $why = " ($why)" }
                    throw "The zip $zipName is damaged and cannot be unpacked$why. Nothing was installed. Try again later, or report it to the project."
                }
            } finally { $za.Dispose() }
        }

        # ---- Main ----
        $work = $null
        $filesInstalled = $false
        $msiLock = $null
        try {
            Write-Host 'WinUnionFs installer'

            if ($PSBoundParameters.ContainsKey('InstallDir') -and -not $InstallDir.Trim()) { throw 'The option -InstallDir is empty. Give a full path, or leave the option out.' }
            # Settings: a parameter wins over the environment variable.
            if (-not $Version) { $Version = Get-EnvSetting 'VERSION' }
            if (-not $InstallDir) { $InstallDir = Get-EnvSetting 'DIR' }
            if (-not $BaseUrl) { $BaseUrl = Get-EnvSetting 'BASE_URL' }
            if (-not $NoPathChange) { $NoPathChange = [switch](Test-EnvFlag 'NO_PATH_CHANGE') }
            if (-not $SkipWinFsp) { $SkipWinFsp = [switch](Test-EnvFlag 'SKIP_WINFSP') }
            if (-not $DryRun) { $DryRun = [switch](Test-EnvFlag 'DRY_RUN') }
            $testWinFsp = Get-EnvSetting 'TEST_WINFSP'
            if ($testWinFsp -and $testWinFsp -ne 'missing') { throw "WINUNIONFS_INSTALL_TEST_WINFSP: only 'missing' is known, not '$testWinFsp'." }
            if ($testWinFsp -and -not $DryRun) { throw 'WINUNIONFS_INSTALL_TEST_WINFSP works only with -DryRun.' }
            $testAbort = Get-EnvSetting 'TEST_ABORT'
            if ($testAbort -and $testAbort -ne 'copy' -and $testAbort -ne 'path') { throw "WINUNIONFS_INSTALL_TEST_ABORT: only 'copy' or 'path' is known, not '$testAbort'." }
            if ($testAbort -and -not (Get-EnvSetting 'TEST_PATH_KEY')) { throw 'WINUNIONFS_INSTALL_TEST_ABORT works only together with WINUNIONFS_INSTALL_TEST_PATH_KEY.' }
            if ($DryRun) { Write-Host 'DRY RUN: nothing is installed or changed.' -ForegroundColor Yellow }

            # 1. System checks.
            Write-Step 'Check the system'
            $os = [Environment]::OSVersion.Version
            if ([Environment]::OSVersion.Platform -ne 'Win32NT' -or $os.Major -lt 10) {
                throw "WinUnionFs needs Windows 10 or later. This is $([Environment]::OSVersion.VersionString)."
            }
            $nativeArch = ''
            try {
                $nativeArch = [string](Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PROCESSOR_ARCHITECTURE -ErrorAction Stop).PROCESSOR_ARCHITECTURE
            } catch { $nativeArch = '' }
            if (-not $nativeArch) { $nativeArch = $env:PROCESSOR_ARCHITECTURE }
            if ($nativeArch -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64' -or $env:PROCESSOR_ARCHITECTURE -eq 'ARM64') {
                throw 'This is an ARM64 computer. WinUnionFs is built for x64 only; ARM64 is not supported yet.'
            }
            if (-not [Environment]::Is64BitOperatingSystem -or $nativeArch -ne 'AMD64') {
                throw "WinUnionFs needs 64-bit Windows on x64 (AMD64). This computer reports '$nativeArch'."
            }
            $psv = $PSVersionTable.PSVersion
            if ($psv -lt [version]'5.1') { throw "This installer needs PowerShell 5.1 or later. This is $psv." }
            if ($psv.Major -lt 6) {
                # Windows PowerShell 5.1 may not offer TLS 1.2 by default; GitHub needs it.
                [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            }
            Write-Info "Windows $($os.Major).$($os.Minor) build $($os.Build), x64, PowerShell $psv"

            # Where the release is.
            if (-not $BaseUrl) { $BaseUrl = "https://github.com/$Repo/releases" }
            $BaseUrl = $BaseUrl.TrimEnd('/')
            if ($BaseUrl -notmatch '^https://' -and $BaseUrl -notmatch '^http://(127\.0\.0\.1|localhost)(:\d+)?(/|$)') {
                throw "The base URL must use https (http only for 127.0.0.1 or localhost): '$BaseUrl'."
            }
            if ($Version) {
                $Version = $Version.TrimStart('v')
                if (-not (Test-ReleaseVersion $Version)) { throw "-Version '$Version' is not a version of the form X.Y.Z." }
            }

            # The install folder (checked before anything is downloaded).
            if (-not $InstallDir) {
                $la = [Environment]::GetFolderPath('LocalApplicationData')
                if (-not $la) { throw 'The folder %LOCALAPPDATA% is not known. Give -InstallDir.' }
                $InstallDir = Join-Path $la 'Programs\WinUnionFs'
            }
            $problem = Get-InstallDirProblem $InstallDir $ManifestName ([bool]$Force)
            if ($problem) { throw "Refused install folder: $problem" }
            $InstallDir = Get-FullPathNoSlash $InstallDir
            Write-Info "install folder: $InstallDir"

            # 2. WinFsp.
            Write-Step 'Check WinFsp (needed to mount)'
            if ($SkipWinFsp) {
                Write-Info 'skipped (-SkipWinFsp). WinUnionFs cannot mount until WinFsp 2.x is installed.'
            } else {
                if ($testWinFsp -eq 'missing') {
                    $wf = [pscustomobject]@{ Found = $false; Ok = $false; Dir = ''; Dll = ''; Version = $null; Reason = 'WinFsp is not installed (test hook).' }
                } else {
                    $wf = Get-WinFspState $WinFspRegKey $WinFspMinVersion
                }
                if ($wf.Ok) {
                    Write-Info "WinFsp $($wf.Version) found in $($wf.Dir)"
                } else {
                    Write-Info $wf.Reason
                    Write-Info 'WinFsp (https://winfsp.dev) is a free file system driver for Windows. WinUnionFs uses it'
                    Write-Info 'to show the merged view (Copyright (C) Bill Zissimopoulos, GPLv3, https://github.com/winfsp/winfsp).'
                    Write-Info 'Its setup installs a driver, so it needs administrator rights:'
                    Write-Info 'Windows will ask you for consent. This script downloads the official setup from GitHub:'
                    Write-Info "  $WinFspMsiUrl"
                    Write-Info "  SHA-256 $WinFspMsiSha256"
                    $msiexec = Join-Path ([Environment]::GetFolderPath('System')) 'msiexec.exe'
                    if ($DryRun) {
                        Write-Info 'dry run: would download the setup, check its SHA-256, and start it with'
                        Write-Info "  $msiexec /i <setup> /passive /norestart   (Windows asks for consent)"
                        Write-Info 'then wait for it and check WinFsp again.'
                    } else {
                        $work = Join-Path ([IO.Path]::GetTempPath()) ('winunionfs-install-' + [guid]::NewGuid().ToString('N'))
                        New-Item -ItemType Directory -Path $work | Out-Null
                        $msi = Join-Path $work ([IO.Path]::GetFileName($WinFspMsiUrl))
                        Get-Download $WinFspMsiUrl $msi ''
                        # The setup stays open (read only for others) from the check until msiexec
                        # ends, so that nobody can swap it in between.
                        try { $msiLock = Open-VerifiedFile $msi $WinFspMsiSha256 } catch {
                            throw "The WinFsp setup is not the expected file: $($_.Exception.Message) It was not started."
                        }
                        Write-Info 'SHA-256 is correct. Starting the WinFsp setup; please answer the Windows prompt.'
                        try {
                            $p = Start-Process -FilePath $msiexec -ArgumentList @('/i', "`"$msi`"", '/passive', '/norestart') -Verb RunAs -Wait -PassThru
                        } catch {
                            throw 'The WinFsp setup did not start (you said no to the Windows prompt, or it was blocked). Nothing was installed. Run the installer again, or install WinFsp yourself from https://winfsp.dev/rel/ and use -SkipWinFsp.'
                        } finally {
                            $msiLock.Dispose(); $msiLock = $null
                        }
                        if ($p.ExitCode -eq 1602 -or $p.ExitCode -eq 1223) {
                            throw 'The WinFsp setup was cancelled. Nothing else was installed.'
                        }
                        if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) {
                            throw "The WinFsp setup failed with exit code $($p.ExitCode). Nothing else was installed."
                        }
                        if ($p.ExitCode -eq 3010) { Write-Warn 'WinFsp asks for a restart of Windows before it can be used.' }
                        $wf = Get-WinFspState $WinFspRegKey $WinFspMinVersion
                        if (-not $wf.Ok) { throw "After the setup, WinFsp is still not usable: $($wf.Reason)" }
                        Write-Info "WinFsp $($wf.Version) is installed in $($wf.Dir)"
                    }
                }
            }

            # 3. Download and check the release.
            Write-Step 'Download WinUnionFs'
            if (-not $work) {
                $work = Join-Path ([IO.Path]::GetTempPath()) ('winunionfs-install-' + [guid]::NewGuid().ToString('N'))
                New-Item -ItemType Directory -Path $work | Out-Null
            }
            if ($DryRun) { Write-Info 'dry run: the release files go to a temp folder for the check and are removed after it.' }
            if ($Version) {
                $relUrl = "$BaseUrl/download/v$Version"
                $notFound = "Release $Version was not found at $relUrl. See the list of releases: $BaseUrl"
            } else {
                $relUrl = "$BaseUrl/latest/download"
                $notFound = "No release was found at $relUrl. See the list of releases: $BaseUrl"
            }
            $sums = Join-Path $work 'SHA256SUMS.txt'
            Get-Download "$relUrl/SHA256SUMS.txt" $sums $notFound
            $sumLines = @(Get-Content -LiteralPath $sums | ForEach-Object {
                    $m = [regex]::Match($_, '^([0-9A-Fa-f]{64}) [ *](?:\./)?(winunionfs-(\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?)-windows-x64\.zip)\s*$')
                    if ($m.Success) { $m }
                })
            if ($Version) {
                $sumLines = @($sumLines | Where-Object { $_.Groups[3].Value -eq $Version })
            }
            if ($sumLines.Count -ne 1) {
                throw "SHA256SUMS.txt of the release does not list exactly one winunionfs-*-windows-x64.zip ($($sumLines.Count) found)."
            }
            $zipName = $sumLines[0].Groups[2].Value
            $expected = $sumLines[0].Groups[1].Value.ToLowerInvariant()
            $relVersion = $sumLines[0].Groups[3].Value
            Write-Info "release version $relVersion"
            $zip = Join-Path $work $zipName
            Get-Download "$BaseUrl/download/v$relVersion/$zipName" $zip ''
            $actual = Get-Sha256 $zip
            if ($actual -ne $expected) {
                throw "Checksum mismatch: $zipName has SHA-256 $actual, but SHA256SUMS.txt says $expected. Nothing was installed."
            }
            Write-Info "SHA-256 is correct: $actual"

            $unpacked = Join-Path $work 'unpacked'
            Expand-ReleaseZip $zip $unpacked
            $newNames = @(Get-ChildItem -LiteralPath $unpacked -Force | ForEach-Object { $_.Name } | Sort-Object)
            if ($newNames -notcontains $ExeName) { throw "The zip has no $ExeName. Nothing was installed." }

            # 4. Install.
            Write-Step "Install into $InstallDir"
            $target = Join-Path $InstallDir $ExeName
            $old = Read-InstallManifest (Join-Path $InstallDir $ManifestName)
            $oldPathAdded = $false
            if ($old) {
                $oldNames = @($old.PSObject.Properties | ForEach-Object { $_.Name })
                if ($oldNames -contains 'pathAdded' -and $old.pathAdded) { $oldPathAdded = $true }
                $oldState = 'installed'
                if ($oldNames -contains 'state') { $oldState = [string]$old.state }
                if ($oldState -eq 'installing') { Write-Info "an earlier install of version $($old.version) did not finish; it is completed now." }
                else { Write-Info "installed now: version $($old.version); it is replaced." }
            }
            $running = @(Get-RunningPids $target)
            if ($running.Count -gt 0) {
                $stops = ($running | ForEach-Object { "winunionfs --stop $_" }) -join '; '
                throw "WinUnionFs is running from the install folder (PID $($running -join ', ')). Stop it first with: $stops. Nothing was changed."
            }
            if (Test-FileLocked $target) {
                throw "$target is in use by another program. Close it first. Nothing was changed."
            }
            $remove = @()
            if ($old) { $remove = @(@($old.files) | Where-Object { $newNames -notcontains $_ }) }
            $pathAdded = $oldPathAdded
            if ($DryRun) {
                foreach ($n in $newNames) { Write-Info "dry run: would copy $n" }
                foreach ($n in $remove) { Write-Info "dry run: would remove $n (old file of the installer)" }
                Write-Info "dry run: would write $ManifestName"
            } else {
                $created = -not (Test-Path -LiteralPath $InstallDir)
                if ($created) { New-Item -ItemType Directory -Path $InstallDir | Out-Null }
                # Check the folder that now exists (its real permissions).
                $who = @(Get-OtherWriters $InstallDir $false)
                if ($who.Count -gt 0) {
                    if ($created) { try { [IO.Directory]::Delete($InstallDir, $false) } catch { $null = $_ } }
                    throw "Refused install folder: other accounts may change files in '$InstallDir' ($($who -join ', ')). Use a folder in your user profile, for example the default folder."
                }
                # The manifest comes first and lists every file that may appear, so that a rerun
                # and uninstall.ps1 accept the folder even after a crash in the middle.
                $allNames = @(@($newNames) + @($remove) | Sort-Object -Unique)
                Write-InstallManifest $InstallDir ([ordered]@{
                        installer = 'WinUnionFs install.ps1'; format = 1; state = 'installing'; version = $relVersion
                        files = $allNames; pathAdded = $pathAdded; pathEntry = $InstallDir
                    })
                # Copy all files next to their place first, then swap them. On an error the old
                # files come back, so that no half-done install stays. Temp names that are already
                # there (maybe links) are removed first and never written through.
                $swapped = @()
                try {
                    foreach ($n in $newNames) {
                        $tmp = Join-Path $InstallDir "$n.winunionfs-new"
                        $null = Remove-OwnEntry $tmp
                        [IO.File]::Copy((Join-Path $unpacked $n), $tmp, $false)
                        if ($testAbort -eq 'copy') { [Environment]::Exit(9) }
                    }
                    foreach ($n in $newNames) {
                        $dst = Join-Path $InstallDir $n
                        $bak = "$dst.winunionfs-old"
                        $null = Remove-OwnEntry $bak
                        $had = (Get-EntryKind $dst) -eq 'file'
                        if ($had) { [IO.File]::Move($dst, $bak) }
                        $swapped += , @($n, $had)
                        [IO.File]::Move("$dst.winunionfs-new", $dst)
                    }
                } catch {
                    $err = $_.Exception.Message
                    foreach ($s in $swapped) {
                        $dst = Join-Path $InstallDir $s[0]
                        try {
                            if ((Get-EntryKind $dst) -eq 'file') { [IO.File]::Delete($dst) }
                            if ($s[1]) { [IO.File]::Move("$dst.winunionfs-old", $dst) }
                        } catch { Write-Warn "could not restore $dst" }
                    }
                    foreach ($n in $newNames) {
                        try { $null = Remove-OwnEntry (Join-Path $InstallDir "$n.winunionfs-new") } catch { $null = $_ }
                    }
                    try {
                        if ($old) {
                            $back = [ordered]@{}
                            foreach ($pr in $old.PSObject.Properties) { $back[$pr.Name] = $pr.Value }
                            Write-InstallManifest $InstallDir $back
                        } else {
                            $null = Remove-OwnEntry (Join-Path $InstallDir $ManifestName)
                            if ($created -and @(Get-ChildItem -LiteralPath $InstallDir -Force).Count -eq 0) { [IO.Directory]::Delete($InstallDir, $false) }
                        }
                    } catch { Write-Warn "could not restore the manifest in $InstallDir" }
                    throw "The copy into $InstallDir failed, the old files were put back: $err"
                }
                $filesInstalled = $true
                foreach ($n in $newNames) { $null = Remove-OwnEntry (Join-Path $InstallDir "$n.winunionfs-old") }
                foreach ($n in $remove) {
                    $p = Join-Path $InstallDir $n
                    if ((Get-EntryKind $p) -eq 'dir') { Write-Warn "$n is a folder now; it stays." }
                    elseif (Remove-OwnEntry $p) { Write-Info "removed old file $n" }
                }
                foreach ($n in $newNames) { Write-Info "copied $n" }
            }

            # 5. PATH.
            Write-Step 'PATH of the current user'
            $pathKey = Get-PathKey
            if ($NoPathChange) {
                Write-Info 'not changed (-NoPathChange).'
            } elseif ($DryRun) {
                Write-Info "dry run: would add $InstallDir to the PATH of the current user (HKCU\$pathKey), if it is not there."
            } elseif (Test-PathValueHas (Get-UserPathValue $pathKey) $InstallDir) {
                Write-Info "$InstallDir is in the PATH already."
            } else {
                # Record the entry before it is added, so that uninstall.ps1 removes it even after
                # a crash right after the change.
                $pathAdded = $true
                Write-InstallManifest $InstallDir ([ordered]@{
                        installer = 'WinUnionFs install.ps1'; format = 1; state = 'installing'; version = $relVersion
                        files = $newNames; pathAdded = $true; pathEntry = $InstallDir
                    })
                $null = Set-UserPathEntry $pathKey $InstallDir $false
                if ($testAbort -eq 'path') { [Environment]::Exit(9) }
                Write-Info "added $InstallDir to the PATH of the current user."
                if ($pathKey -eq 'Environment') {
                    Send-EnvironmentChange
                    Write-Info 'New terminals see it. This window sees it too (it was added here as well).'
                    if (-not (Test-PathValueHas $env:Path $InstallDir)) { $env:Path = (Add-PathValueEntry $env:Path $InstallDir) }
                }
            }

            if (-not $DryRun) {
                Write-InstallManifest $InstallDir ([ordered]@{
                        installer = 'WinUnionFs install.ps1'; format = 1; state = 'installed'; version = $relVersion
                        files = $newNames; pathAdded = $pathAdded; pathEntry = $InstallDir
                    })
            }

            # 6. Show that it starts.
            Write-Step 'Check the program'
            $exe = Join-Path $InstallDir $ExeName
            if ($DryRun) {
                $exe = Join-Path $unpacked $ExeName
                Write-Info 'dry run: runs the program from the temp folder.'
            }
            $shown = $null
            # Native programs that write to stderr must not stop the script in PowerShell 5.1.
            $ErrorActionPreference = 'Continue'
            $out = @(& $exe --version 2>&1 | ForEach-Object { [string]$_ })
            if ($LASTEXITCODE -eq 0 -and $out.Count -gt 0 -and $out[0] -match '\d+\.\d+\.\d+') {
                $shown = $out[0].Trim()
            } else {
                # A program without the option --version: run it without arguments. It prints the
                # usage, exits with 2 and changes nothing.
                $out = @(& $exe 2>&1 | ForEach-Object { [string]$_ })
                if ($out.Count -gt 0 -and $out[0] -match '^usage: winunionfs') {
                    $shown = "winunionfs $relVersion starts."
                }
            }
            $ErrorActionPreference = 'Stop'
            if (-not $shown) { throw "$exe does not start as expected: $($out -join ' ')" }
            Write-Info $shown

            Write-Host ''
            if ($DryRun) {
                Write-Host 'Dry run done. Nothing was installed or changed.' -ForegroundColor Green
            } else {
                Write-Host "WinUnionFs $relVersion is installed in $InstallDir" -ForegroundColor Green
                Write-Host 'Mount a union on drive U: (upper branch writable, two read-only branches):'
                Write-Host '  winunionfs -m U: --rw C:\union\upper --ro C:\union\a --ro C:\union\b'
                Write-Host 'Stop it with Ctrl+C, or from another terminal with: winunionfs --stop PID'
                Write-Host 'Run winunionfs without arguments to see all options.'
                Write-Host "Uninstall: powershell -NoProfile -ExecutionPolicy Bypass -File `"$InstallDir\uninstall.ps1`""
            }
            return 0
        } catch {
            Write-Host ''
            Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
            if ($filesInstalled) {
                Write-Host "The files are in $InstallDir, but the install did not finish. Run the installer again." -ForegroundColor Red
            } else {
                Write-Host 'WinUnionFs was not installed.' -ForegroundColor Red
            }
            return 1
        } finally {
            if ($msiLock) { $msiLock.Dispose() }
            if ($work -and (Test-Path -LiteralPath $work)) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    # ---- How this file runs (the same code is in uninstall.ps1) ----
    # This block runs in a new child scope. Scope 1 is the scope that runs the statement "& {...}".
    # When scope 1 runs this very text (a script file, or the script block form), its $args are
    # the options of the user. Under "irm | iex" scope 1 is the caller's scope: its $args and
    # parameters belong to the caller and are not used, and the caller must go on (no exit).
    $self = $false
    $outer = $null
    try {
        $outer = (Get-Variable -Name MyInvocation -Scope 1).Value
        $root = $MyInvocation.MyCommand.ScriptBlock.Ast
        while ($root.Parent) { $root = $root.Parent }
        $self = [object]::ReferenceEquals($root, $outer.MyCommand.ScriptBlock.Ast)
    } catch { $self = $false }
    # Each argument "-Name" carries a mark, so that splatting binds it as a parameter name and
    # a value with spaces stays one value. "-Name:value" comes as two arguments ("-Name:" and
    # the value); it goes by name. A switch with a value ("-DryRun:$true") comes with -File as
    # "-DryRun" and the value (a Boolean, or the text '$true' in Windows PowerShell 5.1); it
    # goes by name too. So "-DryRun $true" (with a space) is accepted in every form. The
    # common switches (-Verbose, -Debug) are not part of this rule.
    $named = @{}
    $plain = @()
    if ($self) {
        $list = @((Get-Variable -Name args -Scope 1).Value)
        $switches = @((Get-Command -Name Install-WinUnionFs -CommandType Function).Parameters.Values | Where-Object { $_.SwitchParameter -and -not [System.Management.Automation.Cmdlet]::CommonParameters.Contains($_.Name) } | ForEach-Object { $_.Name })
        $plain = @(for ($i = 0; $i -lt $list.Count; $i++) {
                $a = $list[$i]
                if ($a -is [string] -and $a.StartsWith('-') -and $null -ne $a.PSObject.Properties['<CommandParameterName>'] -and $i + 1 -lt $list.Count) {
                    $n = $a.TrimStart('-').TrimEnd(':')
                    $v = $list[$i + 1]
                    if ($v -is [string] -and $v -match '^\$(true|false)$') { $v = $v -eq '$true' }
                    if ($a.EndsWith(':')) { $named[$n] = $v; $i++; continue }
                    if ($v -is [bool] -and $n.Length -gt 0) {
                        $hit = @($switches | Where-Object { $_.StartsWith($n, [StringComparison]::OrdinalIgnoreCase) })
                        if ($hit.Count -eq 1) { $named[$hit[0]] = $v; $i++; continue }
                    }
                }
                $a
            })
    }
    $code = 1
    try {
        $code = Install-WinUnionFs @plain @named | Select-Object -Last 1
    } catch {
        # Only a wrong option ends here (the installer catches its own errors).
        Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host 'Options: -Version X.Y.Z, -InstallDir PATH, -BaseUrl URL, -NoPathChange, -SkipWinFsp, -DryRun, -Force.' -ForegroundColor Red
        Write-Host 'WinUnionFs was not installed.' -ForegroundColor Red
        $code = 1
    }
    $global:LASTEXITCODE = $code
    if ($self -and $outer.MyCommand.CommandType -eq 'ExternalScript') { exit $code }
}

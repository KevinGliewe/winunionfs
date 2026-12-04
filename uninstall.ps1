# uninstall.ps1 - removes WinUnionFs that install.ps1 installed for the current user.
#
# It removes only what the installer put there: the files listed in the manifest
# (.winunionfs-install.json) of the install folder and their temp names (*.winunionfs-new,
# *.winunionfs-old) of an install that did not finish, the manifest, the folder when it is then
# empty, and the PATH entry of the install folder when the installer added it (never another
# entry). Other files in the folder stay. A link is removed as a link, never followed. It never
# removes WinFsp. It refuses a folder without a manifest of the installer.
#
# Use:
#   powershell -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\Programs\WinUnionFs\uninstall.ps1"
#
# Parameters:
#   -InstallDir PATH   the install folder (default: the folder of this script when it holds a
#                      manifest, else WINUNIONFS_INSTALL_DIR, else %LOCALAPPDATA%\Programs\WinUnionFs)
#   -NoPathChange      do not change PATH          (WINUNIONFS_INSTALL_NO_PATH_CHANGE=1)
#   -DryRun            print the steps and change nothing (WINUNIONFS_INSTALL_DRY_RUN=1)
#
# Exit code (when run as a file): 0 on success, 1 on a failure. An unknown option stops it
# with a clear error before anything is removed.
#
# The script has the same form as install.ps1: one statement "& { ... }" with no parameter
# block at the top. Its arguments are used only when this file itself runs. So it also leaves
# nothing in the caller's scope if somebody runs its text with iex (the README does not offer
# that), and it never calls exit then.
#
# Copyright (C) 2026 the WinUnionFs authors. GNU General Public License version 3.
#
# @relation(REQ-INST-04, REQ-INST-05, scope=file)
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

    # The uninstaller. Its parameters come from the arguments of this file (see the end).
    function Uninstall-WinUnionFs {
        [CmdletBinding(PositionalBinding = $false)]
        param(
            [string]$InstallDir,
            [switch]$NoPathChange,
            [switch]$DryRun,
            [string]$ScriptDir
        )
        Set-StrictMode -Version 2.0
        $ErrorActionPreference = 'Stop'

        $ManifestName = '.winunionfs-install.json'
        $ExeName = 'winunionfs.exe'

        function Write-Step([string]$Text) { Write-Host "==> $Text" -ForegroundColor Cyan }
        function Write-Info([string]$Text) { Write-Host "    $Text" }
        function Write-Warn([string]$Text) { Write-Host "    WARNING: $Text" -ForegroundColor Yellow }
        function Get-EnvSetting([string]$Name) {
            $v = [Environment]::GetEnvironmentVariable("WINUNIONFS_INSTALL_$Name", 'Process')
            if ($null -eq $v) { return '' }
            return $v.Trim()
        }
        function Test-EnvFlag([string]$Name) {
            return (Get-EnvSetting $Name) -match '^(1|true|yes|on)$'
        }

        # The functions below are the same as in install.ps1 (tests\install checks that).
        function Get-FullPathNoSlash([string]$P) {
            $f = [IO.Path]::GetFullPath($P)
            $root = [IO.Path]::GetPathRoot($f)
            if ($f.Length -gt $root.Length) { $f = $f.TrimEnd('\', '/') }
            return $f
        }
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
        function Add-PathValueEntry([string]$Value, [string]$Dir) {
            if (Test-PathValueHas $Value $Dir) { return $Value }
            if (-not $Value) { return $Dir }
            return $Value.TrimEnd(';') + ';' + $Dir
        }
        function Remove-PathValueEntry([string]$Value, [string]$Dir) {
            $want = Get-NormalPathEntry $Dir
            $keep = @($Value -split ';' | Where-Object { -not ($_.Trim() -and (Get-NormalPathEntry $_) -ieq $want) })
            return ($keep -join ';')
        }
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

        try {
            Write-Host 'WinUnionFs uninstaller'
            if (-not $NoPathChange) { $NoPathChange = [switch](Test-EnvFlag 'NO_PATH_CHANGE') }
            if (-not $DryRun) { $DryRun = [switch](Test-EnvFlag 'DRY_RUN') }
            if ($DryRun) { Write-Host 'DRY RUN: nothing is removed or changed.' -ForegroundColor Yellow }

            if ($PSBoundParameters.ContainsKey('InstallDir') -and -not $InstallDir.Trim()) { throw 'The option -InstallDir is empty. Give a full path, or leave the option out. Nothing was removed.' }
            if (-not $InstallDir) {
                if ($ScriptDir -and (Read-InstallManifest (Join-Path $ScriptDir $ManifestName))) {
                    $InstallDir = $ScriptDir
                } else {
                    $InstallDir = Get-EnvSetting 'DIR'
                }
            }
            if (-not $InstallDir) {
                $InstallDir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Programs\WinUnionFs'
            }
            if (-not [IO.Path]::IsPathRooted($InstallDir)) { throw "'$InstallDir' is not a full path." }
            $InstallDir = Get-FullPathNoSlash $InstallDir
            Write-Step "Check $InstallDir"
            if (-not (Test-Path -LiteralPath $InstallDir -PathType Container)) { throw "The folder $InstallDir does not exist. Nothing to remove." }
            # A link in the path could point anywhere (the same check as in install.ps1).
            $link = Get-LinkInPath $InstallDir
            if ($link) { throw "$InstallDir goes through a link (reparse point): '$link'. Use the real folder. Nothing was removed." }
            $mpath = Join-Path $InstallDir $ManifestName
            $m = Read-InstallManifest $mpath
            if ($null -eq $m) {
                throw "$InstallDir has no manifest of the WinUnionFs installer ($ManifestName). It cannot be proven to be an install of it, so nothing was removed."
            }
            $names = @($m.PSObject.Properties | ForEach-Object { $_.Name })
            $state = 'installed'
            if ($names -contains 'state') { $state = [string]$m.state }
            if ($state -eq 'installing') { Write-Info "installed version: $($m.version) (the install did not finish)" }
            else { Write-Info "installed version: $($m.version)" }
            $exe = Join-Path $InstallDir $ExeName
            $running = @(Get-RunningPids $exe)
            if ($running.Count -gt 0) {
                $stops = ($running | ForEach-Object { "winunionfs --stop $_" }) -join '; '
                throw "WinUnionFs is running from the install folder (PID $($running -join ', ')). Stop it first with: $stops. Nothing was removed."
            }
            if (Test-FileLocked $exe) { throw "$exe is in use by another program. Close it first. Nothing was removed." }

            Write-Step 'Remove the files of the installer'
            # Each listed file, and its temp names of an install that did not finish. A link is
            # removed as a link (never followed); a real folder stays.
            foreach ($n in @($m.files)) {
                foreach ($v in @($n, "$n.winunionfs-new", "$n.winunionfs-old")) {
                    $p = Join-Path $InstallDir $v
                    $k = Get-EntryKind $p
                    if ($k -eq 'none') { if ($v -eq $n) { Write-Info "$n is not there (skipped)" }; continue }
                    if ($k -eq 'dir') { Write-Warn "$v is a folder; it stays."; continue }
                    if ($DryRun) { Write-Info "dry run: would remove $v" } else { $null = Remove-OwnEntry $p; Write-Info "removed $v" }
                }
            }
            if ($DryRun) { Write-Info "dry run: would remove $ManifestName" } else {
                $null = Remove-OwnEntry "$mpath.winunionfs-new"
                $null = Remove-OwnEntry $mpath
            }

            $left = @()
            if (Test-Path -LiteralPath $InstallDir) { $left = @(Get-ChildItem -LiteralPath $InstallDir -Force) }
            if ($DryRun) {
                Write-Info 'dry run: would remove the folder if it is then empty'
            } elseif ($left.Count -eq 0) {
                try {
                    Remove-Item -LiteralPath $InstallDir -Force
                    Write-Info "removed the empty folder $InstallDir"
                } catch {
                    Write-Warn "the empty folder $InstallDir stays (it is in use, maybe as the current folder of a terminal)."
                }
            } else {
                Write-Info "the folder stays: it holds files that the installer did not put there ($(($left | ForEach-Object { $_.Name }) -join ', '))."
            }

            Write-Step 'PATH of the current user'
            $added = ($names -contains 'pathAdded') -and $m.pathAdded
            # Only the install folder itself is ever removed from PATH. A different entry in the
            # manifest (an edited file) is ignored.
            $entry = $InstallDir
            if ($names -contains 'pathEntry' -and $m.pathEntry -and (Get-NormalPathEntry ([string]$m.pathEntry)) -ine (Get-NormalPathEntry $InstallDir)) {
                Write-Warn "the manifest names another PATH entry ('$($m.pathEntry)'). It is ignored; only $InstallDir is removed from PATH."
            }
            $pathKey = Get-PathKey
            if (-not $added) {
                Write-Info 'the installer did not change PATH; nothing to do.'
            } elseif ($NoPathChange) {
                Write-Info "not changed (-NoPathChange). Remove $entry from PATH yourself."
            } elseif ($DryRun) {
                Write-Info "dry run: would remove $entry from the PATH of the current user (HKCU\$pathKey)."
            } else {
                if (Set-UserPathEntry $pathKey $entry $true) {
                    Write-Info "removed $entry from the PATH of the current user."
                    if ($pathKey -eq 'Environment') {
                        Send-EnvironmentChange
                        $env:Path = Remove-PathValueEntry $env:Path $entry
                    }
                } else {
                    Write-Info "$entry was not in the PATH."
                }
            }

            Write-Host ''
            Write-Host 'WinFsp stays installed; other programs may use it. To remove it, use'
            Write-Host '"Apps and features" in the Windows settings (entry "WinFsp").'
            if ($DryRun) { Write-Host 'Dry run done. Nothing was removed.' -ForegroundColor Green }
            else { Write-Host 'WinUnionFs is uninstalled.' -ForegroundColor Green }
            return 0
        } catch {
            Write-Host ''
            Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
            return 1
        }
    }

    # ---- How this file runs (the same code is in install.ps1) ----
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
        $switches = @((Get-Command -Name Uninstall-WinUnionFs -CommandType Function).Parameters.Values | Where-Object { $_.SwitchParameter -and -not [System.Management.Automation.Cmdlet]::CommonParameters.Contains($_.Name) } | ForEach-Object { $_.Name })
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
    # The folder of this file (a script file only): its default install folder.
    $scriptDir = ''
    if ($self -and $outer.MyCommand.CommandType -eq 'ExternalScript') { $scriptDir = $PSScriptRoot }
    $code = 1
    try {
        $code = Uninstall-WinUnionFs @plain @named -ScriptDir $scriptDir | Select-Object -Last 1
    } catch {
        # Only a wrong option ends here (the uninstaller catches its own errors).
        Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host 'Options: -InstallDir PATH, -NoPathChange, -DryRun.' -ForegroundColor Red
        Write-Host 'Nothing was removed.' -ForegroundColor Red
        $code = 1
    }
    $global:LASTEXITCODE = $code
    if ($self -and $outer.MyCommand.CommandType -eq 'ExternalScript') { exit $code }
}

# common.ps1 - shared setup for the scripts in tools\. Dot-source it, do not run it.
#
# It does three things:
#   1. It sets $RepoRoot (the folder that holds Cargo.toml).
#   2. It dot-sources tools\local-env.ps1 if that file exists. That file is not tracked by git. It
#      holds the settings of one machine, for example a private Rust toolchain. See
#      tools\local-env.example.ps1.
#   3. It defines functions that find the build prerequisites. Each one stops with a clear message
#      when something is missing. It also defines the functions of the test place (the folder of
#      the system test runs, outside the repository): Get-TestRoot, Test-InRepo,
#      Assert-TestPlace, Initialize-TestPlace, Lock-TestPlace, New-RunDir, Remove-RunDir, and of
#      the reader of a test run: New-ReaderRecord, Start-Reader, Test-ReaderAlive,
#      Set-ReaderFirstMountSuite, Invoke-ReaderProbe, Stop-Reader.

$ErrorActionPreference = 'Stop'
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

$localEnv = Join-Path $PSScriptRoot 'local-env.ps1'
if (Test-Path -LiteralPath $localEnv) { . $localEnv }

# The exe that the release build writes.
$ExePath = Join-Path $RepoRoot 'target\release\winunionfs.exe'

function Assert-Cargo {
    if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
        throw ('cargo was not found. Install Rust with rustup (https://rustup.rs), or set up your toolchain ' +
            'in tools\local-env.ps1 (see tools\local-env.example.ps1).')
    }
}

# Finds Visual Studio (or the Build Tools) with the C++ x64 tools, through vswhere.
function Find-VisualStudio {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $vswhere)) {
        $cmd = Get-Command vswhere.exe -ErrorAction SilentlyContinue
        if ($cmd) { $vswhere = $cmd.Source } else {
            throw ('vswhere.exe was not found, so Visual Studio cannot be located. Install Visual Studio 2022 ' +
                'or the Build Tools for Visual Studio 2022 with the workload "Desktop development with C++".')
        }
    }
    $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $vs) {
        throw ('Visual Studio with the C++ x64 tools (MSVC linker and Windows SDK) was not found. Add the ' +
            'workload "Desktop development with C++" in the Visual Studio Installer.')
    }
    return @($vs)[0]
}

# Takes INCLUDE, LIB, PATH and a few more variables of vcvars64.bat into this process. The linker
# needs them, and bindgen (run by the winfsp-sys build script) needs the SDK headers.
function Import-VsDevEnv {
    if ($env:VCToolsInstallDir -and $env:INCLUDE -and $env:LIB) { return }   # already in a developer shell
    $vs = Find-VisualStudio
    $vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
    if (-not (Test-Path -LiteralPath $vcvars)) { throw "vcvars64.bat was not found in $vs. Repair the C++ workload of Visual Studio." }
    $dump = cmd /d /c "call `"$vcvars`" >nul 2>&1 && set"
    foreach ($line in $dump) {
        if ($line -match '^(INCLUDE|LIB|LIBPATH|PATH|WindowsSdkDir|WindowsSDKVersion|VCToolsInstallDir|VCINSTALLDIR)=(.*)$') {
            Set-Item "env:$($Matches[1])" $Matches[2]
        }
    }
    if (-not $env:VCToolsInstallDir) { throw "vcvars64.bat did not set up the C++ tools ($vcvars)." }
}

# Checks that WinFsp is installed with its developer files (headers and import library). The
# winfsp-sys crate finds the same folder through the registry at build time.
function Find-WinFsp {
    $dir = $null
    foreach ($key in 'HKLM:\SOFTWARE\WOW6432Node\WinFsp', 'HKLM:\SOFTWARE\WinFsp') {
        $p = Get-ItemProperty -Path $key -Name InstallDir -ErrorAction SilentlyContinue
        if ($p -and $p.InstallDir) { $dir = $p.InstallDir; break }
    }
    if (-not $dir) { $dir = Join-Path ${env:ProgramFiles(x86)} 'WinFsp' }
    if (-not (Test-Path -LiteralPath (Join-Path $dir 'bin\winfsp-x64.dll'))) {
        throw 'WinFsp was not found. Install WinFsp 2.x from https://winfsp.dev/rel/ (the "Core" feature is needed to mount).'
    }
    if (-not (Test-Path -LiteralPath (Join-Path $dir 'inc\winfsp\winfsp.h')) -or -not (Test-Path -LiteralPath (Join-Path $dir 'lib\winfsp-x64.lib'))) {
        throw "The WinFsp developer files are missing in $dir. Run the WinFsp installer again and select the 'Developer' feature."
    }
    return $dir
}

# Finds libclang.dll for bindgen and sets LIBCLANG_PATH.
function Find-LibClang {
    $candidates = @()
    if ($env:LIBCLANG_PATH) { $candidates += $env:LIBCLANG_PATH }
    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'LLVM\bin') }
    try {
        $vs = Find-VisualStudio
        $candidates += (Join-Path $vs 'VC\Tools\Llvm\x64\bin')
    } catch { }
    $clang = Get-Command clang.exe -ErrorAction SilentlyContinue
    if ($clang) { $candidates += (Split-Path $clang.Source) }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath (Join-Path $c 'libclang.dll'))) {
            $env:LIBCLANG_PATH = $c
            return $c
        }
    }
    throw ('libclang.dll was not found. bindgen needs it to read the WinFsp headers. Install LLVM ' +
        '(https://github.com/llvm/llvm-project/releases) or the Visual Studio component "C++ Clang tools ' +
        'for Windows", or set LIBCLANG_PATH to the folder that holds libclang.dll.')
}

# Everything that cargo needs to build this repository.
function Initialize-BuildEnv {
    Assert-Cargo
    $null = Find-WinFsp
    Import-VsDevEnv
    $null = Find-LibClang
}

# ------------------------------------------------------------------ the test place (ISSUE-29)
# The test place is the folder that holds the run folders of the system tests (the branches of
# the test unions, the folder mount points, the logs of the mounts). It must be OUTSIDE the
# repository: an editor, an indexer or the docs server that reads the repository tree opens the
# new files there, and a handle below a folder makes its rename fail (ISSUE-29).
#
# tools\test.ps1 removes and makes again the run folder of each suite (<place>\battery,
# <place>\rust, ...). So that a wrong place cannot delete a folder of the user that happens to
# have a suite's name, the place and each run folder carry a marker file:
#   <place>\.winunionfs-test-place       written when test.ps1 makes the place (new or empty folder)
#   <place>\<suite>\.winunionfs-test-run written when test.ps1 makes the run folder
# A place is refused when it is a drive or share root, a folder of the system or of the user
# (temp, profile, documents, ...), inside the repository or above it, longer than
# $TestPlaceMaxLength characters, or a folder that is not empty and has no place marker. A run
# folder is removed only when it has its marker. One test run at a time can use a place (a lock
# file, see Lock-TestPlace).
$TestPlaceMarker = '.winunionfs-test-place'
$TestRunMarker = '.winunionfs-test-run'
$TestPlaceLockName = '.winunionfs-test-place.lock'
# A longer place breaks suites: the battery starts git with a working folder below the folder
# mount point, and CreateProcess refuses a working folder of 260 characters or more (a place of
# 247 characters failed, 2026-12-04).
$TestPlaceMaxLength = 160
# The run folders: one per mount suite, and "reader" (the files of the reader of a run of all
# suites, checks DS2 and DS3).
$TestRunNames = @('battery', 'battery-folder', 'extra', 'rust', 'crash', 'crashwin', 'kill', 'watchfault', 'disturb', 'crosscheck', 'reader')

# Order: the parameter (-TestRoot), the environment variable WINUNIONFS_TEST_ROOT (it can be set in
# tools\local-env.ps1), else <temp>\winunionfs-tests (the temp folder of the user, found at run
# time). Returns the full path; it may contain spaces. A value of blanks only is an error (it
# would resolve to the current folder).
function Get-TestRoot([string]$Override = '') {
    if ($Override -ne '') {
        if (-not $Override.Trim()) { throw 'the test place given with -TestRoot is only blanks. Give a folder, or leave -TestRoot out for the default.' }
        $root = $Override
    } elseif ($null -ne $env:WINUNIONFS_TEST_ROOT -and $env:WINUNIONFS_TEST_ROOT -ne '') {
        if (-not $env:WINUNIONFS_TEST_ROOT.Trim()) { throw 'the environment variable WINUNIONFS_TEST_ROOT is only blanks. Set a folder, or remove the variable for the default.' }
        $root = $env:WINUNIONFS_TEST_ROOT
    } else {
        $root = Join-Path ([IO.Path]::GetTempPath()) 'winunionfs-tests'
    }
    $full = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($root))
    $pathRoot = [IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $pathRoot.Length) { $full = $full.TrimEnd('\') }   # 'D:\' stays 'D:\' (Assert-TestPlace refuses it)
    return $full
}

# Final paths: junctions, subst drives and the \\?\ form are resolved through a handle of the
# deepest folder of the path that exists (GetFinalPathNameByHandle).
if (-not ('WinUnionFs.FinalPath' -as [type])) {
    Add-Type -Namespace WinUnionFs -Name FinalPath -UsingNamespace System.Text, Microsoft.Win32.SafeHandles -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
static extern uint GetFinalPathNameByHandleW(SafeFileHandle h, StringBuilder buf, uint len, uint flags);
public static string Get(string path) {
    // FILE_READ_ATTRIBUTES, share read/write/delete, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS
    using (SafeFileHandle h = CreateFileW(path, 0x80, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero)) {
        if (h.IsInvalid) return null;
        StringBuilder sb = new StringBuilder(32768);
        uint n = GetFinalPathNameByHandleW(h, sb, 32768, 0);
        return (n == 0 || n >= 32768) ? null : sb.ToString();
    }
}
'@
}

# The plain form of a full path: without a \\?\ or \\.\ prefix, \\?\UNC\ as \\, and the admin
# share of this computer (\\localhost\C$\x, \\127.0.0.1\C$\x, \\<computer name>\C$\x) as C:\x.
function ConvertTo-PlainPath([string]$Path) {
    $p = $Path
    if ($p.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) { $p = '\\' + $p.Substring(8) }
    elseif ($p.StartsWith('\\?\') -or $p.StartsWith('\\.\')) { $p = $p.Substring(4) }
    if ($p -match '^\\\\([^\\]+)\\([A-Za-z])\$(\\.*)?$') {
        $hostName = $Matches[1]
        if ($hostName -in @('localhost', '127.0.0.1', '[::1]', '::1', $env:COMPUTERNAME)) {
            $p = $Matches[2] + ':' + $(if ($Matches[3]) { $Matches[3] } else { '\' })
        }
    }
    return $p
}

# The final path of $Path (which need not exist): the deepest existing folder is resolved
# through its handle, the rest is appended. Compared without case by the callers.
function Resolve-FinalPath([string]$Path) {
    $full = ConvertTo-PlainPath ([IO.Path]::GetFullPath((ConvertTo-PlainPath $Path)))
    $rest = [System.Collections.Generic.List[string]]::new()
    $cur = $full
    while ($cur -and -not (Test-Path -LiteralPath $cur)) {
        $parent = [IO.Path]::GetDirectoryName($cur)
        if (-not $parent -or $parent -eq $cur) { $cur = $null; break }
        $rest.Insert(0, [IO.Path]::GetFileName($cur))
        $cur = $parent
    }
    if ($cur) {
        $final = [WinUnionFs.FinalPath]::Get($cur)
        if ($final) { $cur = ConvertTo-PlainPath $final }
        foreach ($r in $rest) { $cur = Join-Path $cur $r }
        return $cur.TrimEnd('\')
    }
    return $full.TrimEnd('\')
}

# True when $Path is $Parent or a folder below it (final paths, compared without case).
function Test-PathBelow([string]$Path, [string]$Parent) {
    $p = (Resolve-FinalPath $Path) + '\'
    $r = (Resolve-FinalPath $Parent) + '\'
    return $p.StartsWith($r, [StringComparison]::OrdinalIgnoreCase)
}

# True when $Path is the repository folder or a folder below it. Junctions, subst drives, the
# \\?\ form and the admin share of this computer are resolved (see Resolve-FinalPath).
function Test-InRepo([string]$Path) {
    return (Test-PathBelow $Path $RepoRoot)
}

# Stops with a message when $Place cannot be a test place (see the rules above). Reads only.
function Assert-TestPlace([string]$Place, [switch]$AllowInRepo) {
    if (-not $Place -or -not $Place.Trim()) { throw 'no test place was given (an empty path).' }
    $full = [IO.Path]::GetFullPath($Place)
    $pathRoot = [IO.Path]::GetPathRoot($full)
    $why = $null
    $special = @([IO.Path]::GetTempPath(), $env:USERPROFILE, $env:SystemRoot, $env:ProgramData, $env:ProgramFiles, ${env:ProgramFiles(x86)},
        $env:LOCALAPPDATA, $env:APPDATA, $env:PUBLIC)
    $special += @('Desktop', 'MyDocuments', 'UserProfile', 'Windows', 'ProgramFiles', 'LocalApplicationData', 'ApplicationData',
        'CommonApplicationData', 'MyMusic', 'MyPictures', 'MyVideos') | ForEach-Object { [Environment]::GetFolderPath($_) }
    $special = @($special | Where-Object { $_ -and $_.Trim() })
    if (-not $pathRoot -or $full.TrimEnd('\') -eq $pathRoot.TrimEnd('\')) {
        $why = 'it is the root of a drive or of a network share'
    } elseif ((-not $AllowInRepo) -and (Test-InRepo $full)) {
        $why = ('it is inside the repository. Programs that read the repository tree (an editor, an indexer, the docs server) ' +
            'open the new files there, and then folder renames in the tests fail with "access denied" (ISSUE-29)')
    } elseif (Test-PathBelow $RepoRoot $full) {
        $why = 'the repository is inside it'
    } elseif ($full.Length -gt $TestPlaceMaxLength) {
        $why = "its path has $($full.Length) characters; at most $TestPlaceMaxLength are allowed, because deeper paths of the tests (a working folder below the folder mount point) then pass the Windows limit of 260 characters"
    } else {
        $finalFull = Resolve-FinalPath $full
        foreach ($s in $special) {
            if ((Resolve-FinalPath $s) -eq $finalFull) { $why = "it is a folder of the system or of the user ($s)"; break }
        }
    }
    if (-not $why -and (Test-Path -LiteralPath $full)) {
        if (-not (Test-Path -LiteralPath $full -PathType Container)) {
            $why = 'it is a file'
        } elseif (-not (Test-Path -LiteralPath (Join-Path $full $TestPlaceMarker) -PathType Leaf) -and
            @(Get-ChildItem -LiteralPath $full -Force -ErrorAction Stop | Select-Object -First 1).Count -gt 0) {
            $why = "it is a folder that is not empty and has no marker file $TestPlaceMarker, so tools\test.ps1 did not make it"
        }
    }
    if ($why) {
        throw ("the test place $full cannot be used: $why. tools\test.ps1 removes and makes again the run folder of " +
            'each suite in the test place (battery, rust, kill, ...), so it uses only a new or empty folder, or one that ' +
            'it made itself. Choose another folder with -TestRoot or WINUNIONFS_TEST_ROOT (tools\local-env.ps1), or leave ' +
            'both empty for the default <temp folder>\winunionfs-tests.')
    }
}

# Checks the place, makes it when it is missing and writes its marker. Returns the full path.
function Initialize-TestPlace([string]$Place, [switch]$AllowInRepo) {
    Assert-TestPlace $Place -AllowInRepo:$AllowInRepo
    $full = [IO.Path]::GetFullPath($Place)
    New-Item -ItemType Directory -Force -Path $full | Out-Null
    $marker = Join-Path $full $TestPlaceMarker
    if (-not (Test-Path -LiteralPath $marker -PathType Leaf)) {
        Set-Content -LiteralPath $marker -Encoding utf8 -Value ('Test place of WinUnionFs (tools\test.ps1). Each test run removes and makes again ' +
            'the run folders below it that carry the file ' + $TestRunMarker + '.')
    }
    return $full
}

# Holds the place for one test run: an open lock file that no other process can open. Returns the
# open stream; it is closed when the run ends (also when the process is ended).
function Lock-TestPlace([string]$Place) {
    $lock = Join-Path $Place $TestPlaceLockName
    try {
        return [IO.FileStream]::new($lock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    } catch [System.IO.IOException] {
        throw ("another test run uses the test place $Place now. Only one test run at a time can use a test place. " +
            'Give a second run its own place with -TestRoot (it still shares .work\results with the first one).')
    }
}

# The path of the run folder $Name in the place; stops when the place has no marker or the
# name is not one of the suites.
function Get-RunDir([string]$Place, [string]$Name) {
    if (-not $Place -or -not $Place.Trim() -or -not $Name -or $Name -notin $TestRunNames) {
        throw "not a run folder of tools\test.ps1: place '$Place', name '$Name'"
    }
    if (-not (Test-Path -LiteralPath (Join-Path $Place $TestPlaceMarker) -PathType Leaf)) {
        throw "$Place is not a test place made by tools\test.ps1 (no marker file $TestPlaceMarker); nothing in it is removed"
    }
    return (Join-Path $Place $Name)
}

# $false when the run folder does not exist, $true when it exists and has its marker; stops when it
# exists without the marker (then it is not ours, and nothing in it is touched).
function Test-RunDir([string]$Place, [string]$Name) {
    $dir = Get-RunDir $Place $Name
    if (-not (Test-Path -LiteralPath $dir)) { return $false }
    # A run folder that is a link (junction, symbolic link) is never ours: test.ps1 makes plain
    # folders. A marker in the target of the link must not make the target removable.
    $item = Get-Item -LiteralPath $dir -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not $item.PSIsContainer) {
        throw ("the run folder $dir is a link (junction or symbolic link) or not a folder, so nothing in it is removed. " +
            'Remove the link by hand, or choose another test place with -TestRoot.')
    }
    if (Test-Path -LiteralPath (Join-Path $dir $TestRunMarker) -PathType Leaf) { return $true }
    throw ("the folder $dir is not a run folder of tools\test.ps1 (it has no marker file $TestRunMarker), so it is not " +
        'removed. Move it away, or choose another test place with -TestRoot.')
}

# Removes a run folder that has its marker (the marker goes last, so that a folder that could not
# be removed completely is still known as ours). A program that has a file open below it (an
# editor, an indexer, a virus scanner, a shell in that folder) can keep it from going; after a few
# tries the error says so.
function Remove-RunDir([string]$Place, [string]$Name) {
    if (-not (Test-RunDir $Place $Name)) { return }
    $dir = Get-RunDir $Place $Name
    for ($try = 1; ; $try++) {
        try {
            Get-ChildItem -LiteralPath $dir -Force -ErrorAction Stop | Where-Object { $_.Name -ne $TestRunMarker } |
                Remove-Item -Recurse -Force -ErrorAction Stop
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop
            return
        } catch {
            if ($try -ge 5) {
                throw ("the old run folder $dir cannot be removed: another program has a file or folder open below it " +
                    "(an editor, an indexer, a virus scanner, a shell in that folder?). Close it, or choose another test " +
                    "place with -TestRoot. Error: $($_.Exception.Message)")
            }
            Start-Sleep -Milliseconds 400
        }
    }
}

# A new, empty run folder with its marker (an old one is removed first, see Remove-RunDir).
function New-RunDir([string]$Place, [string]$Name) {
    Remove-RunDir $Place $Name
    $dir = Get-RunDir $Place $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Set-Content -LiteralPath (Join-Path $dir $TestRunMarker) -Encoding utf8 -Value 'Run folder of tools\test.ps1 (WinUnionFs); removed by the next run.'
    return $dir
}

# Earlier versions kept the run folders in <repo>\.work\runs. Removes that tree, but only when it
# still looks like the old layout: nothing but plain folders with a suite's name. Anything else
# (a file, another folder, a link) keeps the whole tree. Returns a line for the output, or $null.
function Remove-OldRunsTree([string]$OldRuns) {
    if (-not $OldRuns -or -not $OldRuns.Trim() -or -not (Test-Path -LiteralPath $OldRuns -PathType Container)) { return $null }
    $items = @(Get-ChildItem -LiteralPath $OldRuns -Force)
    $foreign = @($items | Where-Object { -not $_.PSIsContainer -or $_.Name -notin $TestRunNames -or ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })
    if ((Get-Item -LiteralPath $OldRuns -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { $foreign += 'the folder itself is a link' }
    if ($foreign.Count) { return "note: the old run folder $OldRuns was left as it is: it holds something that a test run did not make ($(@($foreign)[0]))" }
    Remove-Item -LiteralPath $OldRuns -Recurse -Force -ErrorAction Stop
    return "removed the old run folder $OldRuns"
}

# Puts this process in a job object that ends every process in it when this process ends (also
# when it is killed): the children that tools\test.ps1 starts (python, winunionfs.exe) are then
# in the job from their start and cannot outlive the run and its lock on the test place. Returns
# $null, or the reason why it could not be done.
function Join-KillOnCloseJob {
    if (-not ('WinUnionFs.KillJob' -as [type])) {
        Add-Type -Namespace WinUnionFs -Name KillJob -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)] public struct BasicLimits {
    public long PerProcessUserTimeLimit; public long PerJobUserTimeLimit; public uint LimitFlags;
    public UIntPtr MinimumWorkingSetSize; public UIntPtr MaximumWorkingSetSize; public uint ActiveProcessLimit;
    public UIntPtr Affinity; public uint PriorityClass; public uint SchedulingClass; }
[StructLayout(LayoutKind.Sequential)] public struct IoCounters { public ulong R, W, O, RB, WB, OB; }
[StructLayout(LayoutKind.Sequential)] public struct ExtLimits {
    public BasicLimits Basic; public IoCounters Io; public UIntPtr ProcessMemoryLimit; public UIntPtr JobMemoryLimit;
    public UIntPtr PeakProcessMemoryUsed; public UIntPtr PeakJobMemoryUsed; }
[DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObjectW(IntPtr sa, string name);
[DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr job, int cls, ref ExtLimits info, uint len);
[DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr proc);
[DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
static IntPtr held = IntPtr.Zero;   // never closed: the job ends with this process
public static int JoinCurrent() {
    if (held != IntPtr.Zero) return 0;
    IntPtr job = CreateJobObjectW(IntPtr.Zero, null);
    if (job == IntPtr.Zero) return Marshal.GetLastWin32Error();
    ExtLimits info = new ExtLimits();
    info.Basic.LimitFlags = 0x2000;   // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    if (!SetInformationJobObject(job, 9, ref info, (uint)Marshal.SizeOf(typeof(ExtLimits)))) return Marshal.GetLastWin32Error();
    if (!AssignProcessToJobObject(job, GetCurrentProcess())) return Marshal.GetLastWin32Error();
    held = job;
    return 0;
}
'@
    }
    $err = [WinUnionFs.KillJob]::JoinCurrent()
    if ($err) { return "the job object could not be set up (Windows error $err)" }
    return $null
}

# Runs a native command and stops when it fails.
function Invoke-Checked([string]$What, [scriptblock]$Block) {
    & $Block
    if ($LASTEXITCODE -ne 0) { throw "$What failed (exit code $LASTEXITCODE)" }
}

# ------------------------------------------------------------------ the reader of a test run
# tools\test.ps1 -Suite all runs a reader on the repository tree (checks DS2 and DS3, ISSUE-29):
# disturb.py with the settings of DS1. These functions are here, not in test.ps1, so that
# tools\selftest.ps1 (P18) can check them. They work on the record $Reader of the caller (made by
# New-ReaderRecord); disturb_checks.py "verdict" reads that record.

# Seconds since 1970 (UTC), as Python's time.time() gives them.
function Get-EpochSeconds { return [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0 }

function New-ReaderRecord([string]$WhyOff) {
    return [ordered]@{ reader = $false; why_off = $WhyOff; started = $false; start_error = ''; pid = 0; start_ticks = 0
        launcher_pid = 0; launcher_ticks = 0; seen_before_first_mount_suite = $false; first_mount_suite = ''
        alive_after_last_suite = $false; last_suite = ''; ended = ''; run_started = ''; suites = @(); stats = ''; events = ''
        started_at = 0.0; stopped_at = 0.0; root = ''; first_mount_suite_at = 0.0; probe_path = ''; probe_at = 0.0
        probe_seen = $false }
}

# True when the reader of the record still runs (same PID and start time).
function Test-ReaderAlive {
    if (-not $Reader.started -or -not $Reader.pid) { return $false }
    $proc = Get-Process -Id $Reader.pid -ErrorAction SilentlyContinue
    return [bool]($proc -and $proc.StartTime.Ticks -eq $Reader.start_ticks -and -not $proc.HasExited)
}

# Called by tools\test.ps1 when the first mount suite starts: records that time and whether the
# reader ran then. DS2 compares that time with the start time in the reader's own statistics.
function Set-ReaderFirstMountSuite([string]$Suite) {
    if ($Reader.first_mount_suite_at) { return }
    $Reader.first_mount_suite = $Suite
    $Reader.first_mount_suite_at = Get-EpochSeconds
    $Reader.seen_before_first_mount_suite = Test-ReaderAlive
}

# After the last suite, before Stop-Reader: makes a new file below the reader's root
# (.work\results\reader-probe-<PID>-<ms>.txt) and waits up to $Seconds until the reader's events
# file names it and a holder of the reader took a new name after it. Records the probe for DS2,
# then removes the file.
function Invoke-ReaderProbe([int]$Seconds = 15) {
    if (-not (Test-ReaderAlive)) { return }
    $dir = Join-Path $Reader.root '.work\results'
    New-Item -ItemType Directory -Force $dir | Out-Null
    $Reader.probe_at = Get-EpochSeconds
    $Reader.probe_path = Join-Path $dir ("reader-probe-$PID-{0}.txt" -f [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    Set-Content -LiteralPath $Reader.probe_path -Value 'a new file for the reader of the test run (check DS2)'
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        $inEvents = $false
        try {
            # the reader keeps its events file open for writing: share read, write and delete
            $fs = [IO.File]::Open($Reader.events, 'Open', 'Read', 'ReadWrite, Delete')
            try { $text = ([IO.StreamReader]::new($fs)).ReadToEnd() } finally { $fs.Dispose() }
            $inEvents = $text.Contains("`t$($Reader.probe_path)")
        } catch { }
        $taken = 0.0
        try { $taken = [double](Get-Content -LiteralPath $Reader.stats -Raw -ErrorAction Stop | ConvertFrom-Json).watch_taken_at } catch { }
        if ($inEvents -and $taken -ge $Reader.probe_at) { $Reader.probe_seen = $true; break }
        Start-Sleep -Milliseconds 200
    }
    Remove-Item -LiteralPath $Reader.probe_path -ErrorAction SilentlyContinue
    Write-Host "reader probe: $(if ($Reader.probe_seen) { 'seen and opened' } else { "not seen within $Seconds s" }) ($($Reader.probe_path))"
}

# Starts the reader on $Root (the repository) with its files in $Dir. It is a child of the caller,
# so it is in the caller's kill-on-close job; with --parent-pid it also ends when the caller ends
# without the job. Needs $Reader and $Python of the caller.
function Start-Reader([string]$Dir, [string]$FirstMountSuite, [string]$Root = $RepoRoot) {
    $Reader.reader = $true
    $Reader.why_off = ''
    $Reader.first_mount_suite = $FirstMountSuite
    $Reader.root = $Root
    $Reader.stats = Join-Path $Dir 'stats.json'
    $Reader.events = Join-Path $Dir 'new-names.txt'
    $py = (Get-Command $Python).Source
    $readerArgs = @('-I', '-X', 'utf8', "`"$(Join-Path $RepoRoot 'tests\system\disturb.py')`"", "`"$Root`"", '--mode', 'both', '--hold-ms', '20',
        '--threads', '4', '--skip', '.git,.venv,target', '--stats', "`"$($Reader.stats)`"", '--events', "`"$($Reader.events)`"",
        '--parent-pid', "$PID", '--watch-new-only')
    $Reader.started_at = Get-EpochSeconds
    try {
        # its output (the last statistics, or the error that ended it) goes to files in $Dir
        $p = Start-Process -FilePath $py -ArgumentList $readerArgs -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput (Join-Path $Dir 'reader.out') -RedirectStandardError (Join-Path $Dir 'reader.err')
    } catch {
        $Reader.start_error = "$($_.Exception.Message)"
        Write-Host "the reader could not start: $($Reader.start_error)"
        return
    }
    $Reader.launcher_pid = $p.Id
    try { $Reader.launcher_ticks = $p.StartTime.Ticks } catch { $Reader.launcher_ticks = 0 }
    # The reader rewrites its statistics every second; the first file names its PID.
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline -and -not $p.HasExited) {
        try {
            $doc = Get-Content -LiteralPath $Reader.stats -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($doc.pid) { $Reader.pid = [int]$doc.pid; break }
        } catch { }
        Start-Sleep -Milliseconds 200
    }
    $proc = if ($Reader.pid) { Get-Process -Id $Reader.pid -ErrorAction SilentlyContinue }
    if (-not $proc) {
        $Reader.start_error = "no statistics with a PID within 20 s (launcher PID $($p.Id), exited: $($p.HasExited))"
        Write-Host "the reader did not start: $($Reader.start_error)"
        return
    }
    $Reader.started = $true
    $Reader.start_ticks = $proc.StartTime.Ticks
    # whether it ran before the first mount suite is recorded when that suite starts
    # (Set-ReaderFirstMountSuite), not here
    Write-Host "reader on the repository tree: PID $($Reader.pid) (disturb.py --mode both --hold-ms 20 --watch-new-only), files in $Dir"
}

# Looks whether the reader still runs (same PID and start time) and ends it by its PID.
function Stop-Reader([string]$LastSuite) {
    $Reader.last_suite = $LastSuite
    if (-not $Reader.started -or $Reader.stopped_at) { return }
    # DS2 compares this time with the reader's own statistics (written every second), so a
    # reader that stopped reading during the run fails DS2 also without the check below.
    $Reader.stopped_at = Get-EpochSeconds
    $proc = Get-Process -Id $Reader.pid -ErrorAction SilentlyContinue
    $ours = $proc -and $proc.StartTime.Ticks -eq $Reader.start_ticks
    $Reader.alive_after_last_suite = [bool]($ours -and -not $proc.HasExited)
    if ($Reader.alive_after_last_suite) {
        Stop-Process -Id $Reader.pid -Force -ErrorAction SilentlyContinue
        $null = $proc.WaitForExit(10000)
        $Reader.ended = "ended by its PID $($Reader.pid) after the last suite"
    } else {
        $Reader.ended = 'it did not run any more after the last suite'
        $err = Join-Path (Split-Path -Parent $Reader.stats) 'reader.err'
        $tail = @(Get-Content -LiteralPath $err -Tail 3 -ErrorAction SilentlyContinue) -join ' | '
        if ($tail) { $Reader.ended += "; its last error output: $tail" }
    }
    # the launcher, when the python on PATH started another process; only the process that this
    # script started (same PID and start time), never a reused PID
    if ($Reader.launcher_pid -and $Reader.launcher_pid -ne $Reader.pid -and $Reader.launcher_ticks) {
        $l = Get-Process -Id $Reader.launcher_pid -ErrorAction SilentlyContinue
        $same = $false
        try { $same = $l -and $l.StartTime.Ticks -eq $Reader.launcher_ticks } catch { $same = $false }
        if ($same) { Stop-Process -Id $Reader.launcher_pid -Force -ErrorAction SilentlyContinue }
    }
    Write-Host "reader: $($Reader.ended)"
}

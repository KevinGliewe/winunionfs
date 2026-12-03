# common.ps1 - shared setup for the scripts in tools\. Dot-source it, do not run it.
#
# It does three things:
#   1. It sets $RepoRoot (the folder that holds Cargo.toml).
#   2. It dot-sources tools\local-env.ps1 if that file exists. That file is not tracked by git. It
#      holds the settings of one machine, for example a private Rust toolchain. See
#      tools\local-env.example.ps1.
#   3. It defines functions that find the build prerequisites. Each one stops with a clear message
#      when something is missing.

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

# Runs a native command and stops when it fails.
function Invoke-Checked([string]$What, [scriptblock]$Block) {
    & $Block
    if ($LASTEXITCODE -ne 0) { throw "$What failed (exit code $LASTEXITCODE)" }
}

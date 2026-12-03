# build.ps1 - builds winunionfs.exe in release mode, or checks the code.
#
# Usage:
#   pwsh -NoProfile -File tools\build.ps1          release build -> target\release\winunionfs.exe
#   pwsh -NoProfile -File tools\build.ps1 -Check   cargo fmt --check, then clippy with warnings as errors
#
# Needs: Rust (the version in rust-toolchain.toml), Visual Studio 2022 or its Build Tools with the
# C++ x64 tools, WinFsp 2.x with the "Developer" feature, and libclang (LLVM) for bindgen. The
# script finds them itself. Machine-specific settings go into tools\local-env.ps1 (not tracked).
#
# @relation(REQ-PRJ-01, scope=file)
param([switch]$Check)

. (Join-Path $PSScriptRoot 'common.ps1')
Initialize-BuildEnv

Push-Location $RepoRoot
try {
    if ($Check) {
        Invoke-Checked 'cargo fmt --check' { cargo fmt --all --check }
        # @relation(REQ-CODE-01, REQ-CODE-02, scope=line)
        Invoke-Checked 'cargo clippy' { cargo clippy --workspace --all-targets --locked -- -D warnings }
        Write-Host 'check passed: rustfmt and clippy (warnings as errors)'
        exit 0
    }
    Invoke-Checked 'cargo build' { cargo build --workspace --release --locked }
} finally { Pop-Location }

$item = Get-Item -LiteralPath $ExePath
$hash = (Get-FileHash -LiteralPath $ExePath -Algorithm SHA256).Hash
Write-Host "built $($item.FullName) ($($item.Length) bytes, SHA-256 $hash)"

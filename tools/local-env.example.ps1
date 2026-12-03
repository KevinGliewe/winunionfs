# local-env.example.ps1 - template for tools\local-env.ps1.
#
# The scripts in tools\ dot-source tools\local-env.ps1 first, if it exists. That file is listed in
# .gitignore, so it can hold paths and settings of one machine. Copy this file to
# tools\local-env.ps1 and keep only the lines you need. Without the file, the scripts use the Rust
# toolchain on PATH and find Visual Studio, WinFsp and libclang by themselves.

# A Rust toolchain that is not the one on PATH (for example a private rustup installation):
# $env:RUSTUP_HOME = 'D:\toolchains\rust\rustup'
# $env:CARGO_HOME  = 'D:\toolchains\rust\cargo'
# $env:PATH = "$env:CARGO_HOME\bin;$env:PATH"

# libclang for bindgen, if it is not in the usual places (LLVM folder, Visual Studio, PATH):
# $env:LIBCLANG_PATH = 'D:\tools\llvm\bin'

# A Python 3.10 or newer that is not the 'python' on PATH (used by tools\test.ps1):
# $env:WINUNIONFS_PYTHON = 'D:\tools\python\python.exe'

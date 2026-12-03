# WinUnionFs

WinUnionFs is a union file system for Windows, written in Rust on top of
[WinFsp](https://winfsp.dev). It works like unionfs-fuse on Linux: it merges several folders
("branches") into one view.

- The lower branches are read-only. The union never changes them.
- One upper branch is writable. All changes go there.
- When you change a file that exists only in a lower branch, the union first copies it to the
  upper branch ("copy-up", also called copy-on-write).
- When you delete a file that exists in a lower branch, the union writes a marker file (a
  "whiteout") in `upper\.unionfs\`, so the lower file stays hidden.
- The merged view can be a drive letter, a folder, or both. One process serves all of them. No
  administrator rights are needed.

## State

Version 0.1.0 is the baseline. It is the Rust port from an earlier lab, imported without a change
in behaviour. On this baseline, the shared test battery gives 47 of 48 checks passed. The one
failure (C8, hard links) is a known limit of WinFsp. The extra checks (9 of 9), the Rust port
checks (6 of 6) and the crash-delete check pass. The CI workflow has not run on GitHub yet.

## Prerequisites

- Windows 10 or 11, x64.
- [WinFsp](https://winfsp.dev/rel/) 2.x. To build, select the "Developer" feature in the
  installer (headers and import library).
- Rust, the version in `rust-toolchain.toml` (rustup installs it on first use).
- Visual Studio 2022 or the Build Tools for Visual Studio 2022, with "Desktop development with
  C++" (MSVC linker and Windows SDK).
- libclang (from [LLVM](https://github.com/llvm/llvm-project/releases), or the Visual Studio
  component "C++ Clang tools for Windows"). bindgen uses it to read the WinFsp headers.
- Python 3.10 or newer, for the system tests only.

The scripts find Visual Studio, WinFsp and libclang by themselves. Settings of one machine (for
example a Rust toolchain that is not on PATH) go into `tools\local-env.ps1`, which git ignores.
See `tools\local-env.example.ps1`.

## Build

```powershell
pwsh -NoProfile -File tools\build.ps1          # release build: target\release\winunionfs.exe
pwsh -NoProfile -File tools\build.ps1 -Check   # rustfmt check and clippy, warnings are errors
```

The exe links the C runtime statically. It loads `winfsp-x64.dll` at run time from the WinFsp
installation, so nothing must be copied next to it.

## Mount

With the scripts (they start the program hidden, wait until the union is usable, and record the
process so that `unmount.ps1` can stop it):

```powershell
# drive T: with a writable upper branch and two read-only branches
pwsh -NoProfile -File tools\mount.ps1 -Drive T -Upper D:\union\upper -Lower D:\union\a,D:\union\b

# a read-only union on a folder (the folder must not exist yet; WinFsp creates it)
pwsh -NoProfile -File tools\mount.ps1 -Folder D:\views\merged -Lower D:\union\a,D:\union\b

pwsh -NoProfile -File tools\unmount.ps1         # stops everything that mount.ps1 started
```

Or call the program directly. The first branch has the highest priority; `--rw` must come first:

```text
winunionfs -m T: [-m D:\views\merged] [--rw D:\upper] --ro D:\a [--ro D:\b ...] [options]
winunionfs --stop PID
```

Run `winunionfs` without arguments to see all options (timeouts, `--threads`, `--no-watch`,
`--no-posix`, `--log FILE` and more). A drive that a normal (not elevated) process mounts is
visible only in the same Windows logon session.

## Test

```powershell
pwsh -NoProfile -File tools\test.ps1                        # all suites, union on drive T:
pwsh -NoProfile -File tools\test.ps1 -Suite unit            # cargo test only, no mount
pwsh -NoProfile -File tools\test.ps1 -Suite battery -FolderMount -Drive R
```

Suites: `unit` (cargo test), `battery` (48 checks), `extra` (X1-X9), `rust` (R1-R6), `crash`
(CD1). Each mount suite makes a fresh test fixture in `.work\runs\`, mounts it, runs the checks
and unmounts. Each suite writes `.work\results\<suite>.json` (ID, title, status and detail per
check) and `<suite>.junit.xml`. The exit code is not 0 when a check fails that is not on the list
of expected failures in `tests\system\expected-failures.txt`. See `tests\system\README.md`.

## Known limits

- Hard links do not work (check C8). WinFsp does not implement them.
- A security descriptor larger than 1 KB makes an open fail with "access denied". The `winfsp`
  crate cannot report a too small buffer to WinFsp, so the union refuses instead of looping.
- Changes made directly in a branch show up through a 10 ms notification timer, not at once.
- If the file system process is killed while a delete is in progress, that delete can be lost
  although the caller saw success. A finished delete never comes back, and a lower file never
  reappears where an upper file was removed.
- Running unmodified on other machines: the scripts are tested on one Windows 10 machine only.

## License

GPL-3.0-only, see `LICENSE`. The `winfsp` and `winfsp-sys` crates are GPL-3.0, and WinFsp itself
is GPLv3 with a FLOSS exception.

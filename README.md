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

## Read this first

WinUnionFs is early software. Version 0.2.0 is its first release. It was tested on one Windows
10 machine only (and on the Windows runner of its CI workflow). Do not use it for data that you cannot
lose: keep a copy of everything that is in the branches.

- When the WinUnionFs process is killed, the next mount repairs the upper branch. This is
  tested (see "State").
- A power loss or a crash of Windows is not covered. After one, the upper branch can be in a
  state that the repair does not expect, and the merged view can then be wrong (ISSUE-20).
- Hard links and some other things do not work (see "Known limits").

## State

Words used below and in `docs\`: the "gate" is the command `tools\check.ps1 -System`, which
runs all checks; a "fault build" is a build with one fix taken out on purpose; a test has
"teeth" when it fails for such a build. "The lab" is a private prototype of this program, first
in C++ and then in Rust; its code is not in this repository, so the checks that need "the
earlier C++ program" cannot be run from this repository alone. Names such as "checker" or
"confirmer" in the change log and the documents mean an independent review of a change. Some
commit hashes in these texts are from before the repository was published and do not exist in it.

Version 0.1.0 is the baseline. It is the Rust port from the lab, imported without a change
in behaviour. On this baseline, the shared test battery gives 47 of 48 checks passed. The one
failure (C8, hard links) is a known limit of WinFsp. The extra checks (9 of 9), the Rust port
checks (6 of 6) and the crash-delete check pass. Milestone M1 (crash consistency) is done: all
17 of its items are Verified, the last two in the final round of M1 (ISSUE-24, the teeth of the
random-kill gate, and ISSUE-29, the reader in the gate; see `docs\04_milestones.sdoc`). The
threat of M1 is a kill of the process, not a power loss. A kill of the process no longer makes hidden lower
content visible, shows an entry under two names, or loses a delete through DeleteFile,
RemoveDirectory or a delete disposition that returned success. A pending delete (SetDelete
while a handle stays open) survives a kill also when its entry was copied up or renamed
meanwhile (ISSUE-23). A delete through FILE_FLAG_DELETE_ON_CLOSE is done when its Cleanup has
run; a kill before that leaves the file in place (see "Known limits" and the change log). The
gate runs the random-kill suite (RK1, and RK2 at named crash points) and 134 unit tests. Which M1
fixes, taken out one at a time, the gate finds is listed in ISSUE-24 (37 fault builds, checked
by hand). The whole gate runs while a reader reads the
repository tree like an editor, and checks that no test union leaves anything in that tree
(DS2, DS3, ISSUE-29); while it runs, the reader can make a few of your saves fail (see
"Test"). Every part of
the journal format has a test in the gate (REQ-FMT-05). Open outside M1: a power loss
(ISSUE-20), the delete of a named stream and a journal that cannot be written (ISSUE-21), a
pending delete of a folder whose new child came and went (ISSUE-27), a program that reads the
test place itself (ISSUE-30), and the checks with the earlier C++ program (REQ-FMT-04,
REQ-FMT-06), which the gate cannot run. The status of every
requirement is in `docs\`;
`tools\progress.py` prints the current counts (see "Requirements and progress").
The CI workflow passed in its first run on GitHub (2026-12-04). Its release job runs only for a
tag `v<version>`; the tag of the first release is `v0.2.0`.

## Install

Note: the project is hosted at github.com/KevinGliewe/winunionfs. The line below needs a
release on GitHub; the first one is 0.2.0. Before that release, the installer was tested only
against a local web server. It was not tried with a real GitHub release, with the real WinFsp
setup or with a change of the real PATH.

Open PowerShell (Windows PowerShell 5.1, the default on Windows 10, or PowerShell 7) as a
normal user and type:

```powershell
irm https://github.com/KevinGliewe/winunionfs/releases/latest/download/install.ps1 | iex
```

`irm` downloads the script `install.ps1` of the latest release, and `iex` runs it. The script:

1. Checks the system: Windows 10 or later, 64-bit x64, PowerShell 5.1 or 7. ARM64 is not
   supported yet.
2. Looks for [WinFsp](https://winfsp.dev) 2.0 or later. WinFsp is a free file system driver;
   WinUnionFs needs it to show the merged view. When it is missing or too old, the script
   downloads the official WinFsp setup from GitHub, checks its SHA-256 and starts it. The setup
   installs a driver, so Windows asks you for administrator consent. If you say no, the script
   stops and installs nothing. The setup runs without its own dialogs, so it does not show the
   licence of WinFsp (GPLv3, see "License").
3. Downloads `winunionfs-<version>-windows-x64.zip` and `SHA256SUMS.txt` of the release. It
   stops when the SHA-256 of the zip is not the one in `SHA256SUMS.txt`.
4. Copies the files of the zip (the program, `LICENSE`, `THIRD-PARTY-LICENSES.txt`,
   `README.md`, `CHANGELOG.md` and the two scripts) to `%LOCALAPPDATA%\Programs\WinUnionFs`.
   This needs no administrator rights. A second run replaces the files (upgrade). If
   WinUnionFs runs from that folder, the script stops and changes nothing.
5. Adds that folder to the PATH of your user. New terminals see it.
6. Runs `winunionfs` once to show that it starts, and prints a mount example.

What it needs: an internet connection to github.com, and administrator consent only when
WinFsp must be installed.

Parameters. `irm | iex` cannot pass parameters, so use this form, or set environment
variables before the line:

```powershell
& ([scriptblock]::Create((irm https://github.com/KevinGliewe/winunionfs/releases/latest/download/install.ps1))) -Version 0.2.0 -NoPathChange
$env:WINUNIONFS_INSTALL_DIR = 'D:\Tools\WinUnionFs'; irm https://github.com/KevinGliewe/winunionfs/releases/latest/download/install.ps1 | iex
```

An unknown option stops the script with an error. It then installs nothing.

| Parameter | Environment variable | What it does |
| --- | --- | --- |
| `-Version X.Y.Z` | `WINUNIONFS_INSTALL_VERSION` | install this release, not the latest |
| `-InstallDir PATH` | `WINUNIONFS_INSTALL_DIR` | another install folder |
| `-NoPathChange` | `WINUNIONFS_INSTALL_NO_PATH_CHANGE=1` | do not change PATH |
| `-SkipWinFsp` | `WINUNIONFS_INSTALL_SKIP_WINFSP=1` | do not check or install WinFsp (you install it yourself) |
| `-DryRun` | `WINUNIONFS_INSTALL_DRY_RUN=1` | print every step and change nothing |
| `-Force` | | use a folder that has files but no manifest of the installer; only the files of the package are overwritten |
| `-BaseUrl URL` | `WINUNIONFS_INSTALL_BASE_URL` | another place for the releases (a mirror; https only, except `http://127.0.0.1` and `http://localhost` for tests) |

The script refuses these install folders: a drive root, the Windows folder, your user profile
and other folders of the system, a folder with files of other programs, a network or device
path (`\\...`), a path that goes through a link (junction or symbolic link), a short 8.3 name,
a name with `;` or `%` (they break PATH), and a folder that other accounts of the computer may
change. The last rule refuses, for example, a new folder directly below `C:\`, because
Windows lets every user change files there. `-Force` does not lift these rules. The script
writes the list of its files to `.winunionfs-install.json` in the install folder. It writes
this list first, so that a second run or the uninstaller can finish after a crash.

`irm | iex` also works in your own setup script, also inside a function, with
`Set-StrictMode` and with `$ErrorActionPreference = 'Stop'`. Your script can rely on this:

- The installer takes its options only from the `WINUNIONFS_INSTALL_*` environment variables.
  It never reads the parameters or `$args` of your script.
- It runs in its own child scope. It does not change your variables, your functions, your
  `Set-StrictMode` or your preferences.
- Your `$PSDefaultParameterValues`, `$WhatIfPreference`, `$ConfirmPreference` and the
  preferences of the message streams (`$InformationPreference`, `$VerbosePreference`, ...) do
  not steer it.
- It never calls `exit`, so your script goes on. Check `$LASTEXITCODE`: 0 on success, 1 on a
  failure.

It does change these, for the whole PowerShell process: `$LASTEXITCODE`, the list `$Error`
and `$StackTrace` (they get entries for errors that the installer handled itself),
`$env:Path` (when it adds the install folder to PATH), and
in Windows PowerShell 5.1 the TLS setting (it adds TLS 1.2). When it changes PATH, it also loads
a small helper type (`WinUnionFsInstall.NativeMethods`) to tell Windows about the change.

It also works when the execution policy is Restricted.

Limits: the script does not resolve a drive letter made with `subst` or a mapped network
drive. It does not check who signed the release (see below).

If Windows PowerShell 5.1 reports an error about a secure channel (TLS) before the script
starts, use this line:

```powershell
[Net.ServicePointManager]::SecurityProtocol = 'Tls12'; irm https://github.com/KevinGliewe/winunionfs/releases/latest/download/install.ps1 | iex
```

**A script from the internet runs with all the rights of your user.** Read it before you run
it. Download it, read it, then run the file:

```powershell
irm https://github.com/KevinGliewe/winunionfs/releases/latest/download/install.ps1 -OutFile install.ps1
notepad install.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -DryRun   # shows the steps, changes nothing
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

`-ExecutionPolicy Bypass` applies to this one call only; it changes no setting. The
`SHA256SUMS.txt` of the release also lists the SHA-256 of `install.ps1`.

What the checksum proves: it finds a broken or cut-off download. It does not prove who made
the release, because `SHA256SUMS.txt`, the zip and `install.ps1` come from the same release.
Your trust rests on HTTPS to github.com and on the GitHub project that publishes the release.
The pinned SHA-256 of the WinFsp setup is in `install.ps1`, so it is only as safe as that
script. The releases are not signed yet.

Uninstall:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\Programs\WinUnionFs\uninstall.ps1"
```

It removes only the files that the installer put there, the folder when it is then empty, and
the PATH entry of the install folder. Your own files in the folder stay. It refuses a folder
whose path goes through a link. WinFsp stays installed, because other programs may use it;
remove it in "Apps and features" of the Windows settings.

To make the release files yourself: `pwsh -NoProfile -File tools\package.ps1` (after
`tools\build.ps1`) writes the zip, `install.ps1` and `SHA256SUMS.txt` to `dist\`.
The zip has `THIRD-PARTY-LICENSES.txt`, the licence notices of the code of other projects in
the program. `pwsh -NoProfile -File tools\licenses.ps1` makes that file again after a change
of `Cargo.lock`; git tracks it, and `tools\licenses.ps1 -Check` (in `tools\check.ps1`, in CI
and in `tools\package.ps1 -ExpectTag`) fails when it is not up to date.
`pwsh -NoProfile -File tests\install\run.ps1` tests the package and the installer locally
(about 2 minutes; no administrator rights, no change of the machine); `tools\check.ps1 -System`
runs it as its step `install`. It does not test the
WinFsp setup, the Windows consent prompt or a change of your real PATH.

## Prerequisites

- Windows 10 (tested) or Windows 11 (not tested yet), x64.
- PowerShell 7 (`pwsh`) for the scripts in `tools\` and `tests\`.
- [WinFsp](https://winfsp.dev/rel/) 2.x. To build, select the "Developer" feature in the
  installer (headers and import library).
- Rust, the version in `rust-toolchain.toml` (rustup installs it on first use).
- Visual Studio 2022 or the Build Tools for Visual Studio 2022, with "Desktop development with
  C++" (MSVC linker and Windows SDK).
- libclang (from [LLVM](https://github.com/llvm/llvm-project/releases), or the Visual Studio
  component "C++ Clang tools for Windows"). bindgen uses it to read the WinFsp headers.
- Python 3.10 or newer, for `tools\check.ps1` and the tests. The steps `docs` and `progress` need
  StrictDoc in `.venv` (see "Requirements and progress").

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

pwsh -NoProfile -File tools\unmount.ps1         # stops what mount.ps1 started (exit 1 if it must leave one alone)
```

Or call the program directly. The first branch has the highest priority; `--rw` must come first:

```text
winunionfs -m T: [-m D:\views\merged] [--rw D:\upper] --ro D:\a [--ro D:\b ...] [options]
winunionfs --stop PID
```

Stop the program with Ctrl+C, or from another terminal with `winunionfs --stop PID`; the PID is
in the line `READY pid=...` that the program prints.

Run `winunionfs` without arguments to see all options (timeouts, `--threads`, `--no-watch`,
`--no-posix`, `--log FILE` and more). A drive that a normal (not elevated) process mounts is
visible only in the same Windows logon session.

## Test

Before a commit, run one command:

```powershell
pwsh -NoProfile -File tools\check.ps1           # format, lint, self-test of the test scripts, unit tests, docs export, progress check
pwsh -NoProfile -File tools\check.ps1 -System   # also release build and all system tests (drive T:)
```

It prints a table of the steps and exits with 1 when one failed. The single test suites:

```powershell
pwsh -NoProfile -File tools\test.ps1                        # all suites, union on drive T:
pwsh -NoProfile -File tools\test.ps1 -Suite unit            # cargo test only, no mount
pwsh -NoProfile -File tools\test.ps1 -Suite battery-folder -Drive R
```

Suites: `unit` (cargo test), `battery` (48 checks on a drive), `battery-folder` (the same on a
folder mount), `extra` (X1-X10), `rust` (R1-R6), `crash` (CD1), `crashwin` (crash windows
CW1-CW18), `kill` (random kills RK1 by 4 threads, `-Kills N`, default 20, the M1 acceptance run
uses 200 or more; and RK2, 48 rounds that end at named crash points, 16 of them directed rounds
with fixed changes, `-KillPoints N`; RK2 fails when a round does not end at its crash point;
about 50 to 55 s; `-Issue23 expected` reports ISSUE-23 cases of the random rounds without a failure),
`watchfault` (watcher faults
WF1-WF6), `disturb` (DS1: 40 merged-folder renames while a helper reads the repository tree like
an editor's file watcher, about 5 s; DS2 and DS3, see below), and, not in `all`,
`crosscheck` (FX1-FX3 with the earlier C++ program; `-CppExe PATH`).

A run of all suites (`test.ps1` without `-Suite`, and so `check.ps1 -System`) also starts a
reader before the first suite: `tests\system\disturb.py` on the repository tree, a stand-in for
an editor's file watcher (it walks the tree and opens each name it finds for 20 ms, and at a
change event it opens each new name for 20 ms; it only reads). It does not open names below
`.git`, `.venv` and `target`, and at a change event it does not open a name that its walk has
already listed (`--watch-new-only`), so that it does not block a save of a file that is already
there. Even so, a save that writes a temp file and renames it over a file can fail with "access
denied" while the walk holds that file (the walk opens each file once per walk, about every 20
s here): in a clone with a walk about every second, 15 of 400 such saves failed with the reader
and 0 of 400 without it. Cargo builds and git commands had no failure with the reader. If you
edit the repository while a full check runs, use `-NoReader` for runs that need not prove
ISSUE-29, or save again when a save fails. The reader runs in the kill-on-close job of `test.ps1` when `test.ps1` was started with
`pwsh -File` (as `check.ps1` does it); a stop of the pipeline also ends it (a real Ctrl+C was
not tested). Start `test.ps1` with `pwsh -File`: a kill of a run started in another way can
leave the union of the running suite mounted until you end it by its PID, and `test.ps1`
prints a note then. The reader is ended
by its PID after the last suite; just before that, `test.ps1` makes a probe file in
`.work\results`, waits until the reader reported and opened it, and removes it. The reader's
statistics and the new names it saw are in `<test place>\reader`. Then two more checks of the
suite `disturb` run: DS2 passes only when the reader ran when the first mount suite started (its
own statistics give its start time), read the repository folder itself with the settings above,
still ran after the last suite, still wrote its statistics, still walked the tree and still opened
folders and files near the end (at most 30 s before it), opened each name that its last full
walk listed, listed at least 90 % of the tree in that walk, saw and opened the probe file, and
every other check of the run passed; DS3 passes
when nothing of a test union (branches, folder mount points, mount logs and state files,
markers) is below the repository. This is the automated proof of ISSUE-29. `test.ps1 -NoReader`
runs all suites without the reader; DS2 and DS3 are then skipped, and such a run does not prove
ISSUE-29. `check.ps1` never uses `-NoReader`. A run of single suites has no reader. The reader
costs little time: in the confirmation of the final round of M1 all suites with the reader (the
step `system` of `check.ps1 -System`) took 153 and 155 s, and the whole `check.ps1 -System` 226
and 229 s; an
earlier round measured about 133 s with the reader and 130 s with `-NoReader`.

Each mount suite removes its old run folder, makes a fresh test fixture in a new one, mounts it,
runs the checks and unmounts. The run folders (branches, folder mount points, logs of the mounts)
are in the test place, outside the repository: by default `winunionfs-tests` in the temp folder of
the user. `-TestRoot PATH` (also for `check.ps1`) or the environment variable
`WINUNIONFS_TEST_ROOT` (for example in `tools\local-env.ps1`) choose another folder; spaces in
the path are fine. `test.ps1` prints the place once per run. It refuses a place inside the
repository, because an editor, an indexer or the docs server reads the repository tree and opens
the new files there, which makes folder renames in the tests fail (ISSUE-29). When an old run
folder cannot be removed because another program holds a file in it, the suite stops with a
message that says so. The results stay in the repository (see below).

`test.ps1` removes and makes again the run folder of each suite in the test place
(`<place>\battery`, `<place>\rust`, ...). So that a wrong place cannot delete your own folders,
it uses only a new or empty folder or one that it made itself (marker file
`.winunionfs-test-place`), and it removes only run folders with their marker file
(`.winunionfs-test-run`). It also refuses a drive root, a folder of the system or of the user
(temp, profile, documents, ...), a folder above the repository, and a path longer than 160
characters (deeper test paths would pass the Windows limit of 260 characters). Only one test run
at a time can use a test place; a second run at the same time stops at once, so give it its own
`-TestRoot` (both runs still write `.work\results`). The lock lasts as long as `test.ps1` runs;
when it was started with `pwsh -File`, a kill of `test.ps1` also ends the python and union
processes it started (a job object), so they cannot go on using the place. It refuses a run
folder that is a link, and it stops only a union whose PID, exe and start time match the record
of `tools\mount.ps1`. After a full run the test place holds about 9500 files and 640 MB; it
stays until the next run.
`tools\selftest.ps1` (a step of `check.ps1`) checks these rules, the rules of DS2 and DS3, and
the reader itself (P15 to P18) with 134 checks in about 55 s; one of its
checks mounts a union of scratch folders on the drive of `check.ps1` (skipped when the drive is
in use or the release exe is missing), and one mounts such a union on a folder in its scratch
folder (skipped when the release exe is missing). `tools\unmount.ps1` keeps the record of a
process that it cannot prove to be ours (an older record without a start time), prints how to
stop it, and exits with 1.

`pwsh -NoProfile -File tools\coverage.ps1 [-Html]` measures the line and function coverage of the
unit tests (about 30 s, no mount). It builds in its own folder `target\coverage`, writes
`.work\coverage\summary.txt`, `report.txt` and `functions.txt` (with `-Html` also the folder
`html`), and prints the coverage of the core module (`src\union.rs`, `src\journal.rs`). It needs
the rustup component `llvm-tools` of the pinned compiler (`rustup component add llvm-tools`) and
stops with a message when it is missing. It is not a step of `check.ps1`.

Crash consistency (what holds when the process is killed, and how it is tested) is described in
the section "Crash consistency" of `docs\02_requirements.sdoc`. Each suite writes
`.work\results\<suite>.json` (ID, title, status and detail per check) and `<suite>.junit.xml`.
The exit code is not 0 when a check fails that is not on the list of expected failures in
`tests\system\expected-failures.txt`. A check script that runs longer than `-TimeoutMinutes`
(default 30) is ended, and its suite fails. See `tests\system\README.md`.

## Requirements and progress

[StrictDoc](https://strictdoc.readthedocs.io) is a tool that keeps requirements in text files and
links them to code and tests. The documents are in `docs\`: goals (`01_goals.sdoc`), requirements
(`02_requirements.sdoc`), issues (`03_issues.sdoc`) and milestones
(`04_milestones.sdoc`). Each requirement has a STATUS and a MILESTONE:

- **Verified**: a linked test proves it and passed in the last full run, or an automated check
  (lint, build) enforces it and passed.
- **Implemented**: the code exists, but no linked test proves the whole requirement yet.
- **In progress**, **Backlog**: work not done yet. **Not planned**: a reason is given.

Code and tests point to requirements with `@relation(REQ-...)` markers in comments. The system
tests write their results for StrictDoc to `docs\test-reports\` (git ignores them).

```powershell
python -m venv .venv                                              # once
.venv\Scripts\python.exe -m pip install --require-hashes -r tools\strictdoc\requirements.lock.txt
.venv\Scripts\python.exe tools\progress.py                        # status counts per milestone and goal
pwsh -NoProfile -File tools\docs.ps1                              # HTML export to .work\docs
pwsh -NoProfile -File tools\docs.ps1 -Serve                       # web server on 127.0.0.1:5111
```

## Known limits

- Hard links do not work (check C8). WinFsp does not implement them.
- A security descriptor larger than 1 KB makes an open fail with "access denied". The `winfsp`
  crate cannot report a too small buffer to WinFsp, so the union refuses instead of looping.
- Changes made directly in a branch show up through a 10 ms notification timer, not at once.
- If the file system process is killed, a delete through DeleteFile, RemoveDirectory or a delete
  disposition (SetFileInformationByHandle) that returned success stays done at the next mount by
  WinUnionFs (M1, delete-intent journal), and a lower file never reappears where an upper file
  was removed. A handle opened with FILE_FLAG_DELETE_ON_CLOSE writes no journal record: its
  delete is done when the Cleanup of the last handle has run. A kill before that leaves the file
  in place (the old view), also when the program's CloseHandle of the last handle had already
  returned. The mount never deletes a file because of such an open. A delete that is pending
  (SetDelete while a handle stays open) is finished at the next mount also when its entry was
  copied up or renamed meanwhile, or at the moment of the kill (ISSUE-23). Not covered (see
  ISSUE-21 and ISSUE-27 in `docs/03_issues.sdoc`): the delete of a named stream; a pending
  delete of a lower-only folder in which a new entry is created and removed again before the
  close (if the entry stays, the delete fails anyway: the folder is not empty); a journal file that cannot be
  made or written, or an upper entry without a readable file ID; and a next mount by the earlier
  C++ program, which removes the journal. A power loss is not covered
  (ISSUE-20).
- A folder cannot be renamed while another program has a file or folder open below it in the
  upper branch (an editor, an indexer, a virus scanner). The rename fails with "access denied",
  the view stays as it was, and a new try works once the other program lets go. Plain NTFS
  folders behave the same way (ISSUE-30). The system tests keep their branches outside the
  repository (in the temp folder by default), so a program that reads the repository tree does
  not see their files (ISSUE-29); such a program was the likely cause of one failed check run. A
  program that reads the test place itself,
  for example a virus scanner, still can; a refused folder rename in a check says so in its
  failure text.
- Running unmodified on other machines: the scripts are tested on one Windows 10 machine only.

## License

Copyright (C) 2026 the WinUnionFs authors (see the git history). GPL-3.0-only, see `LICENSE`.

WinUnionFs needs WinFsp and is built with the `winfsp` and `winfsp-sys` crates (GPL-3.0).
WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos,
<https://github.com/winfsp/winfsp>. WinFsp is offered under GPLv3 with a FLOSS exception, or
under a commercial licence. Parts of the design of WinUnionFs follow the passthrough sample of
WinFsp.

The program also contains the Rust standard library and Rust crates under the MIT, Apache-2.0
and similar licences (see `Cargo.lock`). `THIRD-PARTY-LICENSES.txt` has their copyright and
licence notices; it is in the repository and in the release zip. For the standard library it
has the notices of std itself, of its parts with other licences (for example the Unicode
tables of core, Unicode-3.0) and of the crates that std links (hashbrown, rustc-demangle,
cfg-if, windows-link), as the notice file `COPYRIGHT-library.html` of the Rust toolchain lists
them.

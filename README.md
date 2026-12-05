# WinUnionFs

[![CI](https://github.com/KevinGliewe/winunionfs/actions/workflows/ci.yml/badge.svg)](https://github.com/KevinGliewe/winunionfs/actions/workflows/ci.yml)

WinUnionFs merges several folders into one drive or folder on Windows (a *union*), like
unionfs-fuse on Linux. All changes go to one extra folder, so the original folders never
change. It is written in Rust and runs on [WinFsp](https://winfsp.dev).

```powershell
irm https://github.com/KevinGliewe/winunionfs/releases/latest/download/install.ps1 | iex
winunionfs -m T: --rw D:\work\changes --ro D:\data\base
```

Now `T:` shows `D:\data\base`. You can edit, rename and delete there, and `D:\data\base` stays
as it was. Mounting needs no administrator rights.

## How it works

Each merged folder is a *branch*. The first one (`--rw`) is the *upper* branch: it is writable
and gets all changes. The others (`--ro`) are *lower* branches: they are only read.

```text
                +--------------+---------------------+--------------------+
 T:\            | notes.txt    | config.ini (edited) | (hidden)           |
                +------^-------+----------^----------+---------^----------+
 upper  --rw    |      |       | edited copy         | TODO.TXT_HIDDEN~   |
                +------|-------+---------------------+--------------------+
 lower  --ro    | notes.txt    | config.ini          | todo.txt           |
                +--------------+---------------------+--------------------+
```

Read it from the bottom up: a higher layer covers the name below; a whiteout covers it with nothing.

- **Read.** A name comes from the first branch that has it, in command-line order.
- **Write.** Before the first change to a lower file, WinUnionFs copies it to the upper branch
  and changes the copy. This is the *copy-up*.
- **Delete.** A delete of a lower file writes a *whiteout*: an empty marker file
  `.unionfs\<name>_HIDDEN~` in the upper branch. It hides the lower file, also after the next
  mount. A rename of a lower file is a copy-up plus a whiteout of the old name.
- **Live changes.** Direct changes in a branch show in the merged view; `.unionfs` never does.
- **Kill.** Each change runs in a fixed order of steps, and deletes go into a journal file
  before WinUnionFs reports success. After a kill, the next mount finishes open deletes and
  removes half-made copies. Some cases are not covered: see [known limits][limits].

## Demo

A real session. `D:\demo\base` holds `config.ini`, `notes.txt` and `todo.txt`;
`D:\demo\changes` is empty. Two terminals:

```text
PS> winunionfs -m T: --rw D:\demo\changes --ro D:\demo\base    # terminal 1
09:25:25.721 mounted T:
09:25:25.723 READY pid=17336 branches: RW \\?\D:\demo\changes RO \\?\D:\demo\base ...

PS> Add-Content T:\config.ini 'debug=1'            # terminal 2: change a lower file
PS> Get-Content D:\demo\base\config.ini             # the original did not change
debug=0
PS> Rename-Item T:\todo.txt done.txt               # rename a lower file
PS> Get-ChildItem D:\demo\changes -Force -Name     # copy-up and the new name
.unionfs
config.ini
done.txt
PS> Get-ChildItem D:\demo\changes\.unionfs -Force -Name   # the whiteout of todo.txt
.copyup_TMP~
TODO.TXT_HIDDEN~
PS> Set-Content D:\demo\base\later.txt 'new'       # a direct change in a branch
PS> Get-ChildItem T:\ -Name
config.ini
done.txt
later.txt
notes.txt
PS> winunionfs --stop 17336                        # stops the union of terminal 1
```

## What you can do with it

- Try changes on a folder that must stay clean: a game or mod folder, a data set, a tool.
- See exactly what a program changed: everything it wrote is in the upper folder.
- Give tests or builds a fresh writable view of the same read-only data on every run.
- Show folders from several disks as one tree. Leave out `--rw` for a read-only union.

## Install

Open PowerShell (Windows PowerShell 5.1 or PowerShell 7) as a normal user:

```powershell
irm https://github.com/KevinGliewe/winunionfs/releases/latest/download/install.ps1 | iex
```

- It installs WinFsp 2.x if it is missing or too old (this step asks for administrator consent).
- It checks the download against `SHA256SUMS.txt`.
- It copies the program to `%LOCALAPPDATA%\Programs\WinUnionFs` and adds it to your user PATH.

It needs Windows 10 or later, x64. To change the install folder or other options, see
"Installer details" in [docs/DEVELOPMENT.md][dev]. To read the script before you run it:

```powershell
$url = 'https://github.com/KevinGliewe/winunionfs/releases/latest/download/install.ps1'
irm $url -OutFile install.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -DryRun
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

Uninstall (WinFsp stays; with another install folder, use the command the installer printed):

```powershell
$u = "$env:LOCALAPPDATA\Programs\WinUnionFs\uninstall.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -File $u
```

## Command line

```text
winunionfs -m MOUNTPOINT [-m MOUNTPOINT2] [--rw DIR] --ro DIR [--ro DIR ...] [options]
winunionfs --stop PID
```

- `-m` takes a free drive letter (`T:`) or a folder that does not exist yet. Repeat it to show
  the same union in more places; one process serves all of them.
- `--rw` must come first. `--ro` branches have priority in command-line order.
- Stop with Ctrl+C, or with `winunionfs --stop PID` (the PID is in the `READY` line). Run
  `winunionfs` without arguments for all options (`--log FILE`, `--no-watch`, timeouts, ...).

## Measured

- Test battery: 48 tests that mount a real union and use it like a program would. 47 pass, on
  a drive and on a folder mount; the one failure is the hard-link test.
- 134 unit tests. One checks 2000 random branch layouts against a simple reference.
- Kill test: 250 kills at random moments during changes. Each next mount showed the right state.

Speed (development build of 2026-12-03, drive mount, branches on one NTFS disk, 8-round median):

| Operation | Total | Per file |
| --- | --- | --- |
| create 2000 files of 100 bytes | 2.08 s | about 1.0 ms |
| open, read and close 3000 lower files of 100 bytes | 3.63 s | about 1.2 ms |
| delete 2000 lower files (2000 whiteouts) | 1.56 s | about 0.8 ms |

## Compared with other ways

- **unionfs-fuse** (Linux): the same rules as unionfs-fuse with `-o cow`. WinUnionFs shows a
  drive or folder that looks like NTFS to programs (case-insensitive names, named streams,
  access control lists). It always does copy-up, and it has the delete journal.
- **A copy** of the folder costs the full space and time. A **junction** or `subst` gives a
  folder a second name, but does not merge folders, and changes go into the original.

## Status and limits

- Early software: 0.2.0 is the first release. Back up the upper folder if its changes matter.
- A kill of the process is repaired at the next mount. A power loss or a Windows crash is not.
- Hard links do not work (WinFsp does not support them).
- A drive mounted without administrator rights is visible only in your own logon session.
- The releases are not signed. The checksum finds a broken download, not a fake one.
- WinFsp must be installed. Its setup asks for administrator consent, because it adds a driver.
- More, in detail: [known limits][limits].

## FAQ

**Does it ever write to a `--ro` folder?** No. A test writes through the union and then checks
that the lower branches have the same names, content, times and attributes as before.

**Do my changes stay after I stop it?** Yes, in the upper folder. The next mount shows them
again. To undo all changes, stop the union and empty the upper folder, `.unionfs` included.

## Development

Build, tests and milestones: [docs/DEVELOPMENT.md][dev]. Changes: [CHANGELOG.md](CHANGELOG.md).

## License

Copyright (C) 2026 the WinUnionFs authors (see the git history). GPL-3.0-only, see `LICENSE`.

WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos,
https://github.com/winfsp/winfsp (GPLv3 with a FLOSS exception). WinUnionFs uses the `winfsp`
and `winfsp-sys` crates (GPL-3.0); parts of its design follow the passthrough sample of WinFsp.

The licence notices of the Rust standard library and the other crates in the program are in
`THIRD-PARTY-LICENSES.txt` (in the repository and in the release zip).

[dev]: https://github.com/KevinGliewe/winunionfs/blob/main/docs/DEVELOPMENT.md
[limits]: https://github.com/KevinGliewe/winunionfs/blob/main/docs/DEVELOPMENT.md#known-limits

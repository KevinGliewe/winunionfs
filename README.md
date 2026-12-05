# WinUnionFs

[![CI](https://github.com/KevinGliewe/winunionfs/actions/workflows/ci.yml/badge.svg)](https://github.com/KevinGliewe/winunionfs/actions/workflows/ci.yml)

WinUnionFs merges several folders into one drive or folder on Windows, like unionfs-fuse on
Linux. You see the files of all folders at once. Every change goes to one extra folder, so
the original folders never change. It is written in Rust and runs on [WinFsp](https://winfsp.dev).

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

- **Read.** A name comes from the first branch that has it, in command-line order. Names
  match without regard to case, as on NTFS.
- **Write.** Before the first change to a lower file, WinUnionFs copies it to the upper branch
  and changes the copy. This is the *copy-up*.
- **Delete.** A delete of a lower file writes a *whiteout*: an empty marker file
  `.unionfs\<name>_HIDDEN~` in the upper branch. It hides the lower file, also after the next
  mount. A rename of a lower file is a copy-up plus a whiteout of the old name.
- **Live changes.** A watcher on each branch reports direct changes in a branch folder, and
  the merged view shows them. The `.unionfs` folder itself never shows.

**Repair after a kill.** Each change is done in a fixed order of steps on disk, and each
delete goes into a journal (`.unionfs\.copyup_TMP~\delete-intents.log`) before WinUnionFs
answers. If the process is killed, the next mount finishes the open deletes and removes half
copies. Each change then shows either as before or as after, never half done.

## Demo

A real session. `D:\demo\base` holds `config.ini`, `notes.txt` and `todo.txt`;
`D:\demo\changes` is empty. Two terminals:

```text
PS> winunionfs -m T: --rw D:\demo\changes --ro D:\demo\base
09:25:25.721 mounted T:
09:25:25.723 READY pid=17336 branches: RW \\?\D:\demo\changes RO \\?\D:\demo\base ...

# terminal 2
PS> Add-Content T:\config.ini 'debug=1'            # change a lower file
PS> Get-Content D:\demo\base\config.ini             # the original did not change
debug=0
PS> Rename-Item T:\todo.txt done.txt               # rename a lower file
PS> Get-ChildItem D:\demo\changes -Force -Name     # copy-up and the new name
.unionfs
config.ini
done.txt
PS> Get-ChildItem D:\demo\changes\.unionfs -Force -Name
.copyup_TMP~
TODO.TXT_HIDDEN~                                    # whiteout of the old name
PS> Set-Content D:\demo\base\later.txt 'new'       # a direct change in a branch
PS> Get-ChildItem T:\ -Name
config.ini
done.txt
later.txt
notes.txt
PS> winunionfs --stop 17336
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

The script installs WinFsp 2.x when it is missing (official setup, pinned SHA-256), checks the
release zip against `SHA256SUMS.txt`, copies the files to `%LOCALAPPDATA%\Programs\WinUnionFs`
and adds that folder to your user PATH. It needs Windows 10 or later on x64 (tested on 10).

`irm | iex` takes no parameters, so options are environment variables such as
`WINUNIONFS_INSTALL_DIR` ([all options](docs/DEVELOPMENT.md#installer-details)). To read the
script first:

```powershell
irm https://github.com/KevinGliewe/winunionfs/releases/latest/download/install.ps1 -OutFile install.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -DryRun
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

Uninstall (it removes only what the installer put there; WinFsp stays):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\Programs\WinUnionFs\uninstall.ps1"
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

- 47 of 48 system checks pass, on a drive and on a folder mount. The failure is hard links.
- 134 unit tests. One of them compares 2000 random branch layouts with a model.
- Kill test: 250 kills of the process at random moments while it changes files, each followed
  by a new mount and a compare with a model. No violation.

Speed through a drive mount, both branches on one NTFS disk, median of 8 rounds (2026-12-03):

| Operation | Time |
| --- | --- |
| create 2000 files of 100 bytes | 2.08 s |
| open, read and close 3000 lower files of 100 bytes | 3.63 s |
| delete 2000 lower files (2000 whiteouts) | 1.56 s |

## Compared with other ways

- **unionfs-fuse** (Linux): the same rules for branches, copy-up and whiteouts. WinUnionFs
  shows a drive or folder that looks like NTFS to programs (case-insensitive names, named
  streams, access control lists). It has one writable branch and the delete journal.
- **A copy** of the folder costs the full space and time. A **junction** or `subst` gives a
  folder a second name, but does not merge folders, and changes go into the original.

## Status and limits

- Early software: 0.2.0 is the first release. Keep a copy of data you cannot lose.
- A kill of the process is repaired at the next mount. A power loss or a Windows crash is not.
- Hard links do not work (WinFsp does not support them).
- A drive mounted without administrator rights is visible only in your own logon session.
- The releases are not signed. The checksum finds a broken download, not a fake one.
- WinFsp must be installed. Its setup asks for administrator consent, because it adds a driver.
- More, in detail: [known limits](docs/DEVELOPMENT.md#known-limits).

## FAQ

**Does it ever write to a `--ro` folder?** No. A system test writes through the union and
checks that no new name appears in the lower branches.

**How do I undo all changes?** Stop the union and empty the upper folder, `.unionfs` included.

## Development

Build, tests, requirements tracking and milestones: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).
Changes: [CHANGELOG.md](CHANGELOG.md).

## License

Copyright (C) 2026 the WinUnionFs authors (see the git history). GPL-3.0-only, see `LICENSE`.

WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos,
https://github.com/winfsp/winfsp. WinUnionFs uses the `winfsp` and `winfsp-sys` crates
(GPL-3.0); parts of its design follow the passthrough sample of WinFsp.

The licence notices of the Rust standard library and the other crates in the program are in
`THIRD-PARTY-LICENSES.txt` (in the repository and in the release zip).

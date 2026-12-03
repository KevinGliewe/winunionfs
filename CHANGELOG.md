# Changelog

All notable changes to this project are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the version numbers follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- `@relation` markers that link the Rust code and the system tests to the requirements in
  `docs\`. The code itself did not change.
- `tools/check.ps1`: one command before a commit (format, lint, unit tests, StrictDoc export,
  progress check; with `-System` also the release build and all system tests).
- `tools/test.ps1` writes StrictDoc test reports to `docs/test-reports/`, and has the suite
  `battery-folder` (`all` now includes it).
- `tools/progress.py --checks-passed`: requirements that a lint or the build enforces can be
  Verified through the named automated check.

### Changed

- Requirement statuses now rest on runs in this repository. An independent review narrowed
  eleven statements to what the linked tests prove, and added three requirements (REQ-APP-08 to
  REQ-APP-10) and one open item (OPEN-19).
- CI: WinFsp 2.2 installer with a SHA-256 check, and the StrictDoc export and progress check.
  Each command of the StrictDoc step is checked on its own, so a failed export is not hidden.

### Fixed

- `tools/test.ps1` has a time limit for each check script (`-TimeoutMinutes`, default 30). A
  check that hangs used to keep the suite and the mount forever. Now the script is ended, the
  suite gets an ERROR result, and the union is unmounted.
- `crash_delete.py` (CD1) writes a FAIL result when the file is gone after the remount, instead
  of stopping with a Python error. So the report says why the check failed.

## [0.1.0] - 2026-12-03

### Added

- Baseline imported from the lab port of WinUnionFs to Rust (on the `winfsp` crate 0.13.2). The
  file system behaves exactly as the lab build: same command line, same on-disk format
  (`upper\.unionfs\<path>_HIDDEN~` and `_OPAQUE~`), POSIX unlink and rename, whiteout first on
  delete.
- Cargo workspace with one crate, `crates/winunionfs`. The crate is now a library plus a thin
  binary. The option parsing moved from `main` into `cli.rs`, without a change in behaviour.
- Unit tests (`cargo test`) for the path helpers, case handling, whiteout and marker names, and
  the option parsing.
- `tools/build.ps1`, `tools/test.ps1`, `tools/mount.ps1` and `tools/unmount.ps1`.
- System tests in `tests/system`: the 48-check battery, extra checks X1-X9, Rust checks R1-R6
  and the crash-delete check CD1, with JSON and JUnit XML results.
- CI workflow for a Windows runner (not run on GitHub yet).

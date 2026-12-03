# Changelog

All notable changes to this project are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the version numbers follow
[Semantic Versioning](https://semver.org/).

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

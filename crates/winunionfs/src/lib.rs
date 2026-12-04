//! winunionfs: a unionfs-fuse style union file system for Windows on WinFsp.
//!
//! Port of WinUnionFsNative (winunionfs.cpp, C++) to Rust on the `winfsp` crate, with the same
//! command line, semantics and on-disk format (upper\.unionfs\<rel>_HIDDEN~ / _OPAQUE~), so the
//! C++ and the Rust version can mount the same branches.
//!
//! The library holds all the code. The binary (`main.rs`) only calls [`app::run`]. Tests use the
//! modules directly.
//!
//! Copyright (C) 2026 the WinUnionFs authors. GNU General Public License version 3.
//! The structure follows winunionfs.cpp, which follows the WinFsp passthrough sample (GPLv3,
//! Copyright (C) Bill Zissimopoulos); the winfsp crate is GPL-3.0 as well.

// @relation(REQ-CODE-02, scope=line)
#![deny(unsafe_op_in_unsafe_fn)]

pub mod app;
pub mod cli;
pub mod crash;
pub mod fault;
pub mod fs;
pub mod journal;
pub mod log;
pub mod memo;
pub mod union;
pub mod watch;
pub mod win;
pub mod wstr;

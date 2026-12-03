//! winunionfs: a unionfs-fuse style union file system for Windows on WinFsp.
//!
//! Copyright (C) 2026 the WinUnionFs authors. GNU General Public License version 3.
//! The code lives in the library of this package; see `lib.rs`.

fn main() {
    winunionfs::app::run()
}

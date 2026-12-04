//! Named crash points for the crash tests.
//!
//! A crash point is a place between two steps of a change to the upper branch. The test option
//! `--test-crash-at NAME` (or `NAME#N` for the N-th time the point is reached) makes the process
//! end itself at that point, with exit code 99, as if it had been killed there. The system tests
//! then mount the same branches again and check the merged view.
//!
//! Cost in normal use: one relaxed load of an atomic flag per point. The name is only compared
//! when the option was given.
//!
//! The process ends through `std::process::exit`. That ends all other threads at once, like a
//! kill, but unlike TerminateProcess it then runs the DLL detach code of the process (WinFsp's
//! DllMain calls its finalize functions there) and Rust flushes stdout. Whether that detach code
//! touches the mounted volume was not checked in the WinFsp source; the crash-window checks that
//! use a real kill (CW10 and CW12, TerminateProcess by PID) and the random-kill suite cover the
//! difference.
//!
//! Unit tests use a second way: a test thread can name a point with [`stop_here_in_this_thread`].
//! The point then unwinds the thread with a [`Stopped`] payload, and the test looks at the
//! branches as a crash at that point would leave them. This exists only in test builds.

use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};

/// Every crash point. The option parser accepts only these names.
/// @relation(REQ-CRASH-05)
pub const POINTS: &[&str] = &[
    // delete (Union::remove_entry) of an entry that a lower branch still shows: no step on disk
    // is done yet. A step that must come after the whiteout (dropping the markers below a
    // folder) shows here when it comes too early.
    "delete.before-whiteout",
    // delete (Union::remove_entry): the whiteout is written, the upper entry is still there
    "delete.after-whiteout",
    // Cleanup with the delete flag: nothing of the delete is done yet (WinFsp will report it done)
    "cleanup.before-delete",
    // SetDelete: the delete intent is recorded, the callback has not returned yet
    "setdelete.after-intent",
    // Close of a handle that was opened with FILE_DELETE_ON_CLOSE (also one whose open WinFsp
    // refused after the Open callback, for example with a sharing violation); such a handle
    // records no delete intent, so the next mount must delete nothing (check CW13)
    "close.doc-handle",
    // create (fs.rs): the new upper entry exists, the markers of the name are not changed yet
    "create.after-entry",
    // a new entry on a deleted name (Union::clear_whiteout_for_new_entry)
    "newentry.after-opaque",
    "newentry.after-unhide",
    // rename (Union::rename)
    "rename.after-copyup",
    "rename.after-whiteout",
    "rename.after-move",
    "rename.after-old-markers",
    "rename.case.after-opaque",
    // rename: every step on disk is done; the open nodes do not have their new names yet, and
    // their delete intents are not written again yet (ISSUE-23)
    "rename.before-rekey",
    // copy-up of a file (Union::copy_file_to_upper): the temp copy is complete, not moved yet
    "copyup.after-temp",
    // copy-up (Union::place_tmp, and the folder of a pending delete): the temp copy has just
    // moved into place; the caller has done no step after the move yet. A step that must come
    // before the move (the `A` line of a pending delete, ISSUE-23) is then on disk, a step after
    // it is not, so a wrong order of the two shows at this point.
    "copyup.after-place",
    // copy-up of a node (Union::ensure_upper_locked): the upper copy of the file or folder is in
    // place, the delete intent of the node is not written again yet (ISSUE-23)
    "copyup.after-move",
    // copy-up for a named stream of a lower file: the main file is copied up and in place, the
    // node of the main file is not switched to it yet (ISSUE-23)
    "copyup.stream.after-move",
];

static ARMED: AtomicBool = AtomicBool::new(false);
static TARGET: OnceLock<(String, u32)> = OnceLock::new();
static HITS: AtomicU32 = AtomicU32::new(0);

/// Splits `NAME` or `NAME#N` and checks the name. Returns None for an unknown name or a bad N.
pub fn parse(spec: &str) -> Option<(String, u32)> {
    let (name, n) = match spec.split_once('#') {
        Some((a, b)) => (a, b.parse::<u32>().ok().filter(|&n| n > 0)?),
        None => (spec, 1),
    };
    POINTS.contains(&name).then(|| (name.to_string(), n))
}

/// Arms the crash point that `--test-crash-at` named. Called once at start.
pub fn arm(name: String, nth: u32) {
    if TARGET.set((name, nth)).is_ok() {
        ARMED.store(true, Ordering::Release);
    }
}

/// A named crash point. Does nothing unless the option named this point.
#[inline]
pub fn point(name: &'static str) {
    if ARMED.load(Ordering::Relaxed) {
        hit(name);
    }
    #[cfg(test)]
    unit::check(name);
}

#[cold]
fn hit(name: &'static str) {
    debug_assert!(POINTS.contains(&name), "crash point {name} is not in POINTS");
    let Some((target, nth)) = TARGET.get() else { return };
    if target != name {
        return;
    }
    let n = HITS.fetch_add(1, Ordering::AcqRel) + 1;
    if n == *nth {
        crate::log!("TEST: crash point {} (hit {}): the process ends now", name, n);
        std::process::exit(99);
    }
}

/// The unwind payload of a unit-test stop.
#[cfg(test)]
pub struct Stopped(pub &'static str);

#[cfg(test)]
pub use unit::{clear_stop_in_this_thread, stop_here_in_this_thread};

#[cfg(test)]
mod unit {
    use std::cell::Cell;

    thread_local! {
        static STOP: Cell<Option<(&'static str, u32)>> = const { Cell::new(None) };
    }

    /// Unit tests: the `nth` time this thread reaches crash point `name`, it unwinds with
    /// `Stopped(name)`. `std::panic::resume_unwind` is used, so no panic message is printed.
    pub fn stop_here_in_this_thread(name: &'static str, nth: u32) {
        assert!(super::POINTS.contains(&name), "unknown crash point {name}");
        STOP.with(|s| s.set(Some((name, nth))));
    }

    /// Unit tests: forget a stop that was not reached.
    pub fn clear_stop_in_this_thread() {
        STOP.with(|s| s.set(None));
    }

    pub fn check(name: &'static str) {
        let stop = STOP.with(|s| match s.get() {
            Some((n, k)) if n == name => {
                if k <= 1 {
                    s.set(None);
                    true
                } else {
                    s.set(Some((n, k - 1)));
                    false
                }
            }
            _ => false,
        });
        if stop {
            std::panic::resume_unwind(Box::new(super::Stopped(name)));
        }
    }
}

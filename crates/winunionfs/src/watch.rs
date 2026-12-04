//! Branch watchers: a ReadDirectoryChangesW thread per branch maps each change to a union path
//! and queues a notification for every mount. The crate exposes FspFileSystemNotify only through
//! its timer API (`NotifyingFileSystemContext`), so each mount drains its queue on a short timer
//! (see `fs.rs`) instead of calling FspFileSystemNotify from the watcher thread like the C++ version.
//!
//! A watch can end in three ways besides the stop: the branch folder cannot be opened (for
//! example because it was deleted, or its drive went away), a ReadDirectoryChangesW request ends
//! with an error, or the thread panics. In all three cases the supervisor loop of the thread
//! ([`supervise`]) writes a log line, drops the cached data, waits a short time that grows with
//! each failure in a row ([`retry_delay_ms`]) and starts the watch again. The changes that
//! happen while no watch runs are not reported one by one; dropping the cached data when the
//! watch fails and again when it runs again makes the union read them from the branches.

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use parking_lot::{Mutex, RwLock};

use crate::fault::Faults;
use crate::union::Union;
use crate::win::{DirWatch, Event, W, WatchResult};
use crate::wstr;
use crate::{log, vlog};

pub struct Ev {
    pub filter: u32,
    pub action: u32,
    pub name: W,
}
pub type Queue = Arc<Mutex<Vec<Ev>>>;

/// One notification queue per mount; the watchers fill all of them.
/// @relation(REQ-LIVE-03)
#[derive(Default)]
pub struct NotifyHub {
    queues: RwLock<Vec<Queue>>,
}
impl NotifyHub {
    pub fn register(&self) -> Queue {
        let q: Queue = Arc::new(Mutex::new(Vec::new()));
        self.queues.write().push(q.clone());
        q
    }
    /// Queues the events for every mount. A queue that grows past 65536 events is emptied.
    /// @relation(REQ-MEM-01)
    fn push_all(&self, evs: &[(u32, u32, W)]) {
        for q in self.queues.read().iter() {
            let mut q = q.lock();
            if q.len() > 65536 {
                q.clear(); // nobody drains it (e.g. notifications keep failing): keep memory bounded
            }
            q.extend(evs.iter().map(|(f, a, n)| Ev { filter: *f, action: *a, name: n.clone() }));
        }
    }
}

const FILE_ACTION_ADDED: u32 = 1;
const FILE_ACTION_REMOVED: u32 = 2;
const FILE_ACTION_MODIFIED: u32 = 3;
const FILE_ACTION_RENAMED_OLD_NAME: u32 = 4;
const FILE_ACTION_RENAMED_NEW_NAME: u32 = 5;
const FILE_NOTIFY_CHANGE_FILE_NAME: u32 = 0x1;
const FILE_NOTIFY_CHANGE_DIR_NAME: u32 = 0x2;
const FILE_NOTIFY_CHANGE_ATTRIBUTES: u32 = 0x4;
const FILE_NOTIFY_CHANGE_SIZE: u32 = 0x8;
const FILE_NOTIFY_CHANGE_LAST_WRITE: u32 = 0x10;
const ERROR_NOTIFY_ENUM_DIR: u32 = 1022;
/// The error that the fault point `watch.read` reports (ERROR_NETNAME_DELETED, a real error of
/// a watch on a network share that went away).
const FAULT_READ_ERROR: u32 = 64;

/// The wait before the first new try, in ms.
pub const RETRY_FIRST_MS: u32 = 100;
/// The longest wait between two tries, in ms.
pub const RETRY_MAX_MS: u32 = 5000;
/// A watch that ran at least this long before it failed counts as healthy: the wait after its
/// failure starts again at [`RETRY_FIRST_MS`].
pub const HEALTHY_RUN: Duration = Duration::from_secs(10);

/// The wait before the next try after `tries` failures in a row (`tries` >= 1): 100 ms, then
/// twice as long each time, at most 5 s. A watch that fails at once again and again therefore
/// cannot make the thread spin, and a branch that comes back is watched again within 5 s.
/// @relation(ISSUE-05)
pub fn retry_delay_ms(tries: u32) -> u32 {
    let shift = tries.saturating_sub(1).min(16);
    RETRY_FIRST_MS.saturating_mul(1 << shift).min(RETRY_MAX_MS)
}

/// The count of failures in a row after one more failure. `started` says whether the watch was
/// running before it failed, `ran_for` how long. A healthy run (at least [`HEALTHY_RUN`]) starts
/// the count again at 1.
/// @relation(ISSUE-05)
pub fn next_tries(tries: u32, started: bool, ran_for: Duration) -> u32 {
    if started && ran_for >= HEALTHY_RUN { 1 } else { tries.saturating_add(1) }
}

/// What a watcher has done so far, per branch. The tests read it; the program only logs.
#[derive(Default)]
pub struct BranchStatus {
    /// Failures: the watch could not start, a request failed, or the thread panicked.
    pub failures: AtomicU32,
    /// Starts of the watch after a failure.
    pub restarts: AtomicU32,
    /// The watch is running now.
    pub running: AtomicBool,
}

/// The watcher threads of all branches.
pub struct Watchers {
    threads: Vec<JoinHandle<()>>,
    pub status: Arc<Vec<BranchStatus>>,
}
impl Watchers {
    /// No watcher (`--no-watch`, or the mount failed).
    pub fn none() -> Watchers {
        Watchers { threads: Vec::new(), status: Arc::new(Vec::new()) }
    }
    /// Waits for the threads; call it after the stop event was set.
    pub fn join(self) {
        for t in self.threads {
            let _ = t.join();
        }
    }
}

/// Starts one watcher thread per branch (the upper branch included). Each thread runs
/// [`supervise`] until `stop` is set.
/// @relation(REQ-LIVE-01, REQ-LIVE-02, ISSUE-05, ISSUE-10)
pub fn spawn(u: Arc<Union>, stop: Arc<Event>, faults: Arc<Faults>) -> Watchers {
    let status: Arc<Vec<BranchStatus>> = Arc::new((0..u.br.len()).map(|_| BranchStatus::default()).collect());
    let mut threads = Vec::new();
    for b in 0..u.br.len() {
        let root = wstr::s(&u.br[b].root);
        let (u, stop, faults, status) = (u.clone(), stop.clone(), faults.clone(), status.clone());
        // the watch (with its OVERLAPPED) is created and used on its own thread only
        let r = std::thread::Builder::new().name(format!("watch-{b}")).spawn(move || supervise(&u, b, &stop, &faults, &status[b]));
        match r {
            Ok(t) => threads.push(t),
            Err(e) => log!("watch: branch {} ({}): cannot start the watcher thread: {}", b, root, e),
        }
    }
    Watchers { threads, status }
}

/// How one run of the watch ended.
enum End {
    Stop,
    CannotStart(String),
    Failed(u32),
    /// The branch path no longer names the watched folder (renamed or replaced, drive gone).
    Replaced,
}

/// The text of a panic payload.
fn panic_text(p: &(dyn std::any::Any + Send)) -> String {
    if let Some(s) = p.downcast_ref::<&str>() {
        (*s).to_string()
    } else if let Some(s) = p.downcast_ref::<String>() {
        s.clone()
    } else {
        "(no message)".to_string()
    }
}

/// The supervisor loop of one branch: runs the watch, and after each failure or panic writes a
/// log line, drops the cached data, waits ([`retry_delay_ms`]) and starts the watch again. It
/// returns only when `stop` is set; the wait ends at once then, so the stop stays quick.
///
/// The caches are shared by all branches (one generation counter), so "drop the cached data of
/// the branch" drops all cached lookups, listings and security descriptors.
/// @relation(ISSUE-05, ISSUE-10, REQ-LIVE-01, REQ-LIVE-02)
fn supervise(u: &Union, b: usize, stop: &Event, faults: &Faults, st: &BranchStatus) {
    let root = wstr::s(&u.br[b].root);
    let mut tries = 0u32; // failures in a row
    loop {
        let t0 = Instant::now();
        let started = AtomicBool::new(false);
        let r = catch_unwind(AssertUnwindSafe(|| run(u, b, stop, faults, st, tries, &started)));
        let why = match r {
            Ok(End::Stop) => return,
            Ok(End::CannotStart(e)) => format!("cannot start the watch: {e}"),
            Ok(End::Failed(e)) => format!("ReadDirectoryChangesW failed with error {e}"),
            Ok(End::Replaced) => "the branch folder was renamed or replaced, or its drive went away".to_string(),
            Err(p) => format!("the watcher thread panicked: {}", panic_text(&*p)),
        };
        st.running.store(false, Ordering::Release);
        u.invalidate_cache();
        st.failures.fetch_add(1, Ordering::AcqRel);
        tries = next_tries(tries, started.load(Ordering::Acquire), t0.elapsed());
        let ms = retry_delay_ms(tries);
        log!("watch: branch {} ({}): {}; cached data dropped; next try in {} ms", b, root, why, ms);
        if stop.wait(ms) {
            return;
        }
    }
}

/// One run of the watch of branch `b`: open the folder, then handle the changes until the stop
/// or an error. `tries` > 0 means this is a new start after a failure.
fn run(u: &Union, b: usize, stop: &Event, faults: &Faults, st: &BranchStatus, tries: u32, started: &AtomicBool) -> End {
    let dw = if faults.hit("watch.start", b) {
        Err(std::io::Error::from_raw_os_error(21)) // ERROR_NOT_READY, as for a drive that went away
    } else {
        DirWatch::new(&u.br[b].root, 256 * 1024)
    };
    let mut dw = match dw {
        Ok(d) => d,
        Err(e) => return End::CannotStart(e.to_string()),
    };
    started.store(true, Ordering::Release);
    st.running.store(true, Ordering::Release);
    if tries > 0 {
        // changes made while no watch ran were not reported: read everything again
        u.invalidate_cache();
        st.restarts.fetch_add(1, Ordering::AcqRel);
        log!("watch: branch {} ({}): the watch runs again after {} failure(s) in a row", b, wstr::s(&u.br[b].root), tries);
    }
    watch_loop(u, b, &mut dw, stop, faults)
}

/// Each change in a branch makes the caches stale and queues a notification with the union path.
/// The watch ends with `Replaced` when the branch path no longer names the watched folder: the
/// handle follows a renamed folder, so without this check the watcher would report the changes of
/// the old folder and none of the new one. A waiting watch checks every
/// [`win::WATCH_CHECK_MS`](crate::win::WATCH_CHECK_MS); a busy one after a batch, at the same
/// rate.
/// @relation(REQ-LIVE-01, REQ-LIVE-02, REQ-LIVE-03, ISSUE-05)
fn watch_loop(u: &Union, b: usize, dw: &mut DirWatch, stop: &Event, faults: &Faults) -> End {
    let mut evs: Vec<(u32, u32, W)> = Vec::new();
    let mut checked = Instant::now();
    loop {
        if checked.elapsed() >= Duration::from_millis(crate::win::WATCH_CHECK_MS as u64) {
            if !dw.path_is_watched_folder() {
                return End::Replaced;
            }
            checked = Instant::now();
        }
        let mut r = dw.next(stop);
        if !matches!(r, WatchResult::Stop | WatchResult::Replaced) {
            if faults.hit("watch.panic", b) {
                panic!("test fault watch.panic on branch {b}");
            }
            if faults.hit("watch.read", b) {
                r = WatchResult::Error(FAULT_READ_ERROR);
            }
        }
        match r {
            WatchResult::Stop => return End::Stop,
            WatchResult::Replaced => return End::Replaced,
            WatchResult::Overflow | WatchResult::Error(ERROR_NOTIFY_ENUM_DIR) => {
                u.invalidate_cache();
                vlog!("watch overflow on branch {}", b);
            }
            WatchResult::Error(e) => return End::Failed(e),
            WatchResult::Data(n) => {
                u.invalidate_cache();
                evs.clear();
                dw.records(n, |action, rel| {
                    let Some(up) = u.union_path_from_branch(b, rel) else { return };
                    if wstr::is_root(&up) || up.len() > 1024 {
                        return;
                    }
                    // WinFsp wants normalized (here: upper-case) names
                    let uup = wstr::upper(&up);
                    let (filter, act) = match action {
                        FILE_ACTION_ADDED | FILE_ACTION_REMOVED | FILE_ACTION_RENAMED_OLD_NAME | FILE_ACTION_RENAMED_NEW_NAME => (
                            FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME,
                            match action {
                                FILE_ACTION_RENAMED_OLD_NAME => FILE_ACTION_REMOVED,
                                FILE_ACTION_RENAMED_NEW_NAME => FILE_ACTION_ADDED,
                                a => a,
                            },
                        ),
                        _ => {
                            (FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_SIZE | FILE_NOTIFY_CHANGE_ATTRIBUTES, FILE_ACTION_MODIFIED)
                        }
                    };
                    evs.push((filter, act, uup));
                });
                if !evs.is_empty() {
                    u.hub.push_all(&evs);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests;

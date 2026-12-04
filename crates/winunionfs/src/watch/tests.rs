//! Unit tests of the branch watchers (ISSUE-05, ISSUE-10). They run real watcher threads on
//! temporary branch folders, without WinFsp: a change in a branch must reach the notification
//! queue of a mount (`NotifyHub`) again after each kind of failure.

use super::*;
use crate::fault::{self, Faults};
use crate::union::Branch;
use std::path::PathBuf;
use std::sync::atomic::AtomicU32;

static LAB_NO: AtomicU32 = AtomicU32::new(0);

/// Temporary branches up\ and lo\ with a union and its watchers.
struct Lab {
    root: PathBuf,
    u: Arc<Union>,
    q: Queue,
    stop: Arc<Event>,
    w: Option<Watchers>,
    probes: u32,
}
impl Lab {
    fn new(faults: &[&str]) -> Lab {
        let n = LAB_NO.fetch_add(1, Ordering::Relaxed);
        let root = std::env::temp_dir().join(format!("winunionfs-watch-{}-{}", std::process::id(), n));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("up")).unwrap();
        std::fs::create_dir_all(root.join("lo")).unwrap();
        let b = |d: &str, rw: bool| Branch { root: crate::cli::full_branch_path(root.join(d).to_str().unwrap()).unwrap(), rw };
        let u = Arc::new(Union::new(vec![b("up", true), b("lo", false)], 1000, true));
        let q = u.hub.register();
        let stop = Arc::new(Event::new(true, None).unwrap());
        let specs = faults.iter().map(|f| fault::parse(f).unwrap()).collect();
        let w = spawn(u.clone(), stop.clone(), Arc::new(Faults::new(specs)));
        Lab { root, u, q, stop, w: Some(w), probes: 0 }
    }
    fn st(&self, b: usize) -> &BranchStatus {
        &self.w.as_ref().unwrap().status[b]
    }
    fn failures(&self, b: usize) -> u32 {
        self.st(b).failures.load(Ordering::Acquire)
    }
    fn restarts(&self, b: usize) -> u32 {
        self.st(b).restarts.load(Ordering::Acquire)
    }
    /// Writes new files into branch folder `dir` until the watcher reports one of them (the
    /// first write can come before the watch request is in place). Panics after 10 s.
    fn change_is_reported(&mut self, dir: &str) {
        let end = Instant::now() + Duration::from_secs(10);
        while Instant::now() < end {
            self.probes += 1;
            let name = format!("probe{}.txt", self.probes);
            std::fs::write(self.root.join(dir).join(&name), b"x").unwrap();
            let want = wstr::upper(&wstr::w(&format!("\\{name}")));
            let t = Instant::now();
            while t.elapsed() < Duration::from_millis(300) {
                if self.q.lock().iter().any(|e| e.name == want) {
                    return;
                }
                std::thread::sleep(Duration::from_millis(5));
            }
        }
        panic!("no change in {dir} was reported within 10 s");
    }
    fn stop(&mut self) -> Duration {
        let t = Instant::now();
        self.stop.set();
        if let Some(w) = self.w.take() {
            w.join();
        }
        t.elapsed()
    }
}
impl Drop for Lab {
    fn drop(&mut self) {
        self.stop();
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn wait_until(what: &str, f: impl Fn() -> bool) {
    let end = Instant::now() + Duration::from_secs(10);
    while !f() {
        assert!(Instant::now() < end, "timeout: {what}");
        std::thread::sleep(Duration::from_millis(5));
    }
}

/// The wait between tries grows from 100 ms and stops at 5 s, so a watch that fails at once
/// again and again cannot make its thread spin.
/// @relation(ISSUE-05)
#[test]
fn retry_wait_grows_and_has_a_limit() {
    let waits: Vec<u32> = (1..=9).map(retry_delay_ms).collect();
    assert_eq!(waits, [100, 200, 400, 800, 1600, 3200, 5000, 5000, 5000]);
    assert_eq!(retry_delay_ms(0), 100);
    assert_eq!(retry_delay_ms(u32::MAX), 5000);
}

/// A failure after a long healthy run starts the count again; a watch that never started or
/// failed soon counts on.
/// @relation(ISSUE-05)
#[test]
fn a_healthy_run_resets_the_wait() {
    assert_eq!(next_tries(0, false, Duration::ZERO), 1);
    assert_eq!(next_tries(4, true, Duration::from_secs(1)), 5);
    assert_eq!(next_tries(4, false, Duration::from_secs(60)), 5);
    assert_eq!(next_tries(6, true, HEALTHY_RUN), 1);
    assert_eq!(next_tries(u32::MAX, false, Duration::ZERO), u32::MAX);
}

/// A failed ReadDirectoryChangesW request (fault `watch.read`) ends the watch of that branch;
/// the cached data is dropped, the watch starts again, and later changes are reported again.
/// The changes of the failed request were lost, so only the dropped cache makes them visible.
/// @relation(ISSUE-05)
#[test]
fn watch_restarts_after_a_read_error() {
    let mut lab = Lab::new(&["watch.read#1"]);
    wait_until("watch of lo running", || lab.st(1).running.load(Ordering::Acquire));
    let gen0 = lab.u.cache_gen();
    // the first batch of lo is the faulted one: it fails, the cache is dropped, the watch restarts
    std::fs::write(lab.root.join("lo").join("lost.txt"), b"x").unwrap();
    wait_until("lo restarted", || lab.restarts(1) == 1);
    assert_eq!(lab.failures(1), 1);
    // dropped on the failure and again on the new start (no change was handled in between)
    assert!(lab.u.cache_gen() >= gen0 + 2, "the cached data was not dropped");
    assert!(!lab.q.lock().iter().any(|e| e.name == wstr::w("\\LOST.TXT")), "the faulted batch was reported");
    lab.change_is_reported("lo");
    lab.change_is_reported("up");
    assert_eq!((lab.failures(1), lab.restarts(1)), (1, 1));
}

/// A panic in a watcher thread (fault `watch.panic`) is caught; the watch starts again and
/// later changes are reported again. The thread is the same: no new thread is needed.
/// @relation(ISSUE-10)
#[test]
fn watch_restarts_after_a_panic() {
    let mut lab = Lab::new(&["watch.panic#1"]);
    wait_until("watch of lo running", || lab.st(1).running.load(Ordering::Acquire));
    let gen0 = lab.u.cache_gen();
    std::fs::write(lab.root.join("lo").join("lost.txt"), b"x").unwrap();
    wait_until("lo restarted", || lab.restarts(1) == 1);
    assert_eq!(lab.failures(1), 1);
    assert!(lab.u.cache_gen() >= gen0 + 2, "the cached data was not dropped");
    lab.change_is_reported("lo");
    assert!(lab.stop() < Duration::from_secs(2));
}

/// The watch of a branch that cannot be opened (fault `watch.start`) is tried again; once it
/// runs, changes are reported.
/// @relation(ISSUE-05)
#[test]
fn watch_retries_when_it_cannot_start() {
    let mut lab = Lab::new(&["watch.start#1"]);
    wait_until("both restarted", || lab.restarts(0) == 1 && lab.restarts(1) == 1);
    assert_eq!((lab.failures(0), lab.failures(1)), (1, 1));
    lab.change_is_reported("lo");
    lab.change_is_reported("up");
}

/// The stop ends a watcher at once while it waits for the next try.
/// @relation(ISSUE-05)
#[test]
fn stop_is_quick_while_the_watch_waits_to_retry() {
    let mut lab = Lab::new(&["watch.start#1+"]);
    // after 5 failures the wait is 1.6 s, after 6 it is 3.2 s
    wait_until("5 failures", || lab.failures(1) >= 5);
    assert_eq!(lab.restarts(1), 0);
    let took = lab.stop();
    assert!(took < Duration::from_millis(500), "the stop took {took:?}");
}

/// The branch folder is deleted from outside and created again: the old watch fails, the
/// watcher tries again until the folder is back, and then reports its changes.
/// @relation(ISSUE-05)
#[test]
fn watch_follows_a_branch_folder_that_is_deleted_and_created_again() {
    let mut lab = Lab::new(&[]);
    lab.change_is_reported("lo");
    let lo = lab.root.join("lo");
    std::fs::remove_dir_all(&lo).unwrap();
    wait_until("lo failed", || lab.failures(1) >= 1);
    // the folder can be made again once the watcher has closed its handle of the old one
    let end = Instant::now() + Duration::from_secs(10);
    while std::fs::create_dir(&lo).is_err() {
        assert!(Instant::now() < end, "cannot create the branch folder again");
        std::thread::sleep(Duration::from_millis(20));
    }
    wait_until("lo restarted", || lab.restarts(1) >= 1);
    lab.change_is_reported("lo");
}

/// The branch folder is renamed away and a new folder is made at its path. The watch handle
/// follows the renamed folder and gets no error, so the watcher must notice by itself that the
/// path names another folder: it ends the watch (a failure and a log line), drops the cache,
/// starts again on the new folder and reports its changes, not those of the old folder.
/// @relation(ISSUE-05)
#[test]
fn watch_follows_a_branch_folder_that_is_renamed_and_replaced() {
    let mut lab = Lab::new(&[]);
    lab.change_is_reported("lo");
    let lo = lab.root.join("lo");
    let old = lab.root.join("lo.old");
    let end = Instant::now() + Duration::from_secs(10);
    while std::fs::rename(&lo, &old).is_err() {
        assert!(Instant::now() < end, "cannot rename the branch folder");
        std::thread::sleep(Duration::from_millis(20));
    }
    std::fs::create_dir(&lo).unwrap();
    // the check runs every WATCH_CHECK_MS (2 s), the first retry 100 ms later
    wait_until("lo restarted on the new folder", || lab.failures(1) >= 1 && lab.restarts(1) >= 1);
    lab.change_is_reported("lo");
    std::fs::write(old.join("in-old.txt"), b"x").unwrap();
    std::thread::sleep(Duration::from_millis(300));
    assert!(!lab.q.lock().iter().any(|e| e.name == wstr::w("\\IN-OLD.TXT")), "a change of the old folder was reported");
}

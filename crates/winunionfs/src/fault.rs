//! Named fault points for the tests of the branch watchers (ISSUE-05, ISSUE-10).
//!
//! A fault point is a place in a watcher thread where the test option `--test-fault SPEC` can
//! make something go wrong on purpose. SPEC is `NAME`, `NAME#N` or `NAME#N+`:
//!
//! - `NAME` or `NAME#1`: the fault happens the first time a watcher reaches the point.
//! - `NAME#N`: the fault happens the N-th time.
//! - `NAME#N+`: the fault happens the N-th time and every time after it.
//!
//! The hits are counted for each branch on its own, so with `watch.read` the watcher of every
//! branch fails once. The option can be given more than once.
//!
//! The points:
//!
//! - `watch.start`: opening the branch folder for the watch fails (as if the folder or its drive
//!   were gone). Counted at each start of the watch.
//! - `watch.read`: a ReadDirectoryChangesW request ends with an error. The changes that the
//!   request returned are dropped, as a real error would lose them. Counted at each completed
//!   request.
//! - `watch.panic`: the watcher thread panics where it would handle a completed request. The
//!   changes of that request are dropped too. Counted like `watch.read`.
//!
//! In normal use the list of faults is empty and each point costs one check of an empty `Vec`.
//! Unlike the crash points (`crash.rs`), the faults are not global: the program hands a `Faults`
//! value to the watchers, so unit tests can run watchers with their own faults side by side.

use std::collections::HashMap;

use parking_lot::Mutex;

/// Every fault point. The option parser accepts only these names.
/// @relation(ISSUE-05, ISSUE-10)
pub const POINTS: &[&str] = &["watch.start", "watch.read", "watch.panic"];

/// One `--test-fault` option.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Spec {
    pub name: &'static str,
    /// The hit on which the fault happens first (1 = the first hit).
    pub nth: u32,
    /// The fault happens again on every later hit.
    pub repeat: bool,
}

/// Splits `NAME`, `NAME#N` or `NAME#N+` and checks the name. Returns None for an unknown name or
/// a bad N.
/// @relation(ISSUE-05, ISSUE-10)
pub fn parse(spec: &str) -> Option<Spec> {
    let (name, nth, repeat) = match spec.split_once('#') {
        Some((a, b)) => {
            let (b, repeat) = match b.strip_suffix('+') {
                Some(b) => (b, true),
                None => (b, false),
            };
            (a, b.parse::<u32>().ok().filter(|&n| n > 0)?, repeat)
        }
        None => (spec, 1, false),
    };
    let name = *POINTS.iter().find(|p| **p == name)?;
    Some(Spec { name, nth, repeat })
}

/// The faults of one run and how often each branch reached each point.
#[derive(Default)]
pub struct Faults {
    specs: Vec<Spec>,
    hits: Mutex<HashMap<(&'static str, usize), u32>>,
}

impl Faults {
    pub fn new(specs: Vec<Spec>) -> Faults {
        Faults { specs, hits: Mutex::new(HashMap::new()) }
    }

    /// True when no fault is set (normal use).
    pub fn is_empty(&self) -> bool {
        self.specs.is_empty()
    }

    /// Counts a hit of point `name` in branch `branch` and says whether the fault happens now.
    #[inline]
    pub fn hit(&self, name: &'static str, branch: usize) -> bool {
        if self.specs.is_empty() {
            return false;
        }
        self.hit_slow(name, branch)
    }

    #[cold]
    fn hit_slow(&self, name: &'static str, branch: usize) -> bool {
        debug_assert!(POINTS.contains(&name), "fault point {name} is not in POINTS");
        let Some(spec) = self.specs.iter().find(|s| s.name == name) else { return false };
        let mut hits = self.hits.lock();
        let n = hits.entry((name, branch)).or_insert(0);
        *n += 1;
        let fire = *n == spec.nth || (spec.repeat && *n > spec.nth);
        if fire {
            crate::log!("TEST: fault point {} on branch {} (hit {})", name, branch, *n);
        }
        fire
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The option names a known fault point, optionally with the hit number and "+".
    /// @relation(ISSUE-05, ISSUE-10)
    #[test]
    fn fault_specs() {
        assert_eq!(parse("watch.read"), Some(Spec { name: "watch.read", nth: 1, repeat: false }));
        assert_eq!(parse("watch.start#3"), Some(Spec { name: "watch.start", nth: 3, repeat: false }));
        assert_eq!(parse("watch.panic#2+"), Some(Spec { name: "watch.panic", nth: 2, repeat: true }));
        assert_eq!(parse("watch.nothing"), None);
        assert_eq!(parse("watch.read#0"), None);
        assert_eq!(parse("watch.read#x"), None);
        assert_eq!(parse("watch.read#+"), None);
        assert_eq!(parse(""), None);
    }

    /// A fault happens on the N-th hit of each branch, once, or from then on with "+".
    /// @relation(ISSUE-05, ISSUE-10)
    #[test]
    fn faults_count_each_branch_on_its_own() {
        let f = Faults::new(vec![parse("watch.read#2").unwrap(), parse("watch.start#1+").unwrap()]);
        let reads: Vec<bool> = (0..4).map(|_| f.hit("watch.read", 0)).collect();
        assert_eq!(reads, [false, true, false, false]);
        assert_eq!((f.hit("watch.read", 1), f.hit("watch.read", 1)), (false, true));
        assert!((0..5).all(|_| f.hit("watch.start", 0)));
        assert!(!f.hit("watch.panic", 0));
        let none = Faults::default();
        assert!(none.is_empty() && !none.hit("watch.read", 0));
    }
}

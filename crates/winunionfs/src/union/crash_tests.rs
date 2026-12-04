//! Unit tests of the crash consistency (ISSUE-01 to ISSUE-04, ISSUE-17).
//!
//! Each test builds real branches in a temporary folder. A "kill" is simulated in two ways:
//!
//! - At a named crash point: the operation runs in this thread with `crash::stop_here_in_this_thread`;
//!   the point unwinds the thread, so the branches are left exactly as a kill at that point
//!   would leave them. Then a new `Union` loads the branches (the mount-time repair runs) and the
//!   merged view is compared with the view before and after the operation. It must equal one
//!   of them.
//! - Between callbacks: the `Union` is dropped without the later steps (for example a delete
//!   was requested, and the Cleanup never came). The journal on disk is what is left.
//!
//! The view is the set of visible names with their type and content, read through `list_dir`,
//! plus a lookup of extra "probe" paths (names that must stay hidden).

use super::*;
use std::collections::BTreeMap;
use std::os::windows::fs::FileExt;
use std::panic::{AssertUnwindSafe, catch_unwind, resume_unwind};
use std::path::PathBuf;

static LAB_NO: AtomicU32 = AtomicU32::new(0);

struct Lab {
    root: PathBuf,
}
impl Lab {
    fn new() -> Lab {
        let n = LAB_NO.fetch_add(1, Ordering::Relaxed);
        let root = std::env::temp_dir().join(format!("winunionfs-crash-{}-{}", std::process::id(), n));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("up")).unwrap();
        std::fs::create_dir_all(root.join("lo")).unwrap();
        Lab { root }
    }
    fn path(&self, branch: &str, rel: &str) -> PathBuf {
        let mut p = self.root.join(branch);
        for c in rel.split('\\').filter(|c| !c.is_empty()) {
            p.push(c);
        }
        p
    }
    fn put(&self, branch: &str, rel: &str, data: &str) {
        let p = self.path(branch, rel);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, data).unwrap();
    }
    fn mkdir(&self, branch: &str, rel: &str) {
        std::fs::create_dir_all(self.path(branch, rel)).unwrap();
    }
    fn exists(&self, branch: &str, rel: &str) -> bool {
        self.path(branch, rel).exists()
    }
    /// A new mount of the branches: a fresh `Union` that loads the markers and runs the repair.
    fn mount(&self) -> Union {
        let b = |d: &str, rw: bool| Branch { root: crate::cli::full_branch_path(self.root.join(d).to_str().unwrap()).unwrap(), rw };
        let u = Union::new(vec![b("up", true), b("lo", false)], 1000, false);
        u.load_whiteouts();
        u
    }
}
impl Drop for Lab {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

type View = BTreeMap<String, String>;

fn walk(u: &Union, dir: &[u16], out: &mut View) {
    let mut ents: Vec<(W, usize, bool)> = Vec::new();
    u.list_dir(dir, &w("*"), |e, b| {
        ents.push((e.name.to_vec(), b, e.data.is_dir()));
        true
    });
    for (name, b, is_dir) in ents {
        let child = wstr::child(dir, &name);
        if is_dir {
            out.insert(wstr::s(&child) + "\\", "<dir>".into());
            walk(u, &child, out);
        } else {
            let real = wstr::s(&u.real_of(b, &child));
            out.insert(wstr::s(&child), std::fs::read_to_string(real).unwrap_or_else(|e| format!("<unreadable: {e}>")));
        }
    }
}

/// The merged view, plus "probe" paths that a lookup finds although no listing shows them.
fn view(u: &Union, probes: &[&str]) -> View {
    let mut v = View::new();
    walk(u, &w("\\"), &mut v);
    for p in probes {
        if u.lookup(&w(p)).is_some() && !v.contains_key(*p) && !v.contains_key(&format!("{p}\\")) {
            v.insert(format!("{p} (lookup only)"), "<visible>".into());
        }
    }
    v
}

fn hit(u: &Union, p: &str) -> Hit {
    u.lookup(&w(p)).unwrap_or_else(|| panic!("{p} is not visible"))
}
fn node(u: &Union, p: &str, handle: bool) -> Arc<Node> {
    u.acquire_node(&w(p), &[], &hit(u, p), handle, false).unwrap()
}
fn del(u: &Union, p: &str) {
    let n = node(u, p, false);
    u.delete_node(&n).unwrap();
    u.release_node(&n);
}
fn mkdir(u: &Union, p: &str) {
    let g = u.lock_meta();
    u.create_entry(&g, &w(p), true, 0, None).unwrap();
}
fn create_empty(u: &Union, p: &str) {
    let g = u.lock_meta();
    u.create_entry(&g, &w(p), false, 0, None).unwrap();
}
fn ren(u: &Union, from: &str, to: &str, replace: bool) {
    u.rename(&w(from), &w(to), replace).unwrap();
}
fn append(u: &Union, p: &str, data: &str) {
    let n = node(u, p, true);
    u.ensure_upper(&n, true).unwrap();
    u.ensure_writable(&n).unwrap();
    {
        let s = n.st.read();
        let f = s.file.as_ref().unwrap();
        let len = win::file_size(f).unwrap();
        f.seek_write(data.as_bytes(), len).unwrap();
    }
    u.release_node(&n);
}

struct Scenario {
    name: &'static str,
    setup: fn(&Lab),
    pre: fn(&Union),
    op: fn(&Union),
    probes: &'static [&'static str],
}

fn no_pre(_: &Union) {}

/// Runs the scenario without a crash and returns (view before, view after).
fn before_after(sc: &Scenario) -> (View, View) {
    let lab = Lab::new();
    (sc.setup)(&lab);
    (sc.pre)(&lab.mount());
    let before = view(&lab.mount(), sc.probes);
    (sc.op)(&lab.mount());
    let after = view(&lab.mount(), sc.probes);
    (before, after)
}

/// Runs the scenario and simulates a kill at crash point `point` (its `nth` hit). Returns the
/// view after a new mount, or None when the operation did not reach the point.
fn crashed(sc: &Scenario, point: &'static str, nth: u32) -> Option<View> {
    let lab = Lab::new();
    (sc.setup)(&lab);
    (sc.pre)(&lab.mount());
    let u = lab.mount();
    crash::stop_here_in_this_thread(point, nth);
    let r = catch_unwind(AssertUnwindSafe(|| (sc.op)(&u)));
    crash::clear_stop_in_this_thread();
    drop(u);
    match r {
        Ok(()) => None,
        Err(p) if p.is::<crash::Stopped>() => {
            let v = view(&lab.mount(), sc.probes);
            // the repair is stable: one more mount shows the same
            assert_eq!(view(&lab.mount(), sc.probes), v, "{}: a second mount after {point} changed the view", sc.name);
            Some(v)
        }
        Err(p) => resume_unwind(p),
    }
}

/// Every given crash point must be reached, and the view after the kill must equal the view
/// before or after the operation.
fn check(sc: &Scenario, points: &[(&'static str, u32)]) {
    let (before, after) = before_after(sc);
    assert_ne!(before, after, "{}: the operation changed nothing", sc.name);
    for &(p, nth) in points {
        let v = crashed(sc, p, nth).unwrap_or_else(|| panic!("{}: crash point {p}#{nth} was not reached", sc.name));
        assert!(
            v == before || v == after,
            "{}: after a kill at {p}#{nth} the view is neither the old nor the new one\n  before: {before:?}\n  after:  {after:?}\n  crash:  {v:?}",
            sc.name
        );
    }
}

const NEWENTRY_POINTS: &[(&str, u32)] = &[("create.after-entry", 1), ("newentry.after-opaque", 1), ("newentry.after-unhide", 1)];

fn lower_dir_with_old_file(l: &Lab) {
    l.put("lo", "d\\old.txt", "OLD");
}
fn delete_old_dir(u: &Union) {
    del(u, "\\d\\old.txt");
    del(u, "\\d");
}

/// ISSUE-01: a deleted folder created again never shows its old lower content, at any kill.
/// @relation(ISSUE-01, REQ-CRASH-02)
#[test]
fn kill_while_a_deleted_folder_is_created_again() {
    let sc = Scenario {
        name: "mkdir over a deleted lower folder",
        setup: lower_dir_with_old_file,
        pre: delete_old_dir,
        op: |u| mkdir(u, "\\d"),
        probes: &["\\d\\old.txt"],
    };
    check(&sc, NEWENTRY_POINTS);
}

/// A file created on the name of a deleted lower folder: the old children never become
/// reachable through the new name.
/// @relation(ISSUE-01, REQ-CRASH-02)
#[test]
fn kill_while_a_file_takes_the_name_of_a_deleted_folder() {
    let sc = Scenario {
        name: "file over a deleted lower folder",
        setup: lower_dir_with_old_file,
        pre: delete_old_dir,
        op: |u| create_empty(u, "\\d"),
        probes: &["\\d\\old.txt"],
    };
    check(&sc, NEWENTRY_POINTS);
}

/// ISSUE-01, rename part: a folder renamed onto a deleted name.
/// @relation(ISSUE-01, REQ-CRASH-01, REQ-CRASH-02)
#[test]
fn kill_while_a_folder_is_renamed_onto_a_deleted_name() {
    let sc = Scenario {
        name: "rename upper folder onto a deleted lower folder",
        setup: |l| {
            lower_dir_with_old_file(l);
            l.put("up", "s\\new.txt", "NEW");
        },
        pre: delete_old_dir,
        op: |u| ren(u, "\\s", "\\d", false),
        probes: &["\\d\\old.txt", "\\s\\new.txt"],
    };
    check(&sc, &[("rename.after-move", 1), ("rename.after-old-markers", 1), ("newentry.after-opaque", 1), ("newentry.after-unhide", 1)]);
}

const FILE_RENAME_POINTS: &[(&str, u32)] = &[
    ("copyup.after-temp", 1),
    ("rename.after-copyup", 1),
    ("rename.after-whiteout", 1),
    ("rename.after-move", 1),
    ("rename.after-old-markers", 1),
];

/// ISSUE-02: a lower-only file renamed onto a free name is never visible under both names.
/// @relation(ISSUE-02, REQ-CRASH-01, REQ-CRASH-03)
#[test]
fn kill_while_a_lower_file_is_renamed() {
    let sc = Scenario {
        name: "rename lower-only file",
        setup: |l| l.put("lo", "a.txt", "A"),
        pre: no_pre,
        op: |u| ren(u, "\\a.txt", "\\b.txt", false),
        probes: &[],
    };
    check(&sc, FILE_RENAME_POINTS);
}

/// ISSUE-02: a lower-only file renamed onto an existing lower file (replace).
/// @relation(ISSUE-02, REQ-CRASH-01, REQ-CRASH-03)
#[test]
fn kill_while_a_lower_file_replaces_another() {
    let sc = Scenario {
        name: "rename lower-only file onto an existing lower file",
        setup: |l| {
            l.put("lo", "a.txt", "A");
            l.put("lo", "c.txt", "C");
        },
        pre: no_pre,
        op: |u| ren(u, "\\a.txt", "\\c.txt", true),
        probes: &[],
    };
    check(&sc, FILE_RENAME_POINTS);
}

/// ISSUE-02: a lower-only file renamed onto a deleted name.
/// @relation(ISSUE-02, REQ-CRASH-01, REQ-CRASH-02, REQ-CRASH-03)
#[test]
fn kill_while_a_lower_file_is_renamed_onto_a_deleted_name() {
    let sc = Scenario {
        name: "rename lower-only file onto a deleted name",
        setup: |l| {
            l.put("lo", "a.txt", "A");
            l.put("lo", "x.txt", "OLD X");
        },
        pre: |u| del(u, "\\x.txt"),
        op: |u| ren(u, "\\a.txt", "\\x.txt", false),
        probes: &[],
    };
    let mut points = FILE_RENAME_POINTS.to_vec();
    points.push(("newentry.after-unhide", 1));
    check(&sc, &points);
}

/// A file that is in upper and in a lower branch: a rename never shows the old lower text
/// under the old name (a window that the issues did not list).
/// @relation(ISSUE-02, REQ-CRASH-01)
#[test]
fn kill_while_a_file_in_both_branches_is_renamed() {
    let sc = Scenario {
        name: "rename file that is in upper and lower",
        setup: |l| {
            l.put("lo", "a.txt", "LOWER");
            l.put("up", "a.txt", "UPPER");
        },
        pre: no_pre,
        op: |u| ren(u, "\\a.txt", "\\b.txt", false),
        probes: &[],
    };
    check(&sc, &[("rename.after-whiteout", 1), ("rename.after-move", 1), ("rename.after-old-markers", 1)]);
}

fn merged_dir(l: &Lab) {
    l.put("lo", "m\\x.txt", "X");
    l.put("lo", "m\\gone.txt", "G");
    l.put("lo", "m\\sub\\y.txt", "Y");
    l.put("up", "m\\u.txt", "U");
}

/// ISSUE-03: a merged folder is renamed; deleted children never come back and the folder is
/// never visible under both names.
/// @relation(ISSUE-03, REQ-CRASH-01)
#[test]
fn kill_while_a_merged_folder_is_renamed() {
    let sc = Scenario {
        name: "rename merged folder",
        setup: merged_dir,
        pre: |u| del(u, "\\m\\gone.txt"),
        op: |u| ren(u, "\\m", "\\n", false),
        probes: &["\\m\\gone.txt", "\\n\\gone.txt", "\\m\\x.txt"],
    };
    check(
        &sc,
        &[
            ("copyup.after-temp", 1),
            ("copyup.after-temp", 2),
            ("rename.after-whiteout", 1),
            ("rename.after-move", 1),
            ("rename.after-old-markers", 1),
        ],
    );
}

/// ISSUE-03, case-only rename of a merged folder: the markers below are dropped only after the
/// opaque marker is written (a window that the issues did not list).
/// @relation(ISSUE-03, REQ-CRASH-02)
#[test]
fn kill_while_a_merged_folder_changes_case() {
    let sc = Scenario {
        name: "case-only rename of a merged folder",
        setup: merged_dir,
        pre: |u| del(u, "\\m\\gone.txt"),
        op: |u| ren(u, "\\m", "\\M", false),
        probes: &["\\m\\gone.txt"],
    };
    check(&sc, &[("copyup.after-temp", 1), ("rename.case.after-opaque", 1), ("rename.after-move", 1)]);
}

/// ISSUE-03: an upper-only folder rename is one step.
/// @relation(ISSUE-03)
#[test]
fn kill_while_an_upper_folder_is_renamed() {
    let sc = Scenario {
        name: "rename upper-only folder",
        setup: |l| l.put("up", "s\\f.txt", "F"),
        pre: no_pre,
        op: |u| ren(u, "\\s", "\\t", false),
        probes: &[],
    };
    check(&sc, &[("rename.after-move", 1), ("rename.after-old-markers", 1)]);
}

/// The whiteout-first delete (CD1 in a unit test) and the copy-up by a write.
/// @relation(REQ-DEL-05, REQ-CRASH-01, REQ-COW-01)
#[test]
fn kill_in_a_delete_and_in_a_copy_up() {
    check(
        &Scenario {
            name: "delete a file in upper and lower",
            setup: |l| {
                l.put("lo", "a.txt", "LOWER");
                l.put("up", "a.txt", "UPPER");
            },
            pre: no_pre,
            op: |u| del(u, "\\a.txt"),
            probes: &[],
        },
        &[("delete.after-whiteout", 1)],
    );
    check(
        &Scenario {
            name: "delete a merged folder",
            setup: |l| {
                l.mkdir("lo", "m");
                l.mkdir("up", "m");
            },
            pre: no_pre,
            op: |u| del(u, "\\m"),
            probes: &[],
        },
        &[("delete.after-whiteout", 1)],
    );
    check(
        &Scenario {
            name: "append to a lower file",
            setup: |l| l.put("lo", "a.txt", "A"),
            pre: no_pre,
            op: |u| append(u, "\\a.txt", "+Z"),
            probes: &[],
        },
        &[("copyup.after-temp", 1)],
    );
}

// ------------------------------------------------------------------------------ delete intents

/// A delete was requested (SetDelete), then the process died before the Cleanup: the next mount
/// finishes the delete. For an upper-only, a lower-only and a both-sides file and for folders.
/// @relation(ISSUE-04, REQ-CRASH-04, REQ-CRASH-06)
#[test]
fn requested_delete_is_finished_at_the_next_mount() {
    let lab = Lab::new();
    lab.put("up", "u.txt", "U");
    lab.put("lo", "l.txt", "L");
    lab.put("lo", "b.txt", "LOWER");
    lab.put("up", "b.txt", "UPPER");
    lab.mkdir("up", "du");
    lab.mkdir("lo", "dl");
    lab.mkdir("lo", "dm");
    lab.mkdir("up", "dm");
    lab.put("lo", "keep.txt", "K");
    {
        let u = lab.mount();
        for p in ["\\u.txt", "\\l.txt", "\\b.txt", "\\du", "\\dl", "\\dm"] {
            let n = node(&u, p, false);
            u.request_delete(&n, true);
        }
        assert_eq!(u.open_intents(), 6);
        // the process dies here: no Cleanup, no Close
    }
    let u = lab.mount();
    let v = view(&u, &[]);
    assert_eq!(v.keys().collect::<Vec<_>>(), ["\\keep.txt"], "{v:?}");
    assert!(lab.exists("up", ".unionfs\\l.txt_HIDDEN~") && lab.exists("up", ".unionfs\\b.txt_HIDDEN~"));
    assert!(!lab.exists("up", "u.txt") && !lab.exists("up", "b.txt") && !lab.exists("up", "du"));
    assert!(lab.exists("lo", "l.txt") && lab.exists("lo", "dl"), "a lower branch changed");
    assert_eq!(u.open_intents(), 0);
}

/// A request that was taken back (SetDelete false) and a last Close without a delete close the
/// intent: the entry stays after a kill.
/// @relation(ISSUE-04, REQ-CRASH-04)
#[test]
fn withdrawn_delete_requests_are_not_finished() {
    let lab = Lab::new();
    for f in ["undo.txt", "closed.txt"] {
        lab.put("up", f, "STAY");
    }
    {
        let u = lab.mount();
        let n = node(&u, "\\undo.txt", false);
        u.request_delete(&n, true);
        u.request_delete(&n, false);
        let n = node(&u, "\\closed.txt", false);
        u.request_delete(&n, true);
        u.release_node(&n); // the last Close came, but no Cleanup with the delete flag
        assert_eq!(u.open_intents(), 0);
    }
    let v = view(&lab.mount(), &[]);
    assert_eq!(v.len(), 2, "{v:?}");
}

/// A SetDelete(true) through one handle stays recorded when that handle closes while another
/// handle of the file stays open (WinFsp deletes only at the last Cleanup): a kill then finishes
/// the delete at the next mount. (A FILE_DELETE_ON_CLOSE handle records nothing at all; the
/// system checks CW8, CW12, CW13 and CW14 cover that side.)
/// @relation(ISSUE-04, REQ-CRASH-04, REQ-CRASH-06)
#[test]
fn set_delete_pending_behind_a_second_handle_is_finished() {
    let lab = Lab::new();
    lab.put("lo", "tmp.txt", "T");
    {
        let u = lab.mount();
        let n = node(&u, "\\tmp.txt", false);
        let second = node(&u, "\\tmp.txt", false); // another handle of the same file
        u.request_delete(&n, true); // SetDelete(true) through the first handle
        u.release_node(&n); // its Close: the other handle stays open
        assert_eq!(u.open_intents(), 1);
        drop(second); // the process dies here
    }
    assert!(view(&lab.mount(), &[]).is_empty());
}

/// A node that Create replaces (the entry was removed from the upper branch directly and made
/// again through the union) gives up its delete intent: no intent stays open for the rest of the
/// mount, so the journal can be cut back.
/// @relation(REQ-CRASH-04)
#[test]
fn a_replaced_node_closes_its_intent() {
    let lab = Lab::new();
    lab.put("up", "f.txt", "OLD");
    let u = lab.mount();
    let n = node(&u, "\\f.txt", false);
    u.request_delete(&n, true);
    assert_eq!(u.open_intents(), 1);
    std::fs::remove_file(lab.path("up", "f.txt")).unwrap();
    lab.put("up", "f.txt", "NEW");
    let key = crate::wstr::w("\\f.txt");
    let real = u.real_of(0, &key);
    let fresh = std::sync::Arc::new(Node {
        is_dir: false,
        stream: Vec::new(),
        index: crate::wstr::fnv(&key),
        st: parking_lot::RwLock::new(NodeState::new(key, 0, real, None, false)),
    });
    u.insert_new_node(&fresh);
    assert_eq!(u.open_intents(), 0, "the replaced node kept its intent");
    u.release_node(&n);
    u.release_node(&fresh);
}

/// The intent follows the entry: after a copy-up (a write to the lower file) and after a rename
/// it names the new upper entry.
/// @relation(ISSUE-04, REQ-CRASH-04)
#[test]
fn intent_follows_copy_up_and_rename() {
    let lab = Lab::new();
    lab.put("lo", "a.txt", "A");
    lab.put("up", "r.txt", "R");
    {
        let u = lab.mount();
        let n = node(&u, "\\a.txt", true);
        u.request_delete(&n, true);
        u.ensure_upper(&n, true).unwrap(); // copy-up while the delete is pending
        let r = node(&u, "\\r.txt", false);
        u.request_delete(&r, true);
        ren(&u, "\\r.txt", "\\s.txt", false);
    }
    let v = view(&lab.mount(), &[]);
    assert!(v.is_empty(), "{v:?}");
    assert!(lab.exists("lo", "a.txt"));
}

// ------------------------------------------------------------- ISSUE-23: a pending delete moves

/// What happens before the kill to the delete that was asked for.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Then {
    /// The delete stays pending; nobody touches the branches after the kill.
    Pending,
    /// SetDelete(false) takes the delete back before the copy-up or rename starts.
    TakenBack,
    /// The delete stays pending, but after the kill the upper entry is replaced by hand by another
    /// file (or folder) with the same name (a new file ID; for a lower-only entry a new upper one).
    Replaced,
}

/// One ISSUE-23 case: an entry with a pending delete is copied up or renamed.
struct Moved {
    name: &'static str,
    setup: fn(&Lab),
    /// The entry that the delete was asked for.
    target: &'static str,
    /// The names that can hold the entry after a kill (old name, new name).
    names: &'static [&'static str],
    is_dir: bool,
    /// What the merged view shows for the entry while it is not deleted.
    content: &'static str,
    /// The copy-up or the rename; it gets the node of `target`.
    op: fn(&Union, &Arc<Node>),
    /// The crash points to kill at; a kill after `op` returned is always tested too.
    points: &'static [(&'static str, u32)],
}

const KEEP: &str = "\\keep.txt";

/// Runs `op` with a delete pending on `mv.target` and simulates a kill at `point` (None: after
/// `op` returned; the Cleanup and the Close never come). Returns the view after the next mount.
fn kill_with_pending_delete(mv: &Moved, then: Then, point: Option<(&'static str, u32)>) -> View {
    let lab = Lab::new();
    (mv.setup)(&lab);
    lab.put("lo", "keep.txt", "K");
    {
        let u = lab.mount();
        let n = node(&u, mv.target, !mv.is_dir);
        u.request_delete(&n, true);
        if then == Then::TakenBack {
            u.request_delete(&n, false);
        }
        if let Some((p, nth)) = point {
            crash::stop_here_in_this_thread(p, nth);
        }
        let r = catch_unwind(AssertUnwindSafe(|| (mv.op)(&u, &n)));
        crash::clear_stop_in_this_thread();
        match (r, point) {
            (Ok(()), None) => {}
            // a lower folder goes through the temp folder only for a pending delete; with the
            // delete taken back it is made in place, so these two points are not reached
            (Ok(()), Some((p, _))) if then == Then::TakenBack && mv.is_dir && (p == "copyup.after-temp" || p == "copyup.after-place") => {}
            (Ok(()), Some((p, nth))) => panic!("{}: crash point {p}#{nth} was not reached", mv.name),
            (Err(e), Some(_)) if e.is::<crash::Stopped>() => {}
            (Err(e), _) => resume_unwind(e),
        }
        drop(n);
        drop(u); // the process dies here
    }
    if then == Then::Replaced {
        let upper: Vec<&str> = mv.names.iter().copied().filter(|p| lab.exists("up", p)).collect();
        let at = upper.first().copied().unwrap_or(mv.names[0]);
        let p = lab.path("up", at);
        if mv.is_dir {
            let _ = std::fs::remove_dir(&p);
            std::fs::create_dir_all(&p).unwrap();
        } else {
            let _ = std::fs::remove_file(&p);
            lab.put("up", at, "NEW");
        }
    }
    let v = view(&lab.mount(), &[]);
    assert_eq!(view(&lab.mount(), &[]), v, "{}: a second mount changed the view", mv.name);
    v
}

/// Checks one case at every point and with every `Then`; returns the failures as text.
fn check_moved(mv: &Moved) -> Vec<String> {
    let mut bad = Vec::new();
    let mut points: Vec<Option<(&'static str, u32)>> = mv.points.iter().copied().map(Some).collect();
    points.push(None);
    for &point in &points {
        let at = point.map_or("after the operation".to_string(), |(p, n)| format!("{p}#{n}"));
        for then in [Then::Pending, Then::TakenBack, Then::Replaced] {
            let v = kill_with_pending_delete(mv, then, point);
            let entry: Vec<(String, String)> = v.iter().filter(|(k, _)| k.as_str() != KEEP).map(|(k, c)| (k.clone(), c.clone())).collect();
            let ok = v.get(KEEP).is_some_and(|c| c == "K")
                && match then {
                    // the delete was asked for and not taken back: the next mount finishes it
                    Then::Pending => entry.is_empty(),
                    // the entry stays, under exactly one of its names, with its content
                    Then::TakenBack | Then::Replaced => {
                        let want = if mv.is_dir {
                            "<dir>"
                        } else if then == Then::Replaced {
                            "NEW"
                        } else {
                            mv.content
                        };
                        entry.len() == 1
                            && mv.names.iter().any(|n| {
                                let key = if mv.is_dir { format!("{n}\\") } else { n.to_string() };
                                entry[0].0 == key
                            })
                            && entry[0].1 == want
                    }
                };
            if !ok {
                bad.push(format!("{}: kill at {at}, {then:?}: view {v:?}", mv.name));
            }
        }
    }
    bad
}

fn copy_up(u: &Union, n: &Arc<Node>) {
    u.ensure_upper(n, true).unwrap();
}

/// A write to a named stream of the lower file: the stream node copies the main file up.
fn copy_up_through_stream(u: &Union, _n: &Arc<Node>) {
    let sn = u.acquire_node(&w("\\a.txt:s"), &w(":s"), &hit(u, "\\a.txt"), true, false).unwrap();
    let r = catch_unwind(AssertUnwindSafe(|| u.ensure_upper(&sn, true).unwrap()));
    u.release_node(&sn);
    if let Err(e) = r {
        resume_unwind(e);
    }
}

fn rename_a_to_b(u: &Union, _n: &Arc<Node>) {
    ren(u, "\\a.txt", "\\b.txt", false);
}

const COPYUP_FILE_POINTS: &[(&str, u32)] = &[("copyup.after-temp", 1), ("copyup.after-place", 1), ("copyup.after-move", 1)];
const RENAME_LOWER_POINTS: &[(&str, u32)] = &[
    ("copyup.after-temp", 1),
    ("copyup.after-place", 1),
    ("rename.after-copyup", 1),
    ("rename.after-whiteout", 1),
    ("rename.after-move", 1),
    ("rename.after-old-markers", 1),
    ("rename.before-rekey", 1),
];

fn moved_cases() -> Vec<Moved> {
    vec![
        Moved {
            name: "copy-up of a lower file (write)",
            setup: |l| l.put("lo", "a.txt", "A"),
            target: "\\a.txt",
            names: &["\\a.txt"],
            is_dir: false,
            content: "A",
            op: copy_up,
            points: COPYUP_FILE_POINTS,
        },
        Moved {
            name: "copy-up of a lower folder (attributes)",
            setup: |l| l.mkdir("lo", "d"),
            target: "\\d",
            names: &["\\d"],
            is_dir: true,
            content: "<dir>",
            op: copy_up,
            points: &[("copyup.after-temp", 1), ("copyup.after-place", 1), ("copyup.after-move", 1)],
        },
        Moved {
            name: "copy-up of a lower file through its named stream",
            setup: |l| {
                l.put("lo", "a.txt", "A");
                std::fs::write(l.path("lo", "a.txt:s"), "S").unwrap();
            },
            target: "\\a.txt",
            names: &["\\a.txt"],
            is_dir: false,
            content: "A",
            op: copy_up_through_stream,
            points: &[("copyup.after-temp", 1), ("copyup.after-place", 1), ("copyup.stream.after-move", 1), ("copyup.after-move", 1)],
        },
        Moved {
            name: "rename of a lower file",
            setup: |l| l.put("lo", "a.txt", "A"),
            target: "\\a.txt",
            names: &["\\a.txt", "\\b.txt"],
            is_dir: false,
            content: "A",
            op: rename_a_to_b,
            points: RENAME_LOWER_POINTS,
        },
        Moved {
            name: "rename of an upper file",
            setup: |l| l.put("up", "a.txt", "A"),
            target: "\\a.txt",
            names: &["\\a.txt", "\\b.txt"],
            is_dir: false,
            content: "A",
            op: rename_a_to_b,
            points: &[("rename.after-move", 1), ("rename.after-old-markers", 1), ("rename.before-rekey", 1)],
        },
        Moved {
            name: "rename of a file in upper and lower",
            setup: |l| {
                l.put("lo", "a.txt", "LOWER");
                l.put("up", "a.txt", "A");
            },
            target: "\\a.txt",
            names: &["\\a.txt", "\\b.txt"],
            is_dir: false,
            content: "A",
            op: rename_a_to_b,
            points: &[("rename.after-whiteout", 1), ("rename.after-move", 1), ("rename.after-old-markers", 1), ("rename.before-rekey", 1)],
        },
        Moved {
            name: "case-only rename of a lower file",
            setup: |l| l.put("lo", "a.txt", "A"),
            target: "\\a.txt",
            names: &["\\a.txt", "\\A.txt"],
            is_dir: false,
            content: "A",
            op: |u, _| ren(u, "\\a.txt", "\\A.txt", false),
            points: &[("copyup.after-temp", 1), ("copyup.after-place", 1), ("rename.before-rekey", 1)],
        },
        Moved {
            name: "rename of an empty lower folder",
            setup: |l| l.mkdir("lo", "a.txt"),
            target: "\\a.txt",
            names: &["\\a.txt", "\\b.txt"],
            is_dir: true,
            content: "<dir>",
            op: rename_a_to_b,
            points: &[
                ("copyup.after-temp", 1),
                ("copyup.after-place", 1),
                ("rename.after-whiteout", 1),
                ("rename.after-move", 1),
                ("rename.after-old-markers", 1),
                ("rename.before-rekey", 1),
            ],
        },
    ]
}

/// ISSUE-23: a delete is pending (SetDelete(true), the handle stays open) while its entry is
/// copied up (a write, an attribute change, a write to a named stream of the lower file) or
/// renamed. A kill at each crash point of that change, and right after it: the next mount
/// finishes the delete. Negative cases at each point: a delete taken back (SetDelete(false))
/// before the change is not finished; an entry that was replaced by hand after the kill (a new
/// file ID) is not deleted.
/// @relation(ISSUE-23, REQ-CRASH-04, REQ-CRASH-06)
#[test]
fn a_pending_delete_survives_a_kill_while_its_entry_moves() {
    let bad: Vec<String> = moved_cases().iter().flat_map(check_moved).collect();
    assert!(bad.is_empty(), "{} failures:\n{}", bad.len(), bad.join("\n"));
}

/// The repair with more than one identity (hand-made journals): the delete is finished for the
/// one identity that is the entry on disk; when two identities are entries on disk at the same
/// time (only a change by hand can do that), nothing is deleted; identities with another file ID
/// delete nothing.
/// @relation(ISSUE-23, REQ-CRASH-06)
#[test]
fn repair_with_more_identities_is_strict() {
    let journal_of = |lab: &Lab, text: &str| lab.put("up", &format!(".unionfs\\.copyup_TMP~\\{}", journal::JOURNAL_FILE), text);
    let id_of =
        |lab: &Lab, rel: &str| win::file_index(&crate::cli::full_branch_path(lab.path("up", rel).to_str().unwrap()).unwrap()).unwrap();
    // one identity matches: the entry under the new name is deleted, the old name is left alone
    let lab = Lab::new();
    lab.put("lo", "a.txt", "A");
    lab.put("up", "b.txt", "B");
    lab.put("up", ".unionfs\\a.txt_HIDDEN~", "");
    let id = id_of(&lab, "b.txt");
    journal_of(&lab, &format!("I 1 L - u:\\a.txt\nA 1 U {id:x} u:\\a.txt\nA 1 U {id:x} u:\\b.txt\n"));
    assert!(view(&lab.mount(), &[]).is_empty());
    // two identities match at once (the whiteout of the old name was removed by hand): nothing
    let lab = Lab::new();
    lab.put("lo", "a.txt", "A");
    lab.put("up", "b.txt", "B");
    let id = id_of(&lab, "b.txt");
    journal_of(&lab, &format!("I 1 L - u:\\a.txt\nA 1 U {id:x} u:\\b.txt\n"));
    assert_eq!(view(&lab.mount(), &[]).len(), 2);
    // no identity matches: another file ID under both names
    let lab = Lab::new();
    lab.put("up", "a.txt", "A");
    lab.put("up", "b.txt", "B");
    let id = id_of(&lab, "b.txt");
    journal_of(&lab, &format!("I 1 U {:x} u:\\a.txt\nA 1 U {:x} u:\\b.txt\n", id + 0x1_0000_0000, id + 0x1_0000_0000));
    assert_eq!(view(&lab.mount(), &[]).len(), 2);
}

/// A write to a named stream of a lower file copies the file up; the open node of the main file
/// follows that copy. A later copy-up through the main file (a write to it) must not copy the
/// lower file over the upper copy and so lose what was written to the stream.
/// @relation(REQ-COW-01, ISSUE-23)
#[test]
fn a_stream_write_survives_a_later_write_to_the_main_file() {
    let lab = Lab::new();
    lab.put("lo", "a.txt", "A");
    std::fs::write(lab.path("lo", "a.txt:s"), "S").unwrap();
    let u = lab.mount();
    let main = node(&u, "\\a.txt", true);
    let sn = u.acquire_node(&w("\\a.txt:s"), &w(":s"), &hit(&u, "\\a.txt"), true, false).unwrap();
    u.ensure_upper(&sn, true).unwrap();
    u.ensure_writable(&sn).unwrap();
    sn.st.read().file.as_ref().unwrap().seek_write(b"+W", 1).unwrap();
    u.ensure_upper(&main, true).unwrap(); // the first write through the main file
    u.ensure_writable(&main).unwrap();
    main.st.read().file.as_ref().unwrap().seek_write(b"+M", 1).unwrap();
    u.release_node(&sn);
    u.release_node(&main);
    drop((sn, main, u));
    assert_eq!(std::fs::read_to_string(lab.path("up", "a.txt:s")).unwrap(), "S+W");
    assert_eq!(std::fs::read_to_string(lab.path("up", "a.txt")).unwrap(), "A+M");
    assert_eq!(std::fs::read_to_string(lab.path("lo", "a.txt:s")).unwrap(), "S", "the lower branch changed");
}

/// The repair checks the identity: an entry that was replaced after the kill (another file ID,
/// or a new upper entry where only a lower one was) is not deleted; a folder that is not empty
/// is not deleted.
/// @relation(REQ-CRASH-06)
#[test]
fn repair_leaves_changed_entries_alone() {
    let lab = Lab::new();
    lab.put("up", "u.txt", "OLD");
    lab.put("lo", "l.txt", "L");
    lab.mkdir("up", "d");
    {
        let u = lab.mount();
        for p in ["\\u.txt", "\\l.txt", "\\d"] {
            let n = node(&u, p, false);
            u.request_delete(&n, true);
        }
    }
    // between the kill and the next mount, someone changes the upper branch directly
    std::fs::remove_file(lab.path("up", "u.txt")).unwrap();
    lab.put("up", "u.txt", "NEW");
    lab.put("up", "l.txt", "NEW L");
    lab.put("up", "d\\child.txt", "C");
    let v = view(&lab.mount(), &[]);
    assert_eq!(v.get("\\u.txt").map(String::as_str), Some("NEW"));
    assert_eq!(v.get("\\l.txt").map(String::as_str), Some("NEW L"));
    assert!(v.contains_key("\\d\\child.txt"));
}

/// The repair finishes the delete of a folder only when the folder is empty in the merged view:
/// a lower-only folder whose delete was pending at the kill, and a file put into the lower folder
/// by hand before the next mount. The file stays visible. (The union's own changes put every new
/// child in upper, where the removal of the folder fails anyway; only this change by hand shows
/// the check.)
/// @relation(REQ-CRASH-06, ISSUE-24)
#[test]
fn repair_keeps_a_folder_that_is_not_empty_any_more() {
    let lab = Lab::new();
    lab.mkdir("lo", "d");
    {
        let u = lab.mount();
        let n = node(&u, "\\d", false);
        u.request_delete(&n, true);
        assert_eq!(u.open_intents(), 1);
    } // the process dies here
    lab.put("lo", "d\\child.txt", "C");
    let v = view(&lab.mount(), &[]);
    assert_eq!(v.get("\\d\\child.txt").map(String::as_str), Some("C"), "{v:?}");
}

/// The identities of the open intents in the journal of `u`, as (identity, path) per intent.
fn journal_identities(u: &Union) -> Vec<Vec<(journal::Ident, String)>> {
    journal::read_open(&u.journal_path()).iter().map(|it| it.candidates().map(|(i, p)| (i, wstr::s(p))).collect()).collect()
}

fn upper_id(lab: &Lab, rel: &str) -> u64 {
    win::file_index(&crate::cli::full_branch_path(lab.path("up", rel).to_str().unwrap()).unwrap()).unwrap()
}

/// The journal follows the entry of a pending delete (REQ-FMT-05, the crash-state table): an `A`
/// line before each move, and after a copy-up a new `I` line that names only the upper copy. Some
/// of these lines change no view after a kill (the repair finds the entry without them), so only
/// the journal shows them. After a copy-up of a lower file, the intent names only the upper copy.
/// After a copy-up through a named stream, the intent of the open main file names only the upper
/// copy (the node of the main file follows the copy). A case-only rename of an upper file writes
/// an `A` line with the new name before the move.
/// @relation(ISSUE-23, ISSUE-24, REQ-FMT-05)
#[test]
fn the_journal_follows_a_pending_delete_through_each_move() {
    use journal::Ident::{Lower, Upper};
    // a copy-up of a lower file
    let lab = Lab::new();
    lab.put("lo", "a.txt", "A");
    let u = lab.mount();
    let n = node(&u, "\\a.txt", true);
    u.request_delete(&n, true);
    assert_eq!(journal_identities(&u), vec![vec![(Lower, "\\a.txt".to_string())]]);
    u.ensure_upper(&n, true).unwrap();
    assert_eq!(journal_identities(&u), vec![vec![(Upper(upper_id(&lab, "a.txt")), "\\a.txt".to_string())]], "after the copy-up");
    u.release_node(&n);
    drop((n, u));

    // a copy-up through a named stream, while the main file is open with a pending delete
    let lab = Lab::new();
    lab.put("lo", "a.txt", "A");
    std::fs::write(lab.path("lo", "a.txt:s"), "S").unwrap();
    let u = lab.mount();
    let main = node(&u, "\\a.txt", true);
    let sn = u.acquire_node(&w("\\a.txt:s"), &w(":s"), &hit(&u, "\\a.txt"), true, false).unwrap();
    u.request_delete(&main, true);
    u.ensure_upper(&sn, true).unwrap();
    assert_eq!(
        journal_identities(&u),
        vec![vec![(Upper(upper_id(&lab, "a.txt")), "\\a.txt".to_string())]],
        "after the copy-up through the stream"
    );
    u.release_node(&sn);
    u.release_node(&main);
    drop((sn, main, u));

    // a case-only rename of an upper file, stopped before the open nodes are re-keyed
    let lab = Lab::new();
    lab.put("up", "c.txt", "C");
    let id = upper_id(&lab, "c.txt");
    let u = lab.mount();
    let n = node(&u, "\\c.txt", false);
    u.request_delete(&n, true);
    crash::stop_here_in_this_thread("rename.before-rekey", 1);
    let r = catch_unwind(AssertUnwindSafe(|| ren(&u, "\\c.txt", "\\C.txt", false)));
    crash::clear_stop_in_this_thread();
    assert!(r.is_err_and(|e| e.is::<crash::Stopped>()), "crash point rename.before-rekey#1 was not reached");
    assert_eq!(upper_id(&lab, "C.txt"), id, "the move keeps the file ID");
    assert_eq!(
        journal_identities(&u),
        vec![vec![(Upper(id), "\\c.txt".to_string()), (Upper(id), "\\C.txt".to_string())]],
        "before the re-key of a case-only rename"
    );
    drop((n, u));
}

/// A repair that was itself killed half way (the whiteout is written, the upper file is still
/// there, the journal still holds the intent) is finished by the next mount; then the journal
/// and the copy-up temp folder are gone.
/// @relation(REQ-CRASH-06, ISSUE-17)
#[test]
fn half_done_repair_is_finished_by_the_next_mount() {
    let lab = Lab::new();
    lab.put("lo", "b.txt", "LOWER");
    lab.put("up", "b.txt", "UPPER");
    lab.put("up", ".unionfs\\b.txt_HIDDEN~", "");
    lab.put("up", ".unionfs\\.copyup_TMP~\\123-1-1", "half copy");
    let id = win::file_index(&crate::cli::full_branch_path(lab.path("up", "b.txt").to_str().unwrap()).unwrap()).unwrap();
    lab.put("up", &format!(".unionfs\\.copyup_TMP~\\{}", journal::JOURNAL_FILE), &format!("I 1 U {id:x} u:\\b.txt\n"));
    // before the repair: the upper file wins
    let u = lab.mount();
    assert!(view(&u, &[]).is_empty());
    assert!(!lab.exists("up", ".unionfs\\.copyup_TMP~\\123-1-1"));
    // the old journal is gone; a new one is made only at the next delete request
    assert!(!lab.exists("up", &format!(".unionfs\\.copyup_TMP~\\{}", journal::JOURNAL_FILE)));
    assert!(lab.exists("up", ".unionfs\\.copyup_TMP~"));
}

/// The crash-state table for markers: each intermediate state on disk, built by hand, loads to
/// the view before or after the operation.
/// @relation(REQ-CRASH-01, REQ-CRASH-02, ISSUE-17)
#[test]
fn intermediate_marker_states_load_correctly() {
    // a re-created folder with its new opaque marker and the old whiteout still there
    let lab = Lab::new();
    lab.put("lo", "d\\old.txt", "OLD");
    lab.mkdir("up", "d");
    lab.put("up", ".unionfs\\d_HIDDEN~", "");
    lab.put("up", ".unionfs\\d_OPAQUE~", "");
    lab.put("up", ".unionfs\\d\\old.txt_HIDDEN~", "");
    assert_eq!(view(&lab.mount(), &["\\d\\old.txt"]).keys().collect::<Vec<_>>(), ["\\d\\"]);
    // the same with only the opaque marker
    std::fs::remove_file(lab.path("up", ".unionfs\\d_HIDDEN~")).unwrap();
    assert_eq!(view(&lab.mount(), &["\\d\\old.txt"]).keys().collect::<Vec<_>>(), ["\\d\\"]);
    // a renamed merged folder: the whiteout of the old name is written, the upper copy is still
    // under the old name (the view must be the old one)
    let lab = Lab::new();
    lab.put("lo", "m\\x.txt", "X");
    lab.put("up", "m\\x.txt", "X");
    lab.put("up", "m\\u.txt", "U");
    lab.put("up", ".unionfs\\m_HIDDEN~", "");
    let v = view(&lab.mount(), &[]);
    assert_eq!(v.keys().collect::<Vec<_>>(), ["\\m\\", "\\m\\u.txt", "\\m\\x.txt"]);
}

// ------------------------------------------------- ISSUE-23 checks by the checker "issue23-code"

/// More moves of an entry with a pending delete than `a_pending_delete_survives_a_kill_while_its_entry_moves`
/// covers: a kill in the temp-folder step of a lower folder, renames of an upper folder, of a merged
/// (empty) folder, case-only renames of a lower folder, a merged folder and an upper file. Same
/// checks: the delete is finished; taken back or replaced by hand, nothing is deleted.
/// @relation(ISSUE-23, REQ-CRASH-04, REQ-CRASH-06)
#[test]
fn issue23_more_moves_of_a_pending_delete() {
    // a lower folder goes through the temp folder only while its delete is pending, so the
    // temp step has no "taken back" run: Pending and Replaced only
    let temp_step = [
        Moved {
            name: "copy-up of a lower folder, kill in the temp step",
            setup: |l| l.mkdir("lo", "d"),
            target: "\\d",
            names: &["\\d"],
            is_dir: true,
            content: "<dir>",
            op: copy_up,
            points: &[("copyup.after-temp", 1)],
        },
        Moved {
            name: "rename of an empty lower folder, kill in the temp step",
            setup: |l| l.mkdir("lo", "a.txt"),
            target: "\\a.txt",
            names: &["\\a.txt", "\\b.txt"],
            is_dir: true,
            content: "<dir>",
            op: rename_a_to_b,
            points: &[("copyup.after-temp", 1)],
        },
        Moved {
            name: "case-only rename of an empty lower folder, kill in the temp step",
            setup: |l| l.mkdir("lo", "a.txt"),
            target: "\\a.txt",
            names: &["\\a.txt", "\\A.txt"],
            is_dir: true,
            content: "<dir>",
            op: |u, _| ren(u, "\\a.txt", "\\A.txt", false),
            points: &[("copyup.after-temp", 1)],
        },
    ];
    let mut bad: Vec<String> = Vec::new();
    for mv in &temp_step {
        let p = Some(mv.points[0]);
        let v = kill_with_pending_delete(mv, Then::Pending, p);
        if v.keys().any(|k| k != KEEP) {
            bad.push(format!("{}: Pending: {v:?}", mv.name));
        }
        let v = kill_with_pending_delete(mv, Then::Replaced, p);
        let rest: Vec<&String> = v.keys().filter(|k| *k != KEEP).collect();
        if rest.len() != 1 || !mv.names.iter().any(|n| *rest[0] == format!("{n}\\")) {
            bad.push(format!("{}: Replaced: {v:?}", mv.name));
        }
    }
    let cases = vec![
        Moved {
            name: "rename of an upper folder",
            setup: |l| l.mkdir("up", "a.txt"),
            target: "\\a.txt",
            names: &["\\a.txt", "\\b.txt"],
            is_dir: true,
            content: "<dir>",
            op: rename_a_to_b,
            points: &[("rename.after-move", 1), ("rename.after-old-markers", 1), ("rename.before-rekey", 1)],
        },
        Moved {
            name: "rename of an empty merged folder",
            setup: |l| {
                l.mkdir("lo", "a.txt");
                l.mkdir("up", "a.txt");
            },
            target: "\\a.txt",
            names: &["\\a.txt", "\\b.txt"],
            is_dir: true,
            content: "<dir>",
            op: rename_a_to_b,
            points: &[("rename.after-whiteout", 1), ("rename.after-move", 1), ("rename.after-old-markers", 1), ("rename.before-rekey", 1)],
        },
        Moved {
            name: "case-only rename of an empty lower folder",
            setup: |l| l.mkdir("lo", "a.txt"),
            target: "\\a.txt",
            names: &["\\a.txt", "\\A.txt"],
            is_dir: true,
            content: "<dir>",
            op: |u, _| ren(u, "\\a.txt", "\\A.txt", false),
            points: &[("rename.case.after-opaque", 1), ("rename.after-move", 1), ("rename.before-rekey", 1)],
        },
        Moved {
            name: "case-only rename of an empty merged folder",
            setup: |l| {
                l.mkdir("lo", "a.txt");
                l.mkdir("up", "a.txt");
            },
            target: "\\a.txt",
            names: &["\\a.txt", "\\A.txt"],
            is_dir: true,
            content: "<dir>",
            op: |u, _| ren(u, "\\a.txt", "\\A.txt", false),
            points: &[("rename.case.after-opaque", 1), ("rename.after-move", 1), ("rename.before-rekey", 1)],
        },
        Moved {
            name: "case-only rename of an upper file",
            setup: |l| l.put("up", "a.txt", "A"),
            target: "\\a.txt",
            names: &["\\a.txt", "\\A.txt"],
            is_dir: false,
            content: "A",
            op: |u, _| ren(u, "\\a.txt", "\\A.txt", false),
            points: &[("rename.before-rekey", 1)],
        },
        Moved {
            name: "case-only rename of an upper file, not ASCII",
            setup: |l| l.put("up", "\u{e4}\u{3c9}\u{436}.txt", "A"),
            target: "\\\u{e4}\u{3c9}\u{436}.txt",
            names: &["\\\u{e4}\u{3c9}\u{436}.txt", "\\\u{c4}\u{3a9}\u{416}.txt"],
            is_dir: false,
            content: "A",
            op: |u, _| ren(u, "\\\u{e4}\u{3c9}\u{436}.txt", "\\\u{c4}\u{3a9}\u{416}.txt", false),
            points: &[("rename.before-rekey", 1)],
        },
    ];
    let mut runs = 2 * temp_step.len();
    for c in &cases {
        runs += 3 * (c.points.len() + 1);
        bad.extend(check_moved(c));
    }
    assert_eq!(runs, 6 + 3 * (4 + 5 + 4 + 4 + 2 + 2));
    assert!(bad.is_empty(), "{} failures:\n{}", bad.len(), bad.join("\n"));
}

/// A rename with a pending delete onto an existing lower-only target (replace): a kill at each
/// point; the source never comes back, the target is either the old one or gone with the source.
/// @relation(ISSUE-23, REQ-CRASH-04, REQ-CRASH-06)
#[test]
fn issue23_pending_delete_renamed_over_a_lower_target() {
    let points: &[Option<(&'static str, u32)>] = &[
        Some(("copyup.after-temp", 1)),
        Some(("rename.after-copyup", 1)),
        Some(("rename.after-whiteout", 1)),
        Some(("rename.after-move", 1)),
        Some(("rename.after-old-markers", 1)),
        Some(("rename.before-rekey", 1)),
        None,
    ];
    for &point in points {
        let lab = Lab::new();
        lab.put("lo", "a.txt", "A");
        lab.put("lo", "b.txt", "B");
        {
            let u = lab.mount();
            let n = node(&u, "\\a.txt", true);
            u.request_delete(&n, true);
            if let Some((p, nth)) = point {
                crash::stop_here_in_this_thread(p, nth);
            }
            let r = catch_unwind(AssertUnwindSafe(|| ren(&u, "\\a.txt", "\\b.txt", true)));
            crash::clear_stop_in_this_thread();
            match (r, point) {
                (Ok(()), None) => {}
                (Err(e), Some(_)) if e.is::<crash::Stopped>() => {}
                (Ok(()), Some(p)) => panic!("{p:?} not reached"),
                (Err(e), _) => resume_unwind(e),
            }
            drop(n);
        }
        let v = view(&lab.mount(), &["\\a.txt"]);
        let ok = v.is_empty() || (v.len() == 1 && v.get("\\b.txt").map(String::as_str) == Some("B"));
        assert!(ok, "kill at {point:?}: {v:?}");
    }
}

/// A rename that fails after its A lines were written (the target is open without delete
/// sharing): the A lines stay in the journal. After a kill the next mount deletes only the entry
/// that the delete was asked for, never the other file at the new name.
/// @relation(ISSUE-23, REQ-CRASH-06)
#[test]
fn issue23_failed_rename_leaves_no_wrong_delete() {
    use std::os::windows::fs::OpenOptionsExt;
    for lower in [false, true] {
        let lab = Lab::new();
        lab.put(if lower { "lo" } else { "up" }, "a.txt", "A");
        lab.put("up", "b.txt", "OTHER");
        {
            let u = lab.mount();
            let n = node(&u, "\\a.txt", true);
            u.request_delete(&n, true);
            let blocker = std::fs::OpenOptions::new().read(true).share_mode(0).open(lab.path("up", "b.txt")).unwrap();
            assert!(u.rename(&w("\\a.txt"), &w("\\b.txt"), true).is_err(), "the rename must fail");
            drop(blocker);
            let text = std::fs::read_to_string(lab.path("up", &format!(".unionfs\\.copyup_TMP~\\{}", journal::JOURNAL_FILE))).unwrap();
            assert!(text.contains("u:\\b.txt"), "no A line for the new name: {text}");
            drop(n);
        }
        let v = view(&lab.mount(), &[]);
        assert_eq!(v.keys().collect::<Vec<_>>(), ["\\b.txt"], "lower={lower}: {v:?}");
        assert_eq!(v["\\b.txt"], "OTHER");
    }
}

/// Hand-made journals against prepared branches: the repair must not delete or hide an entry
/// that the intent does not name with its exact identity (meta folder, stream syntax, a parent
/// that is a file, a folder with children, trailing dot or space, `..`, two names of one file).
/// @relation(ISSUE-23, REQ-CRASH-06)
#[test]
fn issue23_repair_with_hand_made_identities() {
    let journal_of = |lab: &Lab, text: &str| lab.put("up", &format!(".unionfs\\.copyup_TMP~\\{}", journal::JOURNAL_FILE), text);
    let id_at = |p: PathBuf| win::file_index(&crate::cli::full_branch_path(p.to_str().unwrap()).unwrap()).unwrap();
    let lab = Lab::new();
    lab.put("up", ".unionfs\\m.txt", "META");
    lab.put("up", "f.txt", "F");
    std::fs::write(lab.path("up", "f.txt:s"), "S").unwrap();
    lab.put("up", "d\\child.txt", "C");
    lab.put("lo", "t", "T");
    lab.put("up", "s", "S");
    lab.put("up", "h1.txt", "H");
    std::fs::hard_link(lab.path("up", "h1.txt"), lab.path("up", "h2.txt")).unwrap();
    lab.put("lo", "lc.txt", "LC");
    std::fs::write(lab.root.join("victim.txt"), "V").unwrap();
    let meta = id_at(lab.path("up", ".unionfs\\m.txt"));
    let f = id_at(lab.path("up", "f.txt"));
    let d = id_at(lab.path("up", "d"));
    let s = id_at(lab.path("up", "s"));
    let h = id_at(lab.path("up", "h1.txt"));
    let victim = id_at(lab.root.join("victim.txt"));
    let gone = 0x7777_0000_0000_0001u64;
    journal_of(
        &lab,
        &format!(
            "I 1 U {gone:x} u:\\gone1\nA 1 U {meta:x} u:\\.unionfs\\m.txt\nA 1 U {meta:x} u:\\.UNIONFS\\m.txt\n\
             I 2 U {gone:x} u:\\gone2\nA 2 U {f:x} u:\\f.txt:s\nA 2 U {f:x} u:\\f.txt::$DATA\n\
             I 3 U {gone:x} u:\\gone3\nA 3 U {f:x} u:\\f.txt\\x\n\
             I 4 U {gone:x} u:\\gone4\nA 4 U {d:x} u:\\d\n\
             I 5 L - u:\\t.\nA 5 U {s:x} u:\\s \n\
             I 6 U {h:x} u:\\h1.txt\nA 6 U {h:x} u:\\h2.txt\n\
             I 7 U {victim:x} u:\\..\\victim.txt\nA 7 L - u:\\..\\lo\\lc.txt\n\
             I 8 L - u:\\LC.TXT.\nA 8 L - u:\\lc.txt \n"
        ),
    );
    let v = view(&lab.mount(), &[]);
    let keys: Vec<&str> = v.keys().map(String::as_str).collect();
    assert_eq!(keys, ["\\d\\", "\\d\\child.txt", "\\f.txt", "\\h1.txt", "\\h2.txt", "\\lc.txt", "\\s", "\\t"], "{v:?}");
    assert!(lab.exists("up", ".unionfs\\m.txt"), "a file in the meta folder was deleted");
    assert_eq!(std::fs::read_to_string(lab.path("up", "f.txt:s")).unwrap(), "S", "a stream was deleted");
    assert!(lab.root.join("victim.txt").exists(), "a file outside the branches was deleted");
    assert!(!lab.exists("up", ".unionfs\\lc.txt_HIDDEN~") && !lab.exists("up", ".unionfs\\t_HIDDEN~"));
}

/// The union never writes an `A` line with a lower-only identity. A hand-made one is acted on
/// like an `I` line: it hides a lower entry that no union step named. (Remark, not a defect of
/// the union's own steps: a hand-made `I` line does the same.)
#[test]
#[ignore = "documents the behaviour for a hand-made 'A .. L -' line, which the union never writes; fails"]
fn issue23_hand_made_lower_a_line_is_not_trusted() {
    let lab = Lab::new();
    lab.put("lo", "other.txt", "O");
    lab.put("up", &format!(".unionfs\\.copyup_TMP~\\{}", journal::JOURNAL_FILE), "I 1 U 7777 u:\\gone.txt\nA 1 L - u:\\other.txt\n");
    let v = view(&lab.mount(), &[]);
    assert_eq!(v.get("\\other.txt").map(String::as_str), Some("O"), "{v:?}");
}

/// ISSUE-27 (in the "not guaranteed" list): a new child in a lower-only folder whose delete is
/// pending, removed again before the Close. The delete of the folder succeeds at run time, but a
/// kill before the Cleanup loses it (the create copied the folder up in place, so the "lower
/// only" identity no longer matches and no A line names it). Ignored: it shows that gap.
/// @relation(ISSUE-27)
#[test]
#[ignore = "a known gap (ISSUE-27, not guaranteed): the delete of the emptied folder is lost after a kill"]
fn issue23_pending_folder_delete_after_a_child_came_and_went() {
    // run time, no kill: the delete of the emptied folder succeeds
    let lab = Lab::new();
    lab.mkdir("lo", "p");
    {
        let u = lab.mount();
        let n = node(&u, "\\p", false);
        u.request_delete(&n, true);
        create_empty(&u, "\\p\\x");
        del(&u, "\\p\\x");
        u.delete_node(&n).expect("the Cleanup deletes the emptied folder");
        u.release_node(&n);
    }
    assert!(view(&lab.mount(), &[]).is_empty());
    // the same with a kill before the Cleanup
    let lab = Lab::new();
    lab.mkdir("lo", "p");
    {
        let u = lab.mount();
        let n = node(&u, "\\p", false);
        u.request_delete(&n, true);
        create_empty(&u, "\\p\\x");
        del(&u, "\\p\\x");
        drop(n); // the process dies here
    }
    let v = view(&lab.mount(), &[]);
    assert!(v.is_empty(), "the pending delete of \\p was lost: {v:?}");
}

/// An Open of the main file that looked the name up before a stream copy-up made the upper copy,
/// and registers its node after it, gets a node on the lower file (fs.rs `open`: `memo::lookup`,
/// then `acquire_node`, without the structural lock). A write through that node must use the
/// upper copy, not copy the lower file over it: else the stream data is lost. Failed on 32b8acc.
/// @relation(REQ-COW-01, ISSUE-23)
#[test]
fn issue23_stream_write_survives_an_open_that_raced_with_the_copy_up() {
    let lab = Lab::new();
    lab.put("lo", "a.txt", "A");
    std::fs::write(lab.path("lo", "a.txt:s"), "S").unwrap();
    let u = lab.mount();
    let stale = hit(&u, "\\a.txt"); // the Open of the main file did its lookup here
    let sn = u.acquire_node(&w("\\a.txt:s"), &w(":s"), &stale, true, false).unwrap();
    u.ensure_upper(&sn, true).unwrap();
    u.ensure_writable(&sn).unwrap();
    sn.st.read().file.as_ref().unwrap().seek_write(b"+W", 1).unwrap();
    let main = u.acquire_node(&w("\\a.txt"), &[], &stale, true, true).unwrap(); // ... and registers now
    u.ensure_upper(&main, true).unwrap();
    u.ensure_writable(&main).unwrap();
    main.st.read().file.as_ref().unwrap().seek_write(b"+M", 1).unwrap();
    u.release_node(&sn);
    u.release_node(&main);
    drop((sn, main, u));
    assert_eq!(std::fs::read_to_string(lab.path("up", "a.txt:s")).unwrap(), "S+W", "the stream write was lost");
}

/// C4: threads copy files up through named streams, open and close the main files with
/// SetDelete on and off, write to them and rename them, all at once. Nothing may hang.
/// @relation(ISSUE-23)
#[test]
fn issue23_lock_order_stress() {
    const N: usize = 300;
    let lab = Lab::new();
    for i in 0..N {
        lab.put("lo", &format!("f{i}.txt"), "F");
        std::fs::write(lab.path("lo", &format!("f{i}.txt:s")), "S").unwrap();
    }
    let u = lab.mount();
    let (tx, rx) = std::sync::mpsc::channel();
    let worker = std::thread::spawn(move || {
        let stop = std::sync::atomic::AtomicBool::new(false);
        let ops = std::sync::atomic::AtomicU64::new(0);
        std::thread::scope(|sc| {
            let u = &u;
            let stop = &stop;
            let ops = &ops;
            let name = |i: usize, r: bool| if r { format!("\\g{i}.txt") } else { format!("\\f{i}.txt") };
            for t in 0..6usize {
                sc.spawn(move || {
                    let mut k = t * 37;
                    while !stop.load(Ordering::Relaxed) {
                        k = (k + 7 + t) % N;
                        let r = k % 2 == 0 && t % 2 == 1;
                        let main = name(k, r);
                        let Some(h) = u.lookup(&w(&main)) else { continue };
                        match t % 3 {
                            0 => {
                                let sk = format!("{main}:s");
                                if let Ok(sn) = u.acquire_node(&w(&sk), &w(":s"), &h, true, false) {
                                    let _ = u.ensure_upper(&sn, true);
                                    u.release_node(&sn);
                                }
                            }
                            1 => {
                                if let Ok(n) = u.acquire_node(&w(&main), &[], &h, true, false) {
                                    u.request_delete(&n, true);
                                    let _ = u.ensure_upper(&n, true);
                                    u.request_delete(&n, false);
                                    u.release_node(&n);
                                }
                            }
                            _ => {
                                let other = name(k, !main.starts_with("\\g"));
                                if let Ok(n) = u.acquire_node(&w(&main), &[], &h, false, false) {
                                    u.request_delete(&n, true);
                                    let _ = u.rename(&w(&main), &w(&other), false);
                                    u.request_delete(&n, false);
                                    u.release_node(&n);
                                }
                            }
                        }
                        ops.fetch_add(1, Ordering::Relaxed);
                    }
                });
            }
            std::thread::sleep(std::time::Duration::from_secs(4));
            stop.store(true, Ordering::Relaxed);
        });
        ops.load(Ordering::Relaxed)
    });
    std::thread::spawn(move || {
        let _ = tx.send(worker.join());
    });
    match rx.recv_timeout(std::time::Duration::from_secs(120)) {
        Ok(Ok(n)) => assert!(n > 1000, "too few operations: {n}"),
        Ok(Err(e)) => resume_unwind(e),
        Err(_) => panic!("the threads did not end within 120 s: a deadlock"),
    }
}

/// REQ-FMT-05 through the union: the journal is the file `.unionfs\.copyup_TMP~\delete-intents.log`
/// of the upper branch, made at the first delete request; SetDelete(true) writes an `I` line with
/// the union path (`U <file-id>` for an upper entry, `L -` for a lower-only one), SetDelete(false)
/// a `D` line. While the union holds the journal, nobody can delete or rename it from outside.
/// The next mount reads it from that place and finishes the intent that is still open.
/// @relation(REQ-FMT-05, REQ-CRASH-04)
#[test]
fn the_union_keeps_its_journal_in_the_documented_file() {
    let lab = Lab::new();
    lab.put("up", "d\\u.txt", "U");
    lab.put("lo", "l.txt", "L");
    let rel = ".unionfs\\.copyup_TMP~\\delete-intents.log";
    {
        let u = lab.mount();
        assert!(!lab.exists("up", rel), "the journal was made before a delete request");
        let id = win::file_index(&crate::cli::full_branch_path(lab.path("up", "d\\u.txt").to_str().unwrap()).unwrap()).unwrap();
        let n1 = node(&u, "\\d\\u.txt", true);
        let n2 = node(&u, "\\l.txt", true);
        u.request_delete(&n1, true);
        u.request_delete(&n2, true);
        let want = format!("I 1 U {id:x} u:\\d\\u.txt\nI 2 L - u:\\l.txt\n");
        assert_eq!(std::fs::read_to_string(lab.path("up", rel)).unwrap(), want);
        assert!(std::fs::remove_file(lab.path("up", rel)).is_err(), "the journal could be deleted from outside");
        assert!(std::fs::rename(lab.path("up", rel), lab.path("up", ".unionfs\\x.log")).is_err(), "the journal could be renamed");
        assert!(lab.exists("up", rel));
        u.request_delete(&n2, false);
        assert_eq!(std::fs::read_to_string(lab.path("up", rel)).unwrap(), format!("{want}D 2\n"));
        drop((n1, n2)); // a kill: the Cleanup of n1 never comes
    }
    let v = view(&lab.mount(), &["\\d\\u.txt"]);
    assert_eq!(v.keys().collect::<Vec<_>>(), ["\\d\\", "\\l.txt"], "{v:?}");
}

/// REQ-FMT-05: a damaged journal never stops the mount. The file holds bytes that are not UTF-8,
/// a NUL, a control character, a line form that this build does not know, a broken number and a
/// torn last line; the one good line is finished, everything else is ignored, and the mount
/// works.
/// @relation(REQ-FMT-05, REQ-CRASH-06)
#[test]
fn a_damaged_journal_does_not_stop_the_mount() {
    let lab = Lab::new();
    lab.put("up", "good.txt", "G");
    lab.put("up", "keep.txt", "K");
    let id = win::file_index(&crate::cli::full_branch_path(lab.path("up", "good.txt").to_str().unwrap()).unwrap()).unwrap();
    let keep = win::file_index(&crate::cli::full_branch_path(lab.path("up", "keep.txt").to_str().unwrap()).unwrap()).unwrap();
    let mut bytes: Vec<u8> = vec![0xff, 0xfe, 0x00, b'\n'];
    bytes.extend_from_slice(b"I 1 U \xc3\x28 u:\\keep.txt\n");
    bytes.extend_from_slice(format!("I 2 U {keep:x} u:\\keep\u{1}.txt\n").as_bytes());
    bytes.extend_from_slice(format!("Q 3 U {keep:x} u:\\keep.txt\n").as_bytes());
    bytes.extend_from_slice(format!("I 4x U {keep:x} u:\\keep.txt\n").as_bytes());
    bytes.extend_from_slice(format!("I 5 U {id:x} u:\\good.txt\n").as_bytes());
    bytes.extend_from_slice(format!("I 6 U {keep:x} u:\\keep.txt").as_bytes());
    let p = lab.path("up", ".unionfs\\.copyup_TMP~\\delete-intents.log");
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(&p, &bytes).unwrap();
    let u = lab.mount();
    let v = view(&u, &[]);
    assert_eq!(v.keys().collect::<Vec<_>>(), ["\\keep.txt"], "{v:?}");
    create_empty(&u, "\\new.txt");
    assert!(u.lookup(&w("\\new.txt")).is_some(), "the union does not work after the repair");
}

/// REQ-FMT-05: a build that does not know a line form ignores it, and then its identity check can
/// only refuse the delete. The `A` line of a moved entry is written here in a form that no build
/// knows (`Z`): the mount sees only the `I` line of the old name, finds no entry with that
/// identity, and deletes nothing. With the `A` line the same journal deletes the moved entry.
/// @relation(REQ-FMT-05, ISSUE-23)
#[test]
fn an_unknown_line_form_can_only_refuse_the_delete() {
    for known in [false, true] {
        let lab = Lab::new();
        lab.put("lo", "a.txt", "A");
        lab.put("up", "b.txt", "B");
        lab.put("up", ".unionfs\\a.txt_HIDDEN~", "");
        let id = win::file_index(&crate::cli::full_branch_path(lab.path("up", "b.txt").to_str().unwrap()).unwrap()).unwrap();
        let kind = if known { "A" } else { "Z" };
        lab.put("up", ".unionfs\\.copyup_TMP~\\delete-intents.log", &format!("I 1 L - u:\\a.txt\n{kind} 1 U {id:x} u:\\b.txt\n"));
        let v = view(&lab.mount(), &["\\a.txt"]);
        if known {
            assert!(v.is_empty(), "the A line did not finish the delete: {v:?}");
        } else {
            assert_eq!(v.keys().collect::<Vec<_>>(), ["\\b.txt"], "an unknown line form deleted something: {v:?}");
        }
    }
}

fn lower_dir_with_one_file(l: &Lab) {
    l.put("lo", "d\\a.txt", "A");
}
fn delete_the_file_in_the_dir(u: &Union) {
    del(u, "\\d\\a.txt");
}
fn delete_the_dir(u: &Union) {
    del(u, "\\d");
}

/// A lower-only folder whose lower file was deleted (a marker below the folder hides it) is
/// deleted. The markers below the folder must stay until the whiteout of the folder is on disk:
/// after a kill before the whiteout the deleted file must not come back.
/// @relation(REQ-CRASH-01)
#[test]
fn kill_before_the_whiteout_of_a_folder_keeps_the_markers_below() {
    let sc = Scenario {
        name: "delete of a lower folder with a deleted file",
        setup: lower_dir_with_one_file,
        pre: delete_the_file_in_the_dir,
        op: delete_the_dir,
        probes: &["\\d\\a.txt"],
    };
    check(&sc, &[("delete.before-whiteout", 1), ("delete.after-whiteout", 1)]);
}

/// A delete is pending on the upper file t.txt (its handle stays open). The lower-only file
/// s.txt is renamed over it with replace, and the process is killed before the move. The intent
/// of t.txt must still be open then: the next mount finishes the delete of t.txt, and s.txt is
/// still there.
/// @relation(REQ-CRASH-04, ISSUE-23)
#[test]
fn a_replaced_target_keeps_its_pending_delete_until_the_move() {
    for point in ["rename.after-copyup", "rename.after-whiteout"] {
        let lab = Lab::new();
        lab.put("up", "t.txt", "T");
        lab.put("lo", "s.txt", "S");
        let u = lab.mount();
        let n = node(&u, "\\t.txt", true);
        u.request_delete(&n, true);
        crash::stop_here_in_this_thread(point, 1);
        let r = catch_unwind(AssertUnwindSafe(|| ren(&u, "\\s.txt", "\\t.txt", true)));
        crash::clear_stop_in_this_thread();
        assert!(r.is_err_and(|e| e.is::<crash::Stopped>()), "{point} was not reached");
        std::mem::forget(n);
        drop(u);
        let v = view(&lab.mount(), &[]);
        assert!(!v.contains_key("\\t.txt"), "kill at {point}: the pending delete of t.txt was lost: {v:?}");
        assert!(v.contains_key("\\s.txt"), "kill at {point}: s.txt is gone: {v:?}");
    }
}

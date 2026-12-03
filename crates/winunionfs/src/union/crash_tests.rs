//! Unit tests of the crash consistency (OPEN-01 to OPEN-04, OPEN-17).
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

/// OPEN-01: a deleted folder created again never shows its old lower content, at any kill.
/// @relation(OPEN-01, REQ-CRASH-02)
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
/// @relation(OPEN-01, REQ-CRASH-02)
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

/// OPEN-01, rename part: a folder renamed onto a deleted name.
/// @relation(OPEN-01, REQ-CRASH-01, REQ-CRASH-02)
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

/// OPEN-02: a lower-only file renamed onto a free name is never visible under both names.
/// @relation(OPEN-02, REQ-CRASH-01, REQ-CRASH-03)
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

/// OPEN-02: a lower-only file renamed onto an existing lower file (replace).
/// @relation(OPEN-02, REQ-CRASH-01, REQ-CRASH-03)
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

/// OPEN-02: a lower-only file renamed onto a deleted name.
/// @relation(OPEN-02, REQ-CRASH-01, REQ-CRASH-02, REQ-CRASH-03)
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
/// under the old name (a window that the open items did not list).
/// @relation(OPEN-02, REQ-CRASH-01)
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

/// OPEN-03: a merged folder is renamed; deleted children never come back and the folder is
/// never visible under both names.
/// @relation(OPEN-03, REQ-CRASH-01)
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

/// OPEN-03, case-only rename of a merged folder: the markers below are dropped only after the
/// opaque marker is written (a window that the open items did not list).
/// @relation(OPEN-03, REQ-CRASH-02)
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

/// OPEN-03: an upper-only folder rename is one step.
/// @relation(OPEN-03)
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
/// @relation(OPEN-04, REQ-CRASH-04, REQ-CRASH-06)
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
/// @relation(OPEN-04, REQ-CRASH-04)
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
/// @relation(OPEN-04, REQ-CRASH-04, REQ-CRASH-06)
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
/// @relation(OPEN-04, REQ-CRASH-04)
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

/// A repair that was itself killed half way (the whiteout is written, the upper file is still
/// there, the journal still holds the intent) is finished by the next mount; then the journal
/// and the copy-up temp folder are gone.
/// @relation(REQ-CRASH-06, OPEN-17)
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
/// @relation(REQ-CRASH-01, REQ-CRASH-02, OPEN-17)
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

//! Unit tests for code paths that the ISSUE-17 tests leave open (found by hand-made mutations of
//! union.rs and journal.rs: each test fails for one mutation that all 103 tests let pass).

use super::*;
use crate::journal::{Ident, Journal};
use std::os::windows::fs::FileExt;
use std::path::PathBuf;

static LAB_NO: AtomicU32 = AtomicU32::new(0);

struct Lab {
    root: PathBuf,
}
impl Lab {
    fn new() -> Lab {
        let n = LAB_NO.fetch_add(1, Ordering::Relaxed);
        let root = std::env::temp_dir().join(format!("winunionfs-gap-{}-{}", std::process::id(), n));
        let _ = std::fs::remove_dir_all(&root);
        for b in ["up", "lo1", "lo2"] {
            std::fs::create_dir_all(root.join(b)).unwrap();
        }
        Lab { root }
    }
    fn path(&self, branch: &str, rel: &str) -> PathBuf {
        let mut p = self.root.join(branch);
        for c in rel.split('\\').filter(|c| !c.is_empty()) {
            p.push(c);
        }
        p
    }
    fn real(&self, branch: &str, rel: &str) -> W {
        crate::cli::full_branch_path(self.path(branch, rel).to_str().unwrap()).unwrap()
    }
    fn put(&self, branch: &str, rel: &str, data: &str) {
        let p = self.path(branch, rel);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(p, data).unwrap();
    }
    fn mount(&self) -> Union {
        let br = |d: &str, rw| Branch { root: self.real(d, ""), rw };
        let u = Union::new(vec![br("up", true), br("lo1", false), br("lo2", false)], 60_000, false);
        u.load_whiteouts();
        u
    }
}
impl Drop for Lab {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

fn hit(u: &Union, p: &str) -> Hit {
    u.lookup(&w(p)).unwrap_or_else(|| panic!("{p} is not visible"))
}
fn node(u: &Union, p: &str, handle: bool) -> Arc<Node> {
    u.acquire_node(&w(p), &[], &hit(u, p), handle, false).unwrap()
}

// Fixed old times (FILETIME, 100 ns since 1601): 2012 and 2015.
const CTIME: u64 = 129_700_000_000_000_000;
const ATIME: u64 = 130_600_000_000_000_000;
const MTIME: u64 = 130_700_000_000_000_000;

/// A lower file whose handle is opened late (`ensure_handle`, after an attribute-only open) is
/// opened for reading only, like one opened at once (mutation P04).
/// @relation(REQ-BR-01)
#[test]
fn a_late_handle_on_a_lower_file_is_read_only() {
    let l = Lab::new();
    l.put("lo1", "f.txt", "lower");
    let u = l.mount();
    let n = node(&u, "\\f.txt", false);
    assert!(n.st.read().file.is_none());
    u.ensure_handle(&n).unwrap();
    {
        let s = n.st.read();
        assert!(!s.writable, "a lower file got a writable handle");
        assert!(s.file.as_ref().unwrap().seek_write(b"X", 0).is_err(), "the handle on the lower file can write");
    }
    u.release_node(&n);
    assert_eq!(std::fs::read_to_string(l.path("lo1", "f.txt")).unwrap(), "lower");
}

/// Copy-up keeps the attributes and the creation and write times of the lower file, with and
/// without data (mutations C02, C03, C16).
/// @relation(REQ-COW-01)
#[test]
fn copy_up_keeps_attributes_and_times() {
    let l = Lab::new();
    l.put("lo1", "d.txt", "with data");
    l.put("lo1", "n.txt", "no data");
    let attrs = win::FILE_ATTRIBUTE_HIDDEN | 0x20;
    for f in ["d.txt", "n.txt"] {
        Union::set_basic_path(&l.real("lo1", f), attrs, CTIME, ATIME, MTIME).unwrap();
    }
    let u = l.mount();
    for (f, data) in [("d.txt", true), ("n.txt", false)] {
        let n = node(&u, &format!("\\{f}"), false);
        u.ensure_upper(&n, data).unwrap();
        u.release_node(&n);
        let lo = win::get_attr(&l.real("lo1", f)).unwrap();
        let up = win::get_attr(&l.real("up", f)).unwrap();
        assert_eq!(up.attrs & attrs, attrs, "{f}: attributes");
        assert_eq!((up.ctime, up.mtime), (lo.ctime, lo.mtime), "{f}: creation and write time");
        assert_eq!((lo.ctime, lo.mtime), (CTIME, MTIME));
    }
}

/// A folder made in upper by a copy-up gets the attributes and times of the lower folder
/// (mutations C06, C07).
/// @relation(REQ-BR-02)
#[test]
fn folder_copy_up_keeps_attributes_and_times() {
    let l = Lab::new();
    std::fs::create_dir_all(l.path("lo1", "Dir")).unwrap();
    let attrs = win::FILE_ATTRIBUTE_HIDDEN | win::FILE_ATTRIBUTE_DIRECTORY;
    Union::set_basic_path(&l.real("lo1", "Dir"), attrs, CTIME, ATIME, MTIME).unwrap();
    let u = l.mount();
    let d = node(&u, "\\dir", false);
    u.ensure_upper(&d, true).unwrap();
    u.release_node(&d);
    let up = win::get_attr(&l.real("up", "Dir")).unwrap();
    assert_eq!(up.attrs & attrs, attrs, "attributes");
    assert_eq!((up.ctime, up.mtime), (CTIME, MTIME), "creation and write time");
}

/// A folder renamed onto the name of a lower file (replace) gets an opaque marker when a lower
/// branch after it has a folder of that name: that folder's content does not mix into the new
/// folder (mutation O07).
/// @relation(REQ-FMT-03, REQ-COW-03)
#[test]
fn folder_renamed_over_a_lower_file_hides_a_deeper_lower_folder() {
    let l = Lab::new();
    l.put("up", "src\\mine.txt", "M");
    l.put("lo1", "t", "a lower file");
    l.put("lo2", "t\\theirs.txt", "T");
    let u = l.mount();
    u.rename(&w("\\src"), &w("\\t"), true).unwrap();
    assert!(hit(&u, "\\t").is_dir());
    assert!(u.lookup(&w("\\t\\theirs.txt")).is_none(), "the content of lo2's folder t shows below the new folder");
    let u2 = l.mount();
    assert!(u2.lookup(&w("\\t\\theirs.txt")).is_none());
    assert_eq!(hit(&u2, "\\t\\mine.txt").branch, 0);
}

/// A file of a higher branch cuts the branches after it off from the whole tree below its name,
/// not only from the folder of that name: upper folder `y\z`, first lower file `y`, second lower
/// `y\z\k.txt`. `list_dir("\y")` already leaves the second lower branch out; `lookup` and the
/// listing of `\y\z` must do the same. FAILS on 32b8acc: `lookup("\y\z\k.txt")` finds branch 2
/// and `list_dir("\y\z")` shows `k.txt`. This case is outside the text of ISSUE-31 (the winner of
/// `y` is a folder, and lookup and listing agree with each other).
/// @relation(ISSUE-31)
#[test]
fn a_higher_file_hides_the_lower_tree_below_its_name_at_every_depth() {
    let l = Lab::new();
    std::fs::create_dir_all(l.path("up", "y\\z")).unwrap();
    l.put("lo1", "y", "a lower file");
    l.put("lo2", "y\\z\\k.txt", "K");
    let u = l.mount();
    let names = |d: &str| {
        let mut v = Vec::new();
        u.list_dir(&w(d), &w("*"), |e, b| {
            v.push((wstr::s(e.name), b));
            true
        });
        v
    };
    assert_eq!(names("\\y"), [("z".to_string(), 0)], "the listing of y");
    let k = u.lookup(&w("\\y\\z\\k.txt")).map(|h| h.branch);
    let listed = names("\\y\\z");
    assert!(k.is_none() && listed.is_empty(), "y\\z\\k.txt of the second lower branch shows: lookup {k:?}, listing of y\\z {listed:?}");
}

/// With no intent open, a large journal is cut to 0 bytes on disk (mutation J08); `also` for a
/// number that is not open writes nothing (mutation J09).
/// @relation(REQ-FMT-05)
#[test]
fn journal_without_open_intents_is_cut_to_zero_bytes_on_disk() {
    let l = Lab::new();
    let p = l.real("up", journal::JOURNAL_FILE);
    let mut j = Journal::create(&p).unwrap();
    for _ in 0..3000 {
        let s = j.intent(None, Ident::Upper(1), &w("\\some\\longer\\path\\name.txt")).unwrap();
        j.done(s).unwrap();
    }
    let len = std::fs::metadata(l.path("up", journal::JOURNAL_FILE)).unwrap().len();
    assert_eq!(len, j.file_len(), "the file on disk is longer than the journal");
    assert!(len < 64 * 1024, "the journal was not cut back ({len} bytes)");
    let before = j.file_len();
    j.also(999_999, Ident::Upper(1), &w("\\never")).unwrap();
    assert_eq!(j.file_len(), before, "an A line was written for a closed number");
    assert!(journal::read_open(&p).is_empty());
}

/// A repair whose delete fails (the file is held open without delete sharing) leaves the file in
/// place, and the failure path runs without the WinFsp DLL (checker finding issue17-tests/F7: the
/// log line called `to_ntstatus`, which loads the DLL and stopped the whole test program).
/// @relation(REQ-CRASH-06)
#[test]
fn a_repair_whose_delete_fails_keeps_the_file() {
    use std::os::windows::fs::OpenOptionsExt;
    let l = Lab::new();
    l.put("up", "u.txt", "main");
    let id = win::file_index(&l.real("up", "u.txt")).unwrap();
    l.put("up", &format!("{META_DIR}\\{TMP_DIR}\\{}", journal::JOURNAL_FILE), &format!("I 1 U {id:x} u:\\u.txt\n"));
    let held = std::fs::OpenOptions::new().read(true).share_mode(0).open(l.path("up", "u.txt")).unwrap();
    let u = l.mount();
    drop(held);
    assert_eq!(hit(&u, "\\u.txt").branch, 0, "the file is gone although its delete failed");
    assert_eq!(std::fs::read_to_string(l.path("up", "u.txt")).unwrap(), "main");
}

/// The mount-time repair never acts on a named stream path of a hand-made journal, also when
/// the file ID is the one of the main file (mutation X09).
/// @relation(REQ-CRASH-06)
#[test]
fn repair_ignores_a_stream_path_in_the_journal() {
    let l = Lab::new();
    l.put("up", "u.txt", "main");
    std::fs::write(l.path("up", "u.txt:s"), "stream").unwrap();
    let id = win::file_index(&l.real("up", "u.txt")).unwrap();
    l.put("up", &format!("{META_DIR}\\{TMP_DIR}\\{}", journal::JOURNAL_FILE), &format!("I 1 U {id:x} u:\\u.txt:s\n"));
    let u = l.mount();
    assert_eq!(std::fs::read_to_string(l.path("up", "u.txt:s")).unwrap(), "stream", "the repair deleted the stream");
    assert_eq!(hit(&u, "\\u.txt").branch, 0);
}
